#!/usr/bin/env bash
# Runs on the EC2 host (via SSM). Pulls the image, checks /health, rolls back if it fails.
# usage: deploy.sh ghcr.io/owner/repo:0.1.42
set -euo pipefail

IMAGE="${1:?usage: deploy.sh <image-ref>}"
NAME="${APP_CONTAINER:-app}"
STATE_DIR="${STATE_DIR:-/var/lib/app}"
PORT_HOST="${PORT_HOST:-80}"
APP_ENV="${APP_ENV:-unknown}"
LOG_GROUP="${LOG_GROUP:-}"
LOG_REGION="${AWS_REGION:-}"
HEALTH_URL="http://127.0.0.1:${PORT_HOST}/health"
RETRIES="${SMOKE_RETRIES:-15}"
SLEEP="${SMOKE_SLEEP:-2}"

mkdir -p "$STATE_DIR"
CURRENT_FILE="$STATE_DIR/current_image"
PREVIOUS_FILE="$STATE_DIR/previous_image"

log() { printf '%s deploy: %s\n' "$(date -u +%FT%TZ)" "$*"; }

run_container() {
  local image="$1" version="${1##*:}"
  local log_opts=()
  if [[ -n "$LOG_GROUP" ]]; then
    log_opts=(--log-driver=awslogs --log-opt "awslogs-group=$LOG_GROUP"
      --log-opt "awslogs-region=$LOG_REGION" --log-opt "awslogs-stream=$NAME")
  fi
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped \
    -p "${PORT_HOST}:8080" \
    -e PORT=8080 -e APP_ENV="$APP_ENV" -e APP_VERSION="$version" -e LOG_LEVEL="${LOG_LEVEL:-INFO}" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.5 \
    "${log_opts[@]}" "$image" >/dev/null
}

smoke_test() {
  local i
  for ((i = 1; i <= RETRIES; i++)); do
    if curl -fsS --max-time 3 "$HEALTH_URL" >/dev/null 2>&1; then
      log "smoke test passed on attempt $i"
      return 0
    fi
    sleep "$SLEEP"
  done
  return 1
}

PREVIOUS=""
[[ -f "$CURRENT_FILE" ]] && PREVIOUS="$(cat "$CURRENT_FILE")"

log "pulling $IMAGE"
docker pull "$IMAGE"

log "starting $IMAGE (previous: ${PREVIOUS:-none})"
run_container "$IMAGE"

if smoke_test; then
  [[ -n "$PREVIOUS" ]] && printf '%s' "$PREVIOUS" >"$PREVIOUS_FILE"
  printf '%s' "$IMAGE" >"$CURRENT_FILE"
  log "SUCCESS: now running $IMAGE"
  exit 0
fi

log "FAILED: smoke test did not pass; last container logs follow"
docker logs --tail 30 "$NAME" || true

if [[ -n "$PREVIOUS" ]]; then
  log "rolling back to $PREVIOUS"
  run_container "$PREVIOUS"
  if smoke_test; then
    log "ROLLED BACK to $PREVIOUS (deploy of $IMAGE failed)"
  else
    log "CRITICAL: rollback to $PREVIOUS also failed"
  fi
else
  log "no previous image recorded; nothing to roll back to"
  docker rm -f "$NAME" >/dev/null 2>&1 || true
fi
exit 1
