"""
SurviveV1 — Helpers shared by several blueprints.

Caching, storage walking, admin authentication, service probes, and the
detached-job plumbing (launch a repo script, reconstruct its state from
disk) all live here. Nothing in this module registers routes.
"""

import logging
import os
import re
import shutil
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from functools import wraps
from pathlib import Path

from flask import jsonify, redirect, render_template, request, session, url_for

from settings import (
    ADMIN_PASSWORD_FILE,
    OLLAMA_BASE,
    OLLAMA_IS_REMOTE,
    REPO_DIR,
    STORAGE_PATH,
    TIMEOUT_SERVICE_CHECK,
)
from constants import PORT_OLLAMA, SERVICES


# ── Caching ───────────────────────────────────────────────────────────────────
class _TTLCache:
    """Thread-safe TTL cache for a single value.

    get()  — classic: blocks while compute() runs when the value is stale.
    peek() — never blocks on compute(): returns the last known value (or a
             default before the first one exists) and refreshes in a
             background thread. Used for storage scans, which take minutes on
             a full drive and must not hold a page load hostage.
    """

    def __init__(self, ttl: float) -> None:
        self._ttl = ttl
        self._ts = 0.0
        self._data = None
        # Emptiness is tracked explicitly: time.monotonic() starts near zero at
        # boot, so "now - 0.0 > ttl" used to call an EMPTY cache fresh for the
        # first `ttl` seconds of uptime and hand out None.
        self._has_data = False
        self._refreshing = False
        self._state = threading.Lock()      # guards the fields above
        self._compute = threading.Lock()    # one compute() at a time

    def _fresh(self) -> bool:
        return self._has_data and time.monotonic() - self._ts <= self._ttl

    def _store(self, data) -> None:
        with self._state:
            self._data = data
            self._ts = time.monotonic()
            self._has_data = True

    def get(self, compute):
        """Return cached value, calling compute() to refresh if TTL has expired."""
        with self._compute:
            with self._state:
                if self._fresh():
                    return self._data
            self._store(compute())
            return self._data

    def peek(self, compute, default=None):
        """Return immediately: the current value if fresh, otherwise the stale
        value (or `default` when there is none yet) while one background
        thread recomputes."""
        with self._state:
            data = self._data if self._has_data else default
            start = not self._fresh() and not self._refreshing
            if start:
                self._refreshing = True
        if start:
            threading.Thread(target=self._refresh, args=(compute,), daemon=True).start()
        return data

    def _refresh(self, compute) -> None:
        try:
            with self._compute:
                self._store(compute())
        except Exception:  # pylint: disable=broad-exception-caught
            # A failed refresh must not kill the thread silently AND must not
            # leave _refreshing stuck; the stale value keeps being served.
            logging.exception("background cache refresh failed")
        finally:
            with self._state:
                self._refreshing = False

    def ready(self) -> bool:
        """Whether a value has ever been computed."""
        with self._state:
            return self._has_data

    def invalidate(self) -> None:
        """Force the next get()/peek() to recompute (the old value stays
        available to peek() meanwhile)."""
        with self._state:
            self._ts = time.monotonic() - self._ttl - 1.0


# One walk of the content directories feeds both the per-category stats and
# the "recent files" list (see _scan_storage). 5 minutes: the Status page polls
# every 15 s, and a 60 s TTL meant a Pi with a full drive spent its life
# re-walking it for whoever had that tab open.
SCAN_TTL = 300.0
_scan_cache = _TTLCache(SCAN_TTL)


# ── Admin authentication (anonymous-guest model) ──────────────────────────────
# Guests never log in: anonymous access is read-only. Auth exists ONLY to
# elevate to admin (one password). Admin unlocks the Update button, service
# restarts, and future write features. Fail CLOSED: with no password set, admin
# endpoints are refused — never silently open.
_admin_hash_cache = _TTLCache(5.0)  # re-read the file at most every 5 s


def _admin_hash():
    """Stored admin password hash, or None if no password is set."""
    def _read():
        try:
            data = ADMIN_PASSWORD_FILE.read_text(encoding="utf-8").strip()
            return data or None
        except OSError:
            return None
    return _admin_hash_cache.get(_read)


def admin_configured() -> bool:
    return _admin_hash() is not None


def is_admin() -> bool:
    return bool(session.get("admin"))


