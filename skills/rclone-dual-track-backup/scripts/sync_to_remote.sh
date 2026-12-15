#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Incremental sync to any rclone remote (default: rclone copy, non-destructive)
# Reads optional `backup.env` placed next to this script.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BACKUP_ENV_FILE:-${SCRIPT_DIR}/backup.env}"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi

SRC_ROOT="${SRC_ROOT:-$SCRIPT_DIR}"
REMOTE_ROOT="${REMOTE_ROOT:-gdrive:ServerBackup}"
LOG_FILE="${MANUAL_LOG_FILE:-/tmp/rclone_sync.log}"
USE_PROXY="${USE_PROXY:-false}"
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-17890}"
PROXY_URL="${PROXY_URL:-http://${PROXY_HOST}:${PROXY_PORT}}"
CHECK_URL="${CHECK_URL:-https://www.google.com}"

TRANSFERS="${TRANSFERS:-6}"
CHECKERS="${CHECKERS:-8}"
CHUNK_SIZE="${CHUNK_SIZE:-64M}"

DEFAULT_EXCLUDES_CSV="**/.venv*/**,**/venv/**,**/__pycache__/**,**/*.pyc,**/*.pyo,**/.pytest_cache/**,**/.mypy_cache/**,**/.ruff_cache/**,**/.ipynb_checkpoints/**,**/.cache/**,**/*.egg-info/**"
EXCLUDES_CSV="${EXCLUDES_CSV:-$DEFAULT_EXCLUDES_CSV}"

MODE="copy"        # copy (default, never deletes remote) | sync (mirror)
RUN_MODE="auto"    # auto | fg | bg
DRY_RUN=false
SKIP_CHECK=false
LOW_PRIORITY=false
NO_PROGRESS=false
MIN_AGE=""
SUBDIR=""

usage() {
  cat <<'EOF'
Usage:
  ./sync_to_remote.sh [options] [subdir]

Options:
  -f, --fg          Run in foreground (with -P progress bar unless --no-progress)
  -b, --bg          Run in background via nohup (logs to MANUAL_LOG_FILE)
  -n, --dry-run     Preview changes without transferring files
  --sync            Use `rclone sync` instead of `rclone copy` (DELETES extra remote files!)
  --min-age DUR     Only transfer files older than DUR (e.g. 10m) to skip active writes
  --low-priority    Run with lowest CPU/IO priority (nice -n 19 ionice -c 3)
  --no-progress     Disable interactive progress bar in foreground (log-friendly)
  --no-proxy        Disable http_proxy / https_proxy even if enabled in backup.env
  --skip-check      Skip network connectivity check
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--fg)
      RUN_MODE="fg"
      shift
      ;;
    -b|--bg)
      RUN_MODE="bg"
      shift
      ;;
    -n|--dry-run)
      DRY_RUN=true
      shift
      ;;
    --sync)
      MODE="sync"
      shift
      ;;
    --min-age)
      if [[ $# -lt 2 ]]; then
        echo "Error: --min-age requires a duration argument (e.g. 10m)" >&2
        exit 1
      fi
      MIN_AGE="$2"
      shift 2
      ;;
    --min-age=*)
      MIN_AGE="${1#*=}"
      shift
      ;;
    --low-priority)
      LOW_PRIORITY=true
      shift
      ;;
    --no-progress)
      NO_PROGRESS=true
      shift
      ;;
    --no-proxy)
      USE_PROXY=false
      shift
      ;;
    --skip-check)
      SKIP_CHECK=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Error: unknown option '$1'" >&2
      usage
      exit 1
      ;;
    *)
      if [[ -n "$SUBDIR" ]]; then
        echo "Error: only one subdir can be specified ('$SUBDIR' already set, got '$1')" >&2
        exit 1
      fi
      SUBDIR="${1#/}"
      SUBDIR="${SUBDIR%/}"
      shift
      ;;
  esac
done

if ! command -v rclone >/dev/null 2>&1; then
  echo "Error: rclone not found in PATH." >&2
  exit 1
fi

if [[ "$USE_PROXY" == "true" ]]; then
  export http_proxy="$PROXY_URL"
  export https_proxy="$PROXY_URL"
fi

if [[ "$SKIP_CHECK" == false ]]; then
  echo "Checking connectivity (${CHECK_URL})..."
  if ! curl -fsI --connect-timeout 5 --max-time 10 "$CHECK_URL" >/dev/null 2>&1; then
    echo "Error: cannot reach ${CHECK_URL}" >&2
    if [[ "$USE_PROXY" == "true" ]]; then
      echo "Current proxy: ${PROXY_URL}" >&2
      echo "Make sure your proxy / SSH tunnel is active, or pass --no-proxy / --skip-check." >&2
    fi
    exit 1
  fi
