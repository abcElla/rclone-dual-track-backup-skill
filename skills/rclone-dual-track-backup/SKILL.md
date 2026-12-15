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

- **Track 1 (Realtime Code/Docs Daemon)**: Zero-dependency Python watcher (`scripts/autosync_daemon.py`) that polls lightweight code/doc directories, debounces edits, and uploads only changed files in seconds via `rclone copy --files-from --no-traverse`. Queues changes while offline/proxy-down and flushes immediately on reconnect.
- **Track 2 (Periodic Safe Large-File Sync)**: `cron`-driven runner (`scripts/cron_sync.sh`) wrapping `scripts/sync_to_remote.sh` with `flock` (single-instance lock), `nice -n 19 ionice -c 3` (zero training interference), and `--min-age` (skips actively written checkpoints/logs to prevent MD5 corruption).
- **Safe by Default**: Uses `rclone copy` (append/update only, never deletes remote files when local disk space is freed).

## Prerequisites

Before deploying, check the environment:
1. Verify `rclone`, `python3`, `crontab`, and `flock` exist.
2. Confirm the user's `rclone` remote name and target path (e.g., `gdrive:ServerBackup`).
3. Ask the user for 4 key preferences (do not guess):
   - **Source root & remote destination** (e.g., `/home/user/project` -> `gdrive:ServerBackup`).
   - **Proxy setup**: direct connection, always-on proxy, or SSH-tunneled proxy (only online during SSH sessions).
   - **Exclude patterns**: confirm virtual environments, Python/tool caches, and any rebuildable dataset/prediction caches.
   - **Periodic interval & min-age**: default `*/30 * * * *` and `--min-age 10m`, and whether proxy reconnect should also trigger Track 2.

## Deployment Procedure

### 1. Copy Templates & Generate `backup.env`
Copy the scripts from [scripts/](./scripts/) into the user's target directory (or dedicated backup folder) and create `backup.env` based on [examples/backup.env.example](./examples/backup.env.example):
- `sync_to_remote.sh`
- `cron_sync.sh`
- `autosync_daemon.py`
- `backup.env` (filled with the user's paths, remote, proxy, `WATCH_DIRS`, and `EXCLUDES`)

Mark scripts executable (`chmod +x sync_to_remote.sh cron_sync.sh autosync_daemon.py`).

### 2. Verify Remote Connectivity & OAuth
Test access with `rclone lsd <REMOTE_ROOT>` (with proxy env if configured).
- If `invalid_grant` or token expiration occurs on a headless server, guide the user through SSH port-forwarding OAuth using [references/troubleshooting.md](./references/troubleshooting.md).

### 3. Clean Up Already-Uploaded Remote Caches (Optional)
If the user previously synced without excludes:
1. Scan remote directories with `rclone lsf <REMOTE_ROOT> -R --dirs-only --fast-list` and filter for `.venv*`, `__pycache__`, `.pytest_cache`, `.cache`, etc.
2. Deduplicate nested paths to top-level directories and confirm the list with the user before deleting.
3. Remove confirmed remote directories with `rclone purge` (moves to remote trash by default on Google Drive, which is safer than permanent deletion).

### 4. Configure `crontab` & Start Daemon
Install user-level `crontab` entries (preserving any existing user entries):
```cron
# Track 2: periodic safe incremental sync
*/30 * * * * /path/to/cron_sync.sh --reason cron >/dev/null 2>&1
# Track 1: realtime watcher keep-alive
@reboot /usr/bin/python3 /path/to/autosync_daemon.py --ensure-running >/dev/null 2>&1
*/5 * * * * /usr/bin/python3 /path/to/autosync_daemon.py --ensure-running >/dev/null 2>&1
```
Start the daemon immediately with `python3 /path/to/autosync_daemon.py --ensure-running`.

### 5. Mandatory Verification
Always verify before finishing:
1. **Syntax check**: `bash -n sync_to_remote.sh cron_sync.sh && python3 -m py_compile autosync_daemon.py`.
2. **Idempotency & footprint**: Run `--ensure-running` twice and verify only 1 daemon process exists (`pgrep -af autosync_daemon.py`) with low RSS (~15–25 MB).
3. **Track 1 live test**: `touch` a tracked file, wait `POLL_INTERVAL + DEBOUNCE` seconds, and verify the upload succeeds in `WATCH_LOG_FILE`.
4. **Track 2 dry-run**: Run `/path/to/cron_sync.sh --reason test -n` and confirm:
   - Zero excluded cache/venv paths appear in planned transfers.
   - Actively written files are skipped by `--min-age`.
   - Exit status is clean in `CRON_LOG_FILE`.

## References
- Troubleshooting, headless OAuth via SSH tunnel, MD5 mismatch diagnosis, and safe local deletion rules: [references/troubleshooting.md](./references/troubleshooting.md)