def _admin_required(func):
    """Gate a route to admins. JSON 403 for /api/*, redirect to /login for pages.
    Fails closed when no admin password has been configured."""
    @wraps(func)
    def wrapper(*args, **kwargs):
        if not is_admin():
            wants_json = request.path.startswith("/api/")
            if not admin_configured():
                msg = "No admin password set — run scripts/set_admin_password.py"
                return (jsonify({"error": msg}), 403) if wants_json else \
                    (render_template("error.html", code=403, message=msg), 403)
            if wants_json:
                return jsonify({"error": "Admin login required"}), 403
            return redirect(url_for("system.login", next=request.path))
        return func(*args, **kwargs)
    return wrapper


def _require_json():
    """Return an error response unless the request carries a JSON body.
    Same CSRF defence as /api/ai/chat: browsers cannot send application/json
    cross-origin without a CORS preflight."""
    if (request.content_type or "").split(";")[0].strip() != "application/json":
        return jsonify({"error": "Content-Type must be application/json"}), 415
    return None


# ── Storage ───────────────────────────────────────────────────────────────────
def _safe_walk(root: Path):
    """Yield files under root without following symlinks (prevents infinite loops)."""
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        # Skip hidden directories in-place
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        for name in filenames:
            if not name.startswith("."):
                yield Path(dirpath) / name


def _link_leaves(path: Path, root: Path) -> bool:
    """Whether path is a symlink that is broken or points outside root.

    /serve refuses such links, so listing them only offers a dead entry and
    reveals the size and date of a file elsewhere on the Pi. Links that stay
    inside root are fine."""
    if not path.is_symlink():
        return False
    try:
        path.resolve(strict=True).relative_to(root.resolve())
    except (OSError, ValueError, RuntimeError):
        return True
    return False


_READONLY_MOUNT_FLAGS = {"ro", "emergency_ro"}


def _mount_is_readonly(mountinfo: str, path: str) -> bool:
    """Whether the filesystem holding `path` is read-only, from the text of
    /proc/self/mountinfo. Looks at both option fields, because the two states
    live in different places: an ordinary read-only mount shows `ro` in the
    per-mount options, while ext4's error state shows `emergency_ro` in the
    superblock options next to a per-mount `rw` (seen on a real Pi as
    "rw,noatime,emergency_ro")."""
    best_len, best_opts = -1, set()
    for line in mountinfo.splitlines():
        fields = line.split()
        if len(fields) < 10 or "-" not in fields:
            continue
        mount_point = fields[4].replace("\\040", " ")
        inside = path == mount_point or path.startswith(mount_point.rstrip("/") + "/")
        if inside and len(mount_point) > best_len:
            sep = fields.index("-")
            super_opts = fields[sep + 3] if len(fields) > sep + 3 else ""
            best_len = len(mount_point)
            best_opts = set(fields[5].split(",")) | set(super_opts.split(","))
    return bool(best_opts & _READONLY_MOUNT_FLAGS)


def _compute_storage_readonly() -> bool:
    try:
        if not STORAGE_PATH.is_dir():
            return False
        try:
            mountinfo = Path("/proc/self/mountinfo").read_text(encoding="utf-8", errors="replace")
        except OSError:
            mountinfo = ""
        if _mount_is_readonly(mountinfo, str(STORAGE_PATH.resolve())):
            return True
        # Fallback for systems without mountinfo. NOT sufficient by itself:
        # in ext4's emergency state access(2) still answers "writable".
        return not os.access(STORAGE_PATH, os.W_OK)
    except OSError:
        return False


_readonly_cache = _TTLCache(10.0)


def storage_is_readonly() -> bool:
    """True when the storage drive cannot be written — in practice a drive
    Linux switched to read-only after a disk error. Everything still reads,
    so pages load while every save fails; the banner in base.html is how a
    person finds out. Checked at most every 10 s."""
    return _readonly_cache.get(_compute_storage_readonly)


def get_storage_info():
    """Return disk usage for the storage path."""
    try:
        total, used, free = shutil.disk_usage(str(STORAGE_PATH))
        return {
            "total_gb": round(total / (1024**3), 1),
            "used_gb": round(used / (1024**3), 1),
            "free_gb": round(free / (1024**3), 1),
            "percent": round((used / total) * 100, 1),
        }
    except OSError as e:
        logging.warning("Could not read disk usage: %s", e)
        return {"total_gb": 0, "used_gb": 0, "free_gb": 0, "percent": 0}


def _free_bytes() -> int:
    try:
        return shutil.disk_usage(str(STORAGE_PATH)).free
    except OSError:
        return 0


