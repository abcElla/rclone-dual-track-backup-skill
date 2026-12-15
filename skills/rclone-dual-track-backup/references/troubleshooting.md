# Troubleshooting & Operations Reference

## 1. Headless Server OAuth (`invalid_grant` / Token Expired)

When `rclone` reports:
```text
couldn't fetch token: invalid_grant: maybe token expired? - try refreshing with "rclone config reconnect <remote>:"
```
on a Linux server without a browser (and without `rclone` installed on the local laptop), use **SSH local port forwarding**:

1. On the server, run (add proxy env vars if needed):
   ```bash
   http_proxy=http://127.0.0.1:17890 https_proxy=http://127.0.0.1:17890 rclone config reconnect <remote>:
   ```
   Choose `y` to replace the token and `y` to use a web browser. `rclone` will print a callback URL like `http://127.0.0.1:53682/auth?state=...` and wait.
2. On your local computer, open a second terminal and forward port `53682`:
   ```bash
   ssh -L 53682:127.0.0.1:53682 <your-server-ssh-host>
   ```
3. Open the `http://127.0.0.1:53682/auth?state=...` URL in your local browser and complete OAuth consent.
4. The server terminal receives the callback automatically; finish remaining prompts (usually press Enter for defaults).

## 2. `corrupted on transfer: md5 hashes differ`

Usually caused by a running training job overwriting a large checkpoint (e.g., `latest.pt`) while `rclone` is mid-upload.
- **Fix**: Always use `--min-age 10m` (or larger than one epoch duration) on Track 2 so actively written files are skipped until training stops modifying them.

## 3. Cleaning Previously Uploaded Caches & Virtual Environments on Remote

1. List matching remote directories:
   ```bash
   rclone lsf <REMOTE_ROOT> -R --dirs-only --fast-list \
     | grep -E '(\.venv|venv/|__pycache__|\.pytest_cache|/\.cache/|\.egg-info)'
   ```
2. Collapse nested paths to top-level directories, confirm with the user, then purge:
   ```bash
   rclone purge "<REMOTE_ROOT>/<dir>"
   ```
   On Google Drive, `rclone purge` moves directories to **Trash** (recoverable for 30 days). Empty Google Drive Trash in the web UI if you need immediate quota reclamation.

## 4. Deleting Local Files to Free Disk Space

Both Track 1 and Track 2 default to `rclone copy` (**append/update only, never delete remote files**):
- Deleting local files or completed experiment folders will **never** delete their remote backups.
- Only running `./sync_to_remote.sh --sync` (which requires typing `yes`) mirrors deletions to the remote.
- Before deleting a newly finished experiment locally, verify it has finished uploading (check `CRON_LOG_FILE` or run `./sync_to_remote.sh <subdir>` once).