fi

SRC_ROOT="${SRC_ROOT%/}"
REMOTE_ROOT="${REMOTE_ROOT%/}"

if [[ -n "$SUBDIR" ]]; then
  SRC_PATH="${SRC_ROOT}/${SUBDIR}"
  DST_PATH="${REMOTE_ROOT}/${SUBDIR}"
  [[ "$RUN_MODE" == "auto" ]] && RUN_MODE="fg"
else
  SRC_PATH="${SRC_ROOT}"
  DST_PATH="${REMOTE_ROOT}"
  [[ "$RUN_MODE" == "auto" ]] && RUN_MODE="bg"
fi

if [[ ! -e "$SRC_PATH" ]]; then
  echo "Error: local path does not exist: ${SRC_PATH}" >&2
  exit 1
fi

if [[ "$DRY_RUN" == true && "$RUN_MODE" == "bg" ]]; then
  RUN_MODE="fg"
fi

if [[ "$MODE" == "sync" && "$DRY_RUN" == false ]]; then
  echo "WARNING: rclone sync mode will DELETE files on remote that do not exist locally!"
  echo "  Source: ${SRC_PATH}"
  echo "  Remote: ${DST_PATH}"
  read -r -p "Type 'yes' to confirm: " CONFIRM
  if [[ "$CONFIRM" != "yes" ]]; then
    echo "Cancelled."
    exit 0
  fi
fi

RCLONE_ARGS=(
  "$MODE"
  "$SRC_PATH"
  "$DST_PATH"
  "--transfers=${TRANSFERS}"
  "--checkers=${CHECKERS}"
  "--fast-list"
)

if [[ -n "$CHUNK_SIZE" ]]; then
  RCLONE_ARGS+=("--drive-chunk-size=${CHUNK_SIZE}")
fi

IFS=',' read -r -a EXCLUDES <<< "$EXCLUDES_CSV"
for pattern in "${EXCLUDES[@]}"; do
  pattern="${pattern#"${pattern%%[![:space:]]*}"}"
  pattern="${pattern%"${pattern##*[![:space:]]}"}"
  [[ -n "$pattern" ]] && RCLONE_ARGS+=("--exclude" "$pattern")
done

if [[ -n "$MIN_AGE" ]]; then
  RCLONE_ARGS+=("--min-age=${MIN_AGE}")
fi

if [[ "$DRY_RUN" == true ]]; then
  RCLONE_ARGS+=("--dry-run" "-v")
fi

RCLONE_CMD=(rclone)
if [[ "$LOW_PRIORITY" == true ]]; then
  if command -v ionice >/dev/null 2>&1; then
    RCLONE_CMD=(nice -n 19 ionice -c 3 rclone)
  else
    RCLONE_CMD=(nice -n 19 rclone)
  fi
fi

echo "========================================"
echo "Mode:     rclone ${MODE}$([[ "$DRY_RUN" == true ]] && echo ' (dry-run)')"
echo "Local:    ${SRC_PATH}"
echo "Remote:   ${DST_PATH}"
echo "Run mode: ${RUN_MODE}"
[[ -n "$MIN_AGE" ]] && echo "Min age:  ${MIN_AGE}"
echo "========================================"

if [[ "$RUN_MODE" == "bg" ]]; then
  if pgrep -f "rclone (copy|sync) ${SRC_PATH} ${DST_PATH}" >/dev/null 2>&1; then
    echo "Warning: an identical rclone sync job is already running:" >&2
    pgrep -af "rclone (copy|sync) ${SRC_PATH} ${DST_PATH}" >&2
    exit 1
  fi

  : > "$LOG_FILE"
  nohup "${RCLONE_CMD[@]}" "${RCLONE_ARGS[@]}" \
    --log-file="$LOG_FILE" \
    --log-level=INFO >/dev/null 2>&1 &
  PID=$!
  echo "Incremental sync started in background (PID: ${PID})."
  echo "Follow logs: tail -f ${LOG_FILE}"
else
  if [[ "$NO_PROGRESS" == true ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      "${RCLONE_CMD[@]}" "${RCLONE_ARGS[@]}" --stats=60s --stats-one-line
    else
      "${RCLONE_CMD[@]}" "${RCLONE_ARGS[@]}" --log-level=INFO --stats=60s --stats-one-line
    fi
  else
    "${RCLONE_CMD[@]}" "${RCLONE_ARGS[@]}" -P
  fi
fi