# Top-level content directories shown on the Status page. kolibri/ and
# ai_models/ are deliberately absent: Kolibri alone holds hundreds of thousands
# of hash-named files that mean nothing to a person and made every scan crawl.
CONTENT_DIRS = ("zim", "videos", "books", "pdfs", "maps", "apps", "drugs",
                "comms", "notes", "shared")
_RECENT_EXTS = {".zim", ".pdf", ".epub", ".mp4"}


def _empty_scan() -> dict:
    """What pages show until the first scan finishes: zero counts (cheap
    existence checks only), no recent files."""
    return {
        "stats": {name: {"count": 0, "size_gb": 0,
                         "exists": (STORAGE_PATH / name).exists()}
                  for name in CONTENT_DIRS},
        "recent": [],
    }


def _scan_storage() -> dict:
    """Walk each content directory ONCE and return both views of it:
    {"stats": {dir: {count, size_gb, exists}}, "recent": [20 newest files]}."""
    stats, recent = {}, []
    for name in CONTENT_DIRS:
        path = STORAGE_PATH / name
        if not path.exists():
            stats[name] = {"count": 0, "size_gb": 0, "exists": False}
            continue
        count, size = 0, 0
        try:
            for f in _safe_walk(path):
                count += 1
                try:
                    st = f.stat()
                except OSError:
                    continue
                size += st.st_size
                if f.suffix.lower() in _RECENT_EXTS:
                    recent.append((st.st_mtime, st.st_size, f))
                    if len(recent) > 400:           # bound memory on huge trees
                        recent.sort(key=lambda r: r[0], reverse=True)
                        del recent[20:]
        except OSError as e:
            logging.warning("storage scan failed in %s: %s", path, e)
        stats[name] = {"count": count, "size_gb": round(size / (1024**3), 2),
                       "exists": True}
    recent.sort(key=lambda r: r[0], reverse=True)
    return {
        "stats": stats,
        "recent": [{
            "name": f.name,
            "path": str(f.relative_to(STORAGE_PATH)),
            "size_mb": round(size / (1024**2), 1),
            "modified": datetime.fromtimestamp(mtime).isoformat(),
        } for mtime, size, f in recent[:20]],
    }


def _scan(wait: bool) -> dict:
    if wait:
        return _scan_cache.get(_scan_storage)
    return _scan_cache.peek(_scan_storage, default=None) or _empty_scan()


def get_content_stats(wait: bool = False) -> dict:
    """Per-category file counts and sizes. Never blocks a request by default:
    the scan runs in the background and the last result is returned meanwhile
    (zeros until the first scan after a restart completes). wait=True blocks
    until a current result exists."""
    return _scan(wait)["stats"]


def get_recent_downloads(wait: bool = False) -> list:
    """The 20 most recently modified content files (same scan, same rules)."""
    return _scan(wait)["recent"]


def storage_scan_ready() -> bool:
    """False until the first scan since startup has finished."""
    return _scan_cache.ready()


def warm_storage_scan() -> None:
    """Start the first scan now (called at startup) so the Status page usually
    has real numbers by the time someone opens it."""
    _scan_cache.peek(_scan_storage)


# ── Service probes ────────────────────────────────────────────────────────────
def check_service(svc_port: int) -> bool:
    """Check if a service is running on given port."""
    try:
        with socket.create_connection(("localhost", svc_port), timeout=TIMEOUT_SERVICE_CHECK):
            return True
    except (ConnectionRefusedError, OSError):
        return False


def _ollama_alive() -> bool:
    """Liveness of the Ollama server, local OR remote. A remote host cannot be
    probed with a localhost TCP dial, so hit its HTTP API instead."""
    if not OLLAMA_IS_REMOTE:
        return check_service(PORT_OLLAMA)
    try:
        with urllib.request.urlopen(
            f"{OLLAMA_BASE}/api/version", timeout=TIMEOUT_SERVICE_CHECK
        ) as r:
            return r.status == 200
    except (OSError, urllib.error.URLError):
        return False


def check_all_services() -> dict:
    """Check all services concurrently; wall-clock cost = one timeout period.
    The 'ai' row uses _ollama_alive so a remote SURVIVE_OLLAMA_HOST is probed
    over HTTP rather than a (always-failing) localhost dial."""
    def _probe(name: str, svc: dict) -> bool:
        if name == "ai":
            return _ollama_alive()
        return check_service(svc["port"])
    with ThreadPoolExecutor(max_workers=len(SERVICES)) as ex:
        futures = {name: ex.submit(_probe, name, svc) for name, svc in SERVICES.items()}
    return {
        name: {"running": future.result(), **SERVICES[name]}
        for name, future in futures.items()
    }


