#!/usr/bin/env bash
# Cleanly uninstall rclone-dual-track-backup crontab entries and stop Track 1 daemon.
# Never deletes local source data or remote cloud backups.
set -euo pipefail

INSTALL_DIR="${HOME}/.local/share/rclone-dual-track-backup"
PURGE_DIR=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-dir) INSTALL_DIR="$2"; shift 2 ;;
    --purge-dir)   PURGE_DIR=1; shift ;;
    -h|--help)
      echo "Usage: bash scripts/uninstall.sh [--install-dir <dir>] [--purge-dir]"
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

echo "=== [1/3] Removing managed crontab block ==="
if command -v crontab >/dev/null 2>&1; then
  EXISTING_CRON="$(crontab -l 2>/dev/null || true)"
  if [[ -n "$EXISTING_CRON" ]]; then
    CLEANED_CRON="$(printf '%s\n' "$EXISTING_CRON" | awk '
      /^# >>> rclone-dual-track-backup >>>$/ { skip=1; next }
      /^# <<< rclone-dual-track-backup <<<$/ { skip=0; next }
      !skip { print }
    ')"
    if [[ -n "$CLEANED_CRON" ]]; then
      printf '%s\n' "$CLEANED_CRON" | crontab -
    else
      crontab -r 2>/dev/null || true
    fi
  fi
fi

echo "=== [2/3] Stopping autosync_daemon.py ==="
if pgrep -f "${INSTALL_DIR}/autosync_daemon\.py" >/dev/null 2>&1; then
  pkill -f "${INSTALL_DIR}/autosync_daemon\.py" || true
  echo "  Stopped daemon for ${INSTALL_DIR}."
else
  echo "  No running daemon matched ${INSTALL_DIR}."
fi

echo "=== [3/3] Cleanup ==="
if [[ "$PURGE_DIR" -eq 1 ]]; then
  rm -rf "$INSTALL_DIR"
  echo "  Removed ${INSTALL_DIR}."
else
  echo "  Kept ${INSTALL_DIR} (pass --purge-dir to remove scripts and backup.env)."
fi

echo "Done! Local source files and remote cloud backups were not touched."
