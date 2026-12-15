#!/usr/bin/env bash
# tests for system_health.sh against fake /proc files
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
S=scripts/system_health.sh
export PROC_DIR="$PWD/tests/fixtures/proc"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
t() { # name, expected exit code, command
  local name="$1" want="$2"; shift 2
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [[ "$rc" -eq "$want" ]]; then echo "PASS $name"; else echo "FAIL $name (exit $rc, want $want)"; printf '    %s\n' "${out//$'\n'/$'\n'    }"; fail=1; fi
}
assert() {
  local name="$1"; shift
  if "$@"; then echo "PASS $name"; else echo "FAIL $name"; fail=1; fi
}
contains() { assert "$3" grep -q -- "$2" <<<"$1"; }

# fixture: 25% mem, ~0% cpu
t "healthy exits 0" 0 $S --sample 0 --disk 100 --log-file "$T/a.log"
t "warning exits 1" 1 $S --sample 0 --mem 20 --disk 100 --log-file "$T/a.log"
t "critical exits 2" 2 $S --sample 0 --mem 10 --disk 100 --log-file "$T/a.log"
out="$($S --sample 0 --mem 20 --disk 100 --log-file "$T/a.log" 2>&1)"
contains "$out" '\[WARNING\] Memory usage' "prints [WARNING] message"

json="$($S --json --sample 0 --disk 100 --log-file "$T/j.log" 2>/dev/null)"
if python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["status"]=="OK" and d["memory"]["used_percent"]==25.0 and len(d["top_processes"])<=5 and isinstance(d["disks"],list)' "$json" 2>/dev/null; then
  echo "PASS --json is valid JSON with expected fields"; else echo "FAIL --json"; echo "$json"; fail=1; fi
assert "log entry in --json mode is JSON" python3 -c 'import json,sys; json.loads(open(sys.argv[1]).read().splitlines()[-1])' "$T/j.log"

$S --sample 0 --disk 100 --log-file "$T/b.log" >/dev/null; $S --sample 0 --disk 100 --log-file "$T/b.log" >/dev/null
assert "appends entries" test "$(wc -l <"$T/b.log" | tr -d ' ')" -eq 2

# rotation
for _ in 1 2 3 4 5 6; do $S --sample 0 --disk 100 --max-size 50 --keep 2 --log-file "$T/r.log" >/dev/null; done
assert "rotation keeps N files" bash -c '[[ -f "$1/r.log.1" && -f "$1/r.log.2" && ! -f "$1/r.log.3" ]]' _ "$T"

t "bad value exits 3" 3 $S --cpu abc --log-file "$T/x.log"
t "unknown option exits 3" 3 $S --nope
t "--help exits 0" 0 $S --help
t "missing /proc exits 3" 3 env PROC_DIR=/nonexistent $S --log-file "$T/x.log"
t "--no-log writes nothing" 0 $S --sample 0 --disk 100 --no-log --log-file "$T/none.log"
assert "--no-log creates no file" test ! -f "$T/none.log"
exit "$fail"