def _compute_connectivity() -> dict:
    """Probe outbound internet from the Pi itself (DNS-free TCP dial to public IPs)."""
    online = False
    for probe_host in ("1.1.1.1", "8.8.8.8"):
        try:
            with socket.create_connection((probe_host, 53), timeout=2):
                online = True
                break
        except OSError:
            continue
    return {"online": online}


_connectivity_cache = _TTLCache(30.0)  # re-probe at most every 30 s


# ── Memory budget for the AI model ────────────────────────────────────────────
def total_ram_mb() -> int:
    """This machine's RAM in MB. SURVIVE_RAM_MB overrides detection (same
    rule as ai/setup_ollama.sh) for containers that report the host's."""
    override = os.environ.get("SURVIVE_RAM_MB", "")
    if override.isdigit():
        return int(override)
    try:
        for line in Path("/proc/meminfo").read_text(encoding="ascii").splitlines():
            if line.startswith("MemTotal:"):
                return int(line.split()[1]) // 1024
    except (OSError, ValueError, IndexError):
        pass
    return 0


def ollama_memory_budget_mb(ram_mb: int = None) -> int:
    """Memory Ollama may use: total RAM minus what the OS, the dashboard,
    Kiwix, Kolibri and Jellyfin need. scripts/generate_services.sh writes the
    same figure into ollama.service as MemoryMax, so a model above it is
    killed on load rather than answering.

    KEEP IN SYNC with ollama_budget_mb() in ai/setup_ollama.sh — a test
    compares the two."""
    ram = total_ram_mb() if ram_mb is None else ram_mb
    if ram < 3072:
        reserve = 512
    elif ram < 6144:
        reserve = 1024
    elif ram < 14336:
        reserve = 2048
    else:
        reserve = 3072
    return max(ram - reserve, 768)


# ── Detached jobs (update, ZIM download, rescan) ──────────────────────────────
# Long scripts are launched detached from gunicorn and their state is
# reconstructed from disk (log tail + pid file + a finish marker the bash
# wrapper appends) because workers share no memory.
_ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except (OSError, OverflowError):
        return False
    return True


def _launch_detached(script: Path, args: list, log_file: Path, pid_file: Path,
                     marker: str) -> int:
    """Run a repo script detached from gunicorn, appending its output and a
    finish marker to log_file (state is reconstructed from disk because
    workers share no memory). Returns the pid."""
    log_file.parent.mkdir(parents=True, exist_ok=True)
    log_file.write_text("")
    cmd = ["bash", "-c",
           'bash "$0" "${@:2}" >>"$1" 2>&1; echo "' + marker + '$?" >>"$1"',
           str(script), str(log_file)] + [str(a) for a in args]
    proc = subprocess.Popen(  # pylint: disable=consider-using-with
        cmd, cwd=str(REPO_DIR),
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True,
    )
    pid_file.write_text(str(proc.pid))
    threading.Thread(target=proc.wait, daemon=True).start()
    return proc.pid


def _read_job_state(log_file: Path, pid_file: Path, marker: str, tail_lines: int = 20) -> dict:
    """Generic running/exit_code/log_tail reconstruction from a job's log+pid."""
    state = {"running": False, "exit_code": None, "log_tail": [], "started": None}
    if not log_file.exists():
        return state
    pid = None
    try:
        pid = int(pid_file.read_text().strip())
        state["started"] = datetime.fromtimestamp(pid_file.stat().st_mtime).isoformat()
    except (OSError, ValueError):
        pass
    try:
        size = log_file.stat().st_size
        with open(log_file, "rb") as fh:
            fh.seek(max(0, size - 8192))
            tail = fh.read().decode("utf-8", errors="replace")
        lines = [_ANSI_RE.sub("", ln).strip() for ln in tail.replace("\r", "\n").splitlines()
                 if ln.strip()]
    except OSError:
        lines = []
    for line in reversed(lines):
        if line.startswith(marker):
            try:
                state["exit_code"] = int(line[len(marker):])
            except ValueError:
                state["exit_code"] = -1
            break
    if state["exit_code"] is None and pid and _pid_alive(pid):
        state["running"] = True
    state["log_tail"] = [ln for ln in lines[-tail_lines:] if not ln.startswith(marker)]
    return state
