#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Track 2: Periodic / proxy-reconnect safe incremental sync runner
# - Exits silently if proxy is enabled in backup.env but not currently listening
# - Uses flock to prevent overlapping runs
# - Uses --min-age (default 10m) to skip actively written training checkpoints/logs
# - Uses nice -n 19 + ionice -c 3 for zero interference with training workloads
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BACKUP_ENV_FILE:-${SCRIPT_DIR}/backup.env}"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi

SYNC_SCRIPT="${SCRIPT_DIR}/sync_to_remote.sh"
SRC_ROOT="${SRC_ROOT:-$SCRIPT_DIR}"
REMOTE_ROOT="${REMOTE_ROOT:-gdrive:ServerBackup}"
LOCK_FILE="${CRON_LOCK_FILE:-/tmp/gdrive_heavy.lock}"
LOG_FILE="${CRON_LOG_FILE:-/tmp/gdrive_cron.log}"
LAST_RUN_FILE="${CRON_LAST_RUN_FILE:-/tmp/gdrive_heavy.last_run}"

USE_PROXY="${USE_PROXY:-false}"
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-17890}"
PROXY_URL="${PROXY_URL:-http://${PROXY_HOST}:${PROXY_PORT}}"
CHECK_URL="${CHECK_URL:-https://www.google.com}"
MIN_AGE="${MIN_AGE:-10m}"
RECONNECT_COOLDOWN_SEC="${RECONNECT_COOLDOWN_SEC:-600}"

REASON="cron"
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --reason)
      REASON="${2:-cron}"
      shift 2
      ;;
    --reason=*)
      REASON="${1#*=}"
      shift
      ;;
    -n|--dry-run)
      DRY_RUN=true
      shift
      ;;
    *)
      shift
      ;;
  esac
done

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# 1. Fast local TCP check when proxy mode is enabled (silent exit if SSH tunnel is down)
if [[ "$USE_PROXY" == "true" ]]; then
  if ! timeout 1 bash -c "</dev/tcp/${PROXY_HOST}/${PROXY_PORT}" >/dev/null 2>&1; then
    exit 0
  fi
fi

# 2. Single-instance lock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  exit 0
fi

# 3. Avoid overlapping with a manual full sync
if pgrep -f "rclone (copy|sync) ${SRC_ROOT%/} ${REMOTE_ROOT%/}" >/dev/null 2>&1; then
  exit 0
fi

# 4. Cooldown on proxy-reconnect triggers to prevent flapping
NOW_TS="$(date +%s)"
if [[ "$REASON" == "reconnect" && "$DRY_RUN" == false && -f "$LAST_RUN_FILE" ]]; then
  LAST_TS="$(cat "$LAST_RUN_FILE" 2>/dev/null || echo 0)"
  if [[ "$LAST_TS" =~ ^[0-9]+$ ]] && (( NOW_TS - LAST_TS < RECONNECT_COOLDOWN_SEC )); then
    exit 0
  fi
fi

# 5. Log rotation (>5 MB -> keep last 2000 lines)
if [[ -f "$LOG_FILE" ]]; then
  LOG_SIZE="$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)"
  if (( LOG_SIZE > 5242880 )); then
    tail -n 2000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
  fi
fi

log() {
  printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$REASON" "$*" >> "$LOG_FILE"
}

# 6. Verify actual network reachability before starting rclone
CURL_ENV=()
if [[ "$USE_PROXY" == "true" ]]; then
  CURL_ENV=(env "http_proxy=${PROXY_URL}" "https_proxy=${PROXY_URL}")
fi
if ! "${CURL_ENV[@]}" curl -fsI --connect-timeout 4 --max-time 8 "$CHECK_URL" >/dev/null 2>&1; then
  log "Cannot reach ${CHECK_URL}, skipping this sync run."
  exit 0
fi

EXTRA_ARGS=(
  -f
  --skip-check
  --low-priority
  --no-progress
  --min-age "$MIN_AGE"
)
if [[ "$DRY_RUN" == true ]]; then
  EXTRA_ARGS+=(-n)
fi

log "Starting incremental sync (min-age=${MIN_AGE}, dry-run=${DRY_RUN})"
if "$SYNC_SCRIPT" "${EXTRA_ARGS[@]}" >> "$LOG_FILE" 2>&1; then
  [[ "$DRY_RUN" == false ]] && date +%s > "$LAST_RUN_FILE"
  log "Incremental sync completed."
else
  RC=$?
  log "Incremental sync finished with exit code ${RC} (will retry on next cycle)."
  exit 0
fi
