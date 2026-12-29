#!/usr/bin/env bash
# Read-only status check for rclone-dual-track-backup.
set -euo pipefail

INSTALL_DIR="${HOME}/.local/share/rclone-dual-track-backup"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-dir) INSTALL_DIR="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: bash scripts/status.sh [--install-dir <dir>]"
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

ENV_FILE="${INSTALL_DIR}/backup.env"
WATCH_LOG_FILE="/tmp/gdrive_watch.log"
CRON_LOG_FILE="/tmp/gdrive_cron.log"
USE_PROXY="false"
PROXY_HOST="127.0.0.1"
PROXY_PORT="17890"

echo "================ CONFIG ================"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  echo "  install_dir : ${INSTALL_DIR}"
  echo "  src_root    : ${SRC_ROOT:-?}"
  echo "  remote_root : ${REMOTE_ROOT:-?}"
  echo "  use_proxy   : ${USE_PROXY} (${PROXY_HOST}:${PROXY_PORT})"
  echo "  min_age     : ${MIN_AGE:-10m}"
else
  echo "  (no backup.env found at ${ENV_FILE}; pass --install-dir <dir> if deployed elsewhere)"
fi

echo ""
echo "================ DAEMON & PROXY ================"
if pgrep -af "autosync_daemon\.py" >/dev/null 2>&1; then
  ps -eo pid,rss,%cpu,lstart,args --no-headers | awk '/autosync_daemon\.py/ && !/awk/{printf "  PID=%s  RSS=%.1fMB  CPU=%s%%  %s %s %s %s  %s\n", $1, $2/1024, $3, $4, $5, $6, $7, $9}'
else
  echo "  autosync_daemon.py : NOT RUNNING"
fi

if [[ "${USE_PROXY}" == "true" ]]; then
  if python3 -c "import socket,sys; s=socket.create_connection(('${PROXY_HOST}', int('${PROXY_PORT}')), timeout=1.5); s.close()" 2>/dev/null; then
    echo "  proxy ${PROXY_HOST}:${PROXY_PORT} : ONLINE"
  else
    echo "  proxy ${PROXY_HOST}:${PROXY_PORT} : OFFLINE"
  fi
fi

echo ""
echo "================ CRONTAB ENTRIES ================"
crontab -l 2>/dev/null | grep -E "rclone-dual-track-backup|autosync_daemon|cron_sync|gdrive_cron_sync" || echo "  (none found)"

echo ""
echo "================ RECENT TRACK 1 LOG (${WATCH_LOG_FILE}) ================"
if [[ -f "$WATCH_LOG_FILE" ]]; then
  tail -n 10 "$WATCH_LOG_FILE"
else
  echo "  (log not found)"
fi

echo ""
echo "================ RECENT TRACK 2 LOG (${CRON_LOG_FILE}) ================"
if [[ -f "$CRON_LOG_FILE" ]]; then
  tail -n 10 "$CRON_LOG_FILE"
else
  echo "  (log not found)"
fi
