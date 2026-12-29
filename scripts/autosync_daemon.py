#!/usr/bin/env python3
"""
Track 1: Lightweight realtime code/docs/config autosync daemon for rclone.
- Zero external dependencies (Python 3 standard library only)
- Polls metadata (mtime_ns, size) of configured lightweight directories (<0.1% CPU)
- Debounces edits and uploads only modified files via `rclone copy --files-from --no-traverse`
- Proxy-aware: queues changes when proxy/SSH tunnel is offline, flushes immediately on reconnect,
  and triggers Track 2 (`cron_sync.sh --reason reconnect`) on offline -> online transition
- Supports `--ensure-running` for idempotent crontab keep-alive
"""

from __future__ import annotations

import argparse
import fcntl
import logging
from logging.handlers import RotatingFileHandler
import os
from pathlib import Path
import shlex
import signal
import socket
import subprocess
import sys
import tempfile
import time

SCRIPT_DIR = Path(__file__).resolve().parent


def load_env_file(env_path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not env_path.is_file():
        return values
    for raw_line in env_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if not key:
            continue
        try:
            parsed = shlex.split(val)
            values[key] = parsed[0] if parsed else ""
        except ValueError:
            values[key] = val.strip("\"'")
    return values


ENV_CFG = load_env_file(Path(os.environ.get("BACKUP_ENV_FILE", str(SCRIPT_DIR / "backup.env"))))


def cfg(key: str, default: str) -> str:
    return os.environ.get(key, ENV_CFG.get(key, default))


def cfg_bool(key: str, default: bool) -> bool:
    raw = cfg(key, "true" if default else "false").strip().lower()
    return raw in {"1", "true", "yes", "on"}


def cfg_csv(key: str, default: str) -> list[str]:
    return [item.strip() for item in cfg(key, default).split(",") if item.strip()]


SRC_ROOT = Path(cfg("SRC_ROOT", str(SCRIPT_DIR))).resolve()
REMOTE_ROOT = cfg("REMOTE_ROOT", "gdrive:ServerBackup").rstrip("/")
CRON_SYNC_SCRIPT = SCRIPT_DIR / "cron_sync.sh"

LOCK_FILE = Path(cfg("WATCH_LOCK_FILE", "/tmp/gdrive_watch.lock"))
LOG_FILE = Path(cfg("WATCH_LOG_FILE", "/tmp/gdrive_watch.log"))

USE_PROXY = cfg_bool("USE_PROXY", False)
PROXY_HOST = cfg("PROXY_HOST", "127.0.0.1")
PROXY_PORT = int(cfg("PROXY_PORT", "17890"))
PROXY_URL = cfg("PROXY_URL", f"http://{PROXY_HOST}:{PROXY_PORT}")

POLL_INTERVAL_SEC = float(cfg("POLL_INTERVAL_SEC", "5"))
DEBOUNCE_SEC = float(cfg("DEBOUNCE_SEC", "15"))
RETRY_BACKOFF_SEC = float(cfg("RETRY_BACKOFF_SEC", "60"))
MAX_REALTIME_FILE_BYTES = int(float(cfg("MAX_REALTIME_FILE_MB", "20")) * 1024 * 1024)

WATCH_DIRS = cfg_csv("WATCH_DIRS", "src,tools,scripts,docs")
WATCH_SHALLOW_DIRS = cfg_csv("WATCH_SHALLOW_DIRS", ".")

ALLOWED_SHALLOW_SUFFIXES = {
    ".sh", ".py", ".md", ".txt", ".json", ".yaml", ".yml", ".csv", ".toml", ".ini", ".cfg",
}

EXCLUDE_DIR_NAMES = {
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    ".ipynb_checkpoints",
    ".cache",
    ".qa",
    ".git",
    "venv",
    "node_modules",
}

EXCLUDE_FILE_SUFFIXES = (
    ".pyc", ".pyo", ".tmp", ".swp", ".swx", ".bak", ".lock", "~",
)

STOP_REQUESTED = False


def setup_logger() -> logging.Logger:
    logger = logging.getLogger("rclone_watch")
    logger.setLevel(logging.INFO)
    if not logger.handlers:
        handler = RotatingFileHandler(
            LOG_FILE, maxBytes=2 * 1024 * 1024, backupCount=1, encoding="utf-8"
        )
        fmt = logging.Formatter("[%(asctime)s] %(levelname)s %(message)s", "%Y-%m-%d %H:%M:%S")
        handler.setFormatter(fmt)
        logger.addHandler(handler)
    return logger


def is_excluded_dir(name: str) -> bool:
    return (
        name in EXCLUDE_DIR_NAMES
        or name.startswith(".venv")
        or name.endswith(".egg-info")
    )


def is_excluded_file(name: str) -> bool:
    if name.startswith(".#") or name.startswith("#"):
        return True
    return name.endswith(EXCLUDE_FILE_SUFFIXES)


def scan_tracked_files() -> dict[str, tuple[int, int]]:
    snapshot: dict[str, tuple[int, int]] = {}

    for rel_dir in WATCH_SHALLOW_DIRS:
        base = SRC_ROOT if rel_dir == "." else SRC_ROOT / rel_dir
        if not base.is_dir():
            continue
        try:
            with os.scandir(base) as it:
                for entry in it:
                    if not entry.is_file(follow_symlinks=False):
                        continue
                    if is_excluded_file(entry.name):
                        continue
                    if Path(entry.name).suffix.lower() not in ALLOWED_SHALLOW_SUFFIXES:
                        continue
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if st.st_size > MAX_REALTIME_FILE_BYTES:
                        continue
                    rel = entry.name if rel_dir == "." else f"{rel_dir.strip('/')}/{entry.name}"
                    snapshot[rel] = (st.st_mtime_ns, st.st_size)
        except OSError:
            continue

    for rel_dir in WATCH_DIRS:
        base = SRC_ROOT / rel_dir
        if not base.is_dir():
            continue
        for root, dirs, files in os.walk(base, followlinks=False):
            dirs[:] = [d for d in dirs if not is_excluded_dir(d)]
            root_path = Path(root)
            for fname in files:
                if is_excluded_file(fname):
                    continue
                fpath = root_path / fname
                try:
                    st = fpath.stat(follow_symlinks=False)
                except OSError:
                    continue
                if st.st_size > MAX_REALTIME_FILE_BYTES:
                    continue
                rel = fpath.relative_to(SRC_ROOT).as_posix()
                snapshot[rel] = (st.st_mtime_ns, st.st_size)

    return snapshot


def proxy_ready() -> bool:
    if not USE_PROXY:
        return True
    try:
        with socket.create_connection((PROXY_HOST, PROXY_PORT), timeout=0.5):
            return True
    except OSError:
        return False


def upload_files(rel_paths: list[str], logger: logging.Logger) -> bool:
    existing = [p for p in rel_paths if (SRC_ROOT / p).is_file()]
    if not existing:
        return True

    env = os.environ.copy()
    if USE_PROXY:
        env["http_proxy"] = PROXY_URL
        env["https_proxy"] = PROXY_URL

    with tempfile.NamedTemporaryFile("w", prefix="rclone_files_", delete=False, encoding="utf-8") as tf:
        for p in existing:
            tf.write(p + "\n")
        list_file = tf.name

    cmd = [
        "nice", "-n", "19",
        "rclone", "copy",
        str(SRC_ROOT),
        REMOTE_ROOT,
        "--files-from", list_file,
        "--no-traverse",
        "--transfers=4",
        "--checkers=4",
        "--retries=2",
        "--contimeout=10s",
        "--timeout=60s",
    ]
    try:
        res = subprocess.run(
            cmd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=300,
        )
        if res.returncode == 0:
            preview = ", ".join(existing[:5])
            if len(existing) > 5:
                preview += f" (+{len(existing) - 5} more)"
            logger.info("Synced %d file(s): %s", len(existing), preview)
            return True
        err_tail = (res.stdout or "").strip().splitlines()[-3:]
        logger.warning("Sync failed (rc=%d): %s", res.returncode, " | ".join(err_tail))
        return False
    except subprocess.TimeoutExpired:
        logger.warning("Sync timed out, will retry.")
        return False
    except Exception as exc:
        logger.warning("Sync error: %s", exc)
        return False
    finally:
        try:
            os.unlink(list_file)
        except OSError:
            pass


def trigger_heavy_reconnect_sync(logger: logging.Logger) -> None:
    if not CRON_SYNC_SCRIPT.is_file():
        return
    try:
        subprocess.Popen(
            [str(CRON_SYNC_SCRIPT), "--reason", "reconnect"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        logger.info("Proxy reconnected; triggered background Track 2 incremental sync.")
    except Exception as exc:
        logger.warning("Failed to trigger reconnect Track 2 sync: %s", exc)


def acquire_lock() -> object | None:
    fp = open(LOCK_FILE, "w")
    try:
        fcntl.flock(fp.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        fp.write(f"{os.getpid()}\n")
        fp.flush()
        return fp
    except BlockingIOError:
        fp.close()
        return None


def ensure_running() -> int:
    lock_fp = acquire_lock()
    if lock_fp is None:
        return 0
    lock_fp.close()
    subprocess.Popen(
        [sys.executable, str(Path(__file__).resolve())],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    return 0


def handle_signal(_signum: int, _frame: object) -> None:
    global STOP_REQUESTED
    STOP_REQUESTED = True


def run_daemon() -> int:
    lock_fp = acquire_lock()
    if lock_fp is None:
        return 0

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    logger = setup_logger()
    prev_snapshot = scan_tracked_files()
    was_online = proxy_ready()
    pending: dict[str, float] = {}
    next_retry_after = 0.0

    logger.info(
        "Daemon started (PID=%d, tracked=%d, proxy_mode=%s, online=%s)",
        os.getpid(),
        len(prev_snapshot),
        USE_PROXY,
        was_online,
    )

    while not STOP_REQUESTED:
        time.sleep(POLL_INTERVAL_SEC)
        if STOP_REQUESTED:
            break

        now = time.monotonic()
        curr_snapshot = scan_tracked_files()

        for rel, meta in curr_snapshot.items():
            if prev_snapshot.get(rel) != meta:
                pending[rel] = now

        for rel in list(pending.keys()):
            if rel not in curr_snapshot:
                pending.pop(rel, None)

        prev_snapshot = curr_snapshot

        online = proxy_ready()
        if USE_PROXY:
            if online and not was_online:
                next_retry_after = 0.0
                trigger_heavy_reconnect_sync(logger)
            elif not online and was_online:
                logger.info("Proxy offline; queuing edits until reconnect.")
        was_online = online

        if online and pending and now >= next_retry_after:
            ready = [rel for rel, ts in pending.items() if (now - ts) >= DEBOUNCE_SEC]
            if ready:
                ready.sort()
                if upload_files(ready, logger):
                    for rel in ready:
                        if pending.get(rel, 0.0) <= now - DEBOUNCE_SEC:
                            pending.pop(rel, None)
                else:
                    next_retry_after = now + RETRY_BACKOFF_SEC

    logger.info("Daemon stopped cleanly (PID=%d).", os.getpid())
    lock_fp.close()
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Rclone lightweight realtime autosync daemon")
    parser.add_argument(
        "--ensure-running",
        action="store_true",
        help="Start daemon in background if not running; exit immediately if already running",
    )
    args = parser.parse_args()
    if args.ensure_running:
        return ensure_running()
    return run_daemon()


if __name__ == "__main__":
    raise SystemExit(main())
