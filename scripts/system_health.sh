#!/usr/bin/env bash
# Health check for linux servers. See --help.
set -euo pipefail

readonly VERSION="1.0.0"

usage() {
  cat <<USAGE
Usage: system_health.sh [options]

Collects CPU, memory, per-filesystem disk usage, load average and the top 5 processes by memory.
Appends one timestamped entry to the log file and prints a report.

Thresholds (warning when value > threshold; critical when value >= threshold + --crit-margin, max 100):
  --cpu N            CPU usage %            (default 90, env HEALTH_CPU)
  --mem N            Memory usage %         (default 85, env HEALTH_MEM)
  --disk N           Disk usage % per mount (default 80, env HEALTH_DISK)
  --load N           1-min load per CPU core (default 1.5, env HEALTH_LOAD)
  --crit-margin N    Points above a threshold that make it CRITICAL (default 10)

Output / logging:
  --json             JSON on stdout and a JSON line in the log (default: human text / key=value line)
  --log-file PATH    Log file (default ./health_log.txt, env HEALTH_LOG)
  --max-size BYTES   Rotate when the log reaches this size (default 1048576)
  --keep N           Rotated files to keep: health_log.txt.1 .. .N (default 5)
  --no-log           Do not write to the log file
  --sample SECONDS   CPU sampling window (default 1)

Alerting:
  Set HEALTH_WEBHOOK_URL (Slack or Discord incoming webhook) to be notified on WARNING/CRITICAL.

Other:
  -h, --help         Show this help
  --version          Show version

Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage/internal error.
USAGE
}

die() {
  echo "system_health: $*" >&2
  exit 3
}

PROC_DIR="${PROC_DIR:-/proc}" # tests override this
CPU_WARN="${HEALTH_CPU:-90}"
MEM_WARN="${HEALTH_MEM:-85}"
DISK_WARN="${HEALTH_DISK:-80}"
LOAD_WARN="${HEALTH_LOAD:-1.5}"
CRIT_MARGIN=10
LOG_FILE="${HEALTH_LOG:-./health_log.txt}"
MAX_SIZE=1048576
KEEP=5
SAMPLE=1
JSON=0
WRITE_LOG=1

is_number() { [[ "${1:-}" =~ ^[0-9]+([.][0-9]+)?$ ]]; }
need_value() { [[ $# -ge 2 && -n "$2" ]] || die "option $1 requires a value"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu) need_value "$@"; CPU_WARN="$2"; shift 2 ;;
    --mem) need_value "$@"; MEM_WARN="$2"; shift 2 ;;
    --disk) need_value "$@"; DISK_WARN="$2"; shift 2 ;;
    --load) need_value "$@"; LOAD_WARN="$2"; shift 2 ;;
    --crit-margin) need_value "$@"; CRIT_MARGIN="$2"; shift 2 ;;
    --log-file) need_value "$@"; LOG_FILE="$2"; shift 2 ;;
    --max-size) need_value "$@"; MAX_SIZE="$2"; shift 2 ;;
    --keep) need_value "$@"; KEEP="$2"; shift 2 ;;
    --sample) need_value "$@"; SAMPLE="$2"; shift 2 ;;
    --json) JSON=1; shift ;;
    --no-log) WRITE_LOG=0; shift ;;
    -h | --help) usage; exit 0 ;;
    --version) echo "system_health.sh $VERSION"; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

for v in "$CPU_WARN" "$MEM_WARN" "$DISK_WARN" "$LOAD_WARN" "$CRIT_MARGIN" "$MAX_SIZE" "$KEEP" "$SAMPLE"; do
  is_number "$v" || die "not a number: '$v'"
done
[[ -r "$PROC_DIR/stat" && -r "$PROC_DIR/meminfo" && -r "$PROC_DIR/loadavg" ]] ||
  die "cannot read $PROC_DIR/{stat,meminfo,loadavg}: this script needs Linux /proc"

# skip if already running
if command -v flock >/dev/null 2>&1; then
  exec 9>"${TMPDIR:-/tmp}/system_health.lock"
  flock -n 9 || { echo "system_health: another instance is running" >&2; exit 0; }
fi

json_escape() {
  awk 'BEGIN{ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\t/,"\\t"); gsub(/[\001-\037]/,""); if (NR>1) print "\\n"; print}'
}
je() { printf '%s' "$1" | json_escape; }

cpu_counters() { awk '/^cpu /{t=0; for(i=2;i<=NF;i++) t+=$i; print t, $5+$6; exit}' "$PROC_DIR/stat"; }

