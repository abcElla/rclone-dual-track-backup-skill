---
name: rclone-dual-track-backup
description: >-
  Set up, verify, and maintain a dual-track incremental cloud backup system
  (realtime code/doc sync + periodic safe large-file sync) on Linux servers
  using rclone. Use when the user wants automatic incremental backups to Google
  Drive or any rclone remote, especially on headless GPU/training servers with
  large checkpoints, intermittent SSH-tunneled proxies, or virtual environments
  and caches to exclude and clean up.
---

# Rclone Dual-Track Incremental Backup Skill

Deploy a low-overhead, non-intrusive dual-track backup workflow on Linux servers using `rclone`:

- **Track 1 (Realtime Code/Docs Daemon)**: Zero-dependency Python watcher ([scripts/autosync_daemon.py](scripts/autosync_daemon.py)) that polls lightweight code/doc directories, debounces edits, and uploads only changed files in seconds via `rclone copy --files-from --no-traverse`. Queues changes while offline/proxy-down and flushes immediately on reconnect.
- **Track 2 (Periodic Safe Large-File Sync)**: `cron`-driven runner ([scripts/cron_sync.sh](scripts/cron_sync.sh)) wrapping [scripts/sync_to_remote.sh](scripts/sync_to_remote.sh) with `flock` (single-instance lock), `nice -n 19 ionice -c 3` (zero training interference), and `--min-age` (skips actively written checkpoints/logs to prevent MD5 corruption).
- **Safe by Default**: Uses `rclone copy` (append/update only, never deletes remote files when local disk space is freed).

## Prerequisites

Before deploying, check the environment:
1. Verify `rclone`, `python3`, `crontab`, and `flock` exist.
2. Confirm the user's `rclone` remote name and target path (e.g., `gdrive:ServerBackup`).
3. Ask the user for 4 key preferences (do not guess):
   - **Source root & remote destination** (e.g., `/home/user/project` -> `gdrive:ServerBackup`).
   - **Proxy setup**: direct connection, always-on proxy, or SSH-tunneled proxy (`host:port`, only online during SSH sessions).
   - **Watch dirs & excludes**: lightweight code/doc dirs for Track 1, and virtual environments/caches to exclude.
   - **Periodic interval & min-age**: default `*/30 * * * *` and `--min-age 10m`.

## Deployment Procedure

### 1. Preview & Install with `scripts/install.sh`
Always preview with `--dry-run` first, then run the bundled installer:
```bash
bash scripts/install.sh \
  --src /path/to/workspace \
  --remote gdrive:ServerBackup \
  --proxy 127.0.0.1:17890 \
  --watch-dirs "src,tools,scripts,docs" \
  --dry-run
```
Remove `--dry-run` to deploy scripts, generate `backup.env` (`chmod 600`), install the idempotent `# >>> rclone-dual-track-backup >>>` crontab block, and start `autosync_daemon.py`.

### 2. Verify Remote Connectivity & OAuth
Test access with `rclone lsd <REMOTE_ROOT>` (with proxy env if configured).
- If `invalid_grant` or token expiration occurs on a headless server, guide the user through SSH port-forwarding OAuth using [references/troubleshooting.md](references/troubleshooting.md).

### 3. Clean Up Already-Uploaded Remote Caches (Optional)
If the user previously synced without excludes:
1. Scan remote directories with `rclone lsf <REMOTE_ROOT> -R --dirs-only --fast-list` and filter for `.venv*`, `__pycache__`, `.pytest_cache`, `.cache`, etc.
2. Deduplicate nested paths to top-level directories and confirm the list with the user before deleting.
3. Remove confirmed remote directories with `rclone purge` (moves to trash on Google Drive).

### 4. Mandatory Verification
Always verify after installation:
1. Run `bash scripts/status.sh` (pass `--install-dir` if customized) and confirm `autosync_daemon.py` is running with low RSS (~15–25 MB) and crontab entries are active.
2. Run `<install-dir>/sync_to_remote.sh -n` (dry-run) and confirm zero excluded venv/cache paths appear.
3. Touch a tracked file, wait `POLL_INTERVAL + DEBOUNCE` seconds, and verify the upload appears in `WATCH_LOG_FILE`.

### 5. Uninstall
To cleanly remove managed crontab entries and stop the daemon without touching local or remote data:
```bash
bash scripts/uninstall.sh
```

## References
- Troubleshooting, headless OAuth via SSH tunnel, MD5 mismatch diagnosis, and safe local deletion rules: [references/troubleshooting.md](references/troubleshooting.md)