cpu_usage() {
  local t1 i1 t2 i2
  read -r t1 i1 < <(cpu_counters)
  sleep "$SAMPLE"
  read -r t2 i2 < <(cpu_counters)
  awk -v t1="$t1" -v i1="$i1" -v t2="$t2" -v i2="$i2" \
    'BEGIN{dt=t2-t1; di=i2-i1; if (dt<=0) printf "0.0"; else printf "%.1f", 100*(dt-di)/dt}'
}

mem_usage() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if (t>0) printf "%.1f", 100*(t-a)/t; else printf "0.0"}' "$PROC_DIR/meminfo"
}

# mount, used%, used_kb, total_kb
disk_usage() {
  { df -P -k -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null || df -P -k 2>/dev/null; } |
    awk 'NR>1 && $1 !~ /^(tmpfs|devtmpfs|devfs|map|overlay|none)$/ {
           m=$6; for(i=7;i<=NF;i++) m=m" "$i; p=$5; gsub("%","",p); print m "\t" p "\t" $3 "\t" $2 }'
}

# pid, mem%, rss_kb, command. awk instead of head to avoid SIGPIPE with pipefail
top_procs() {
  ps -eo pid=,comm=,%mem=,rss= 2>/dev/null | sort -k3,3nr |
    awk 'NR<=5 {c=$2; for(i=3;i<=NF-2;i++) c=c" "$i; print $1 "\t" $(NF-1) "\t" $NF "\t" c}'
}

num_cpus() { getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c '^processor' "$PROC_DIR/cpuinfo" 2>/dev/null || echo 1; }

# 0 ok, 1 warning, 2 critical
severity() {
  awk -v v="$1" -v w="$2" -v m="$CRIT_MARGIN" 'BEGIN{c=w+m; if (c>100) c=100; if (v>=c && c>w) print 2; else if (v>w) print 1; else print 0}'
}

TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HOST="$(hostname 2>/dev/null || echo unknown)"
CPU="$(cpu_usage)"
MEM="$(mem_usage)"
read -r L1 L5 L15 _ < "$PROC_DIR/loadavg"
CORES="$(num_cpus)"
LOAD_PER_CORE="$(awk -v l="$L1" -v c="$CORES" 'BEGIN{printf "%.2f", l/(c>0?c:1)}')"
DISKS="$(disk_usage)"
TOP="$(top_procs || true)"

OVERALL=0
ALERTS=""
raise() {
  local level="$1" msg="$2" tag="WARNING"
  [[ "$level" -eq 2 ]] && tag="CRITICAL"
  [[ "$level" -gt "$OVERALL" ]] && OVERALL="$level"
  ALERTS="${ALERTS}[${tag}] ${msg}"$'\n'
}

check() { # label value threshold unit
  local lvl
  lvl="$(severity "$2" "$3")"
  [[ "$lvl" -gt 0 ]] && raise "$lvl" "$1 is $2$4 (threshold $3$4)"
  return 0
}

check "CPU usage" "$CPU" "$CPU_WARN" "%"
check "Memory usage" "$MEM" "$MEM_WARN" "%"
check "Load per core (1m)" "$LOAD_PER_CORE" "$LOAD_WARN" ""
while IFS=$'\t' read -r mnt pct _ _; do
  [[ -n "$mnt" ]] && check "Disk $mnt" "$pct" "$DISK_WARN" "%"
done <<<"$DISKS"

STATUS="OK"
[[ "$OVERALL" -eq 1 ]] && STATUS="WARNING"
[[ "$OVERALL" -eq 2 ]] && STATUS="CRITICAL"

render_json() {
  local first d_json="" p_json="" a_json="" mnt pct used total pid pmem rss cmd line
  first=1
  while IFS=$'\t' read -r mnt pct used total; do
    [[ -z "$mnt" ]] && continue
    [[ $first -eq 0 ]] && d_json="${d_json},"
    d_json="${d_json}{\"mount\":\"$(je "$mnt")\",\"used_percent\":${pct},\"used_kb\":${used},\"total_kb\":${total},\"threshold\":${DISK_WARN}}"
    first=0
  done <<<"$DISKS"
  first=1
  while IFS=$'\t' read -r pid pmem rss cmd; do
    [[ -z "$pid" ]] && continue
    [[ $first -eq 0 ]] && p_json="${p_json},"
    p_json="${p_json}{\"pid\":${pid},\"mem_percent\":${pmem},\"rss_kb\":${rss},\"command\":\"$(je "$cmd")\"}"
    first=0
  done <<<"$TOP"
  first=1
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ $first -eq 0 ]] && a_json="${a_json},"
    a_json="${a_json}\"$(je "$line")\""
    first=0
  done <<<"$ALERTS"
  printf '{"timestamp":"%s","hostname":"%s","status":"%s","exit_code":%s,' "$TS" "$(je "$HOST")" "$STATUS" "$OVERALL"
  printf '"cpu":{"used_percent":%s,"threshold":%s},"memory":{"used_percent":%s,"threshold":%s},' "$CPU" "$CPU_WARN" "$MEM" "$MEM_WARN"
  printf '"load":{"1m":%s,"5m":%s,"15m":%s,"cores":%s,"per_core_1m":%s,"threshold":%s},' "$L1" "$L5" "$L15" "$CORES" "$LOAD_PER_CORE" "$LOAD_WARN"
  printf '"disks":[%s],"top_processes":[%s],"alerts":[%s]}\n' "$d_json" "$p_json" "$a_json"
}

render_text() {
  local mnt pct _u _t pid pmem rss cmd
  printf '=== System health %s on %s: %s ===\n' "$TS" "$HOST" "$STATUS"
  printf 'CPU:     %s%% (warn > %s%%)\n' "$CPU" "$CPU_WARN"
  printf 'Memory:  %s%% (warn > %s%%)\n' "$MEM" "$MEM_WARN"
  printf 'Load:    %s %s %s  (%s cores, %s per core)\n' "$L1" "$L5" "$L15" "$CORES" "$LOAD_PER_CORE"
  printf 'Disks (warn > %s%%):\n' "$DISK_WARN"
  while IFS=$'\t' read -r mnt pct _u _t; do
    [[ -n "$mnt" ]] && printf '  %-30s %s%%\n' "$mnt" "$pct"
  done <<<"$DISKS"
  printf 'Top 5 processes by memory:\n'
  while IFS=$'\t' read -r pid pmem rss cmd; do
    [[ -n "$pid" ]] && printf '  pid=%-7s mem=%-5s%% rss=%-8sKB %s\n' "$pid" "$pmem" "$rss" "$cmd"
  done <<<"$TOP"
  [[ -n "$ALERTS" ]] && printf '%s' "$ALERTS"
  return 0
}

log_line_text() {
  local dsum="" mnt pct _u _t
  while IFS=$'\t' read -r mnt pct _u _t; do
    [[ -n "$mnt" ]] && dsum="${dsum:+$dsum,}${mnt// /_}:${pct}%"
  done <<<"$DISKS"
  printf '%s host=%s status=%s cpu=%s%% mem=%s%% load=%s,%s,%s disks=%s alerts=%s\n' \
    "$TS" "$HOST" "$STATUS" "$CPU" "$MEM" "$L1" "$L5" "$L15" "${dsum:--}" "$(printf '%s' "$ALERTS" | grep -c . || true)"
}

rotate_log() {
  [[ -f "$LOG_FILE" ]] || return 0
  local size i
  size="$(wc -c <"$LOG_FILE" | tr -d ' ')"
  [[ "$size" -lt "$MAX_SIZE" ]] && return 0
  [[ "$KEEP" -lt 1 ]] && { : >"$LOG_FILE"; return 0; }
  rm -f "${LOG_FILE}.${KEEP}"
  for ((i = KEEP - 1; i >= 1; i--)); do
    [[ -f "${LOG_FILE}.${i}" ]] && mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
  done
  mv -f "$LOG_FILE" "${LOG_FILE}.1"
}

if [[ "$JSON" -eq 1 ]]; then
  JSON_DOC="$(render_json)"
  printf '%s\n' "$JSON_DOC"
  [[ -n "$ALERTS" ]] && printf '%s' "$ALERTS" >&2
  ENTRY="$JSON_DOC"
else
  render_text
  ENTRY="$(log_line_text)"
fi

if [[ "$WRITE_LOG" -eq 1 ]]; then
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  if { rotate_log && printf '%s\n' "$ENTRY" >>"$LOG_FILE"; } 2>/dev/null; then :; else
    echo "system_health: cannot write log file $LOG_FILE" >&2
  fi
fi

if [[ "$OVERALL" -gt 0 && -n "${HEALTH_WEBHOOK_URL:-}" ]] && command -v curl >/dev/null 2>&1; then
  MSG="$(printf '%s %s: %s\n%s' "$STATUS" "$HOST" "$TS" "$ALERTS")"
  # text = slack, content = discord
  PAYLOAD="{\"text\":\"$(je "$MSG")\",\"content\":\"$(je "$MSG")\"}"
  curl -fsS -m 10 -H 'Content-Type: application/json' -d "$PAYLOAD" "$HEALTH_WEBHOOK_URL" >/dev/null ||
    echo "system_health: webhook delivery failed" >&2
fi

exit "$OVERALL"
