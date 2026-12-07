"""Regression tests for failures seen on a real Pi after the blueprint split
and the model-tier change. Each test names the symptom it guards against."""

import io
import json
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent


# ── "No tab is highlighted any more" ───────────────────────────────────────────
# base.html compared request.endpoint to bare function names; once routes moved
# into blueprints ("index" -> "core.index") nothing matched.

def _active_tabs(client, path):
    html = client.get(path).get_data(as_text=True)
    return re.findall(r'<a href="([^"]+)" class="active"', html)


@pytest.mark.parametrize("path,tab", [
    ("/", "/"), ("/files", "/files"), ("/ai", "/ai"), ("/maps", "/maps"),
    ("/notes", "/notes"), ("/notes/new", "/notes"), ("/comms", "/comms"),
    ("/comms/morse", "/comms"), ("/comms/repeaters", "/comms"), ("/apps", "/apps"),
    ("/drugs", "/drugs"), ("/content", "/content"), ("/status", "/status"),
])
def test_nav_highlights_current_tab(client, path, tab):
    assert _active_tabs(client, path) == [tab]


@pytest.mark.parametrize("path", ["/login", "/search?q=water", "/shared", "/category/medical"])
def test_nav_highlights_nothing_on_pages_without_a_tab(client, path):
    assert _active_tabs(client, path) == []


def test_home_tab_is_not_active_everywhere(client):
    # "/" is a prefix of every path; only an exact match may light it up.
    assert "/" not in _active_tabs(client, "/files")


# ── "Status tab does not load" ─────────────────────────────────────────────────
# Opening the page walked the whole drive, twice, in the request — minutes on a
# full USB disk — and repeated that every 60 s.

def test_cache_never_serves_empty_as_fresh_just_after_boot(common, monkeypatch):
    # time.monotonic() starts near zero at boot. The old "now - 0.0 > ttl" test
    # called an EMPTY cache fresh for the first `ttl` seconds and returned None,
    # which the Status page then crashed on.
    monkeypatch.setattr(common.time, "monotonic", lambda: 5.0)
    cache = common._TTLCache(60.0)
    assert cache.get(lambda: {"real": True}) == {"real": True}


def test_cache_peek_returns_immediately_then_catches_up(common):
    cache = common._TTLCache(60.0)
    release = threading.Event()

    def slow():
        release.wait(5)
        return "computed"

    started = time.monotonic()
    assert cache.peek(slow, default="placeholder") == "placeholder"
    assert time.monotonic() - started < 0.5           # did not wait for slow()
    assert not cache.ready()
    release.set()
    for _ in range(100):
        if cache.ready():
            break
        time.sleep(0.02)
    assert cache.peek(slow, default="placeholder") == "computed"


def test_cache_peek_serves_stale_value_while_refreshing(common):
    cache = common._TTLCache(60.0)
    assert cache.get(lambda: "old") == "old"
    cache.invalidate()
    gate = threading.Event()

    def refresh():
        gate.wait(5)
        return "new"

    assert cache.peek(refresh, default="placeholder") == "old"   # stale, instantly
    gate.set()
    for _ in range(100):
        if cache.peek(refresh) == "new":
            break
        time.sleep(0.02)
    assert cache.peek(refresh) == "new"


def test_cache_survives_a_failing_refresh(common):
    cache = common._TTLCache(60.0)
    cache.get(lambda: "good")
    cache.invalidate()

    def boom():
        raise OSError("drive unplugged")

    assert cache.peek(boom) == "good"
    for _ in range(100):
        if not cache._refreshing:
            break
        time.sleep(0.02)
    assert not cache._refreshing            # a later refresh can still start
    assert cache.peek(lambda: "recovered") in ("good", "recovered")


def test_storage_scan_is_one_pass_and_skips_kolibri(common, storage):
    (storage / "pdfs").mkdir(exist_ok=True)
    (storage / "pdfs" / "scan_probe.pdf").write_bytes(b"x" * 2048)
    hashed = storage / "kolibri" / "content" / "storage" / "a" / "b"
    hashed.mkdir(parents=True, exist_ok=True)
    (hashed / "abcdef0123456789.mp4").write_bytes(b"x")
    try:
        scan = common._scan_storage()
        assert set(scan["stats"]) == set(common.CONTENT_DIRS)
        assert scan["stats"]["pdfs"]["count"] >= 1 and scan["stats"]["pdfs"]["exists"]
        names = [f["name"] for f in scan["recent"]]
        assert "scan_probe.pdf" in names
        assert "abcdef0123456789.mp4" not in names      # Kolibri's hashed files are noise
        assert "kolibri" not in scan["stats"]
    finally:
        (storage / "pdfs" / "scan_probe.pdf").unlink()
        (hashed / "abcdef0123456789.mp4").unlink()


def test_status_page_does_not_wait_for_the_scan(common, client, monkeypatch):
    monkeypatch.setattr(common, "_scan_cache", common._TTLCache(300.0))
    release = threading.Event()

    def slow_scan():
        release.wait(10)
        return common._empty_scan()

    monkeypatch.setattr(common, "_scan_storage", slow_scan)
    started = time.monotonic()
    try:
        assert client.get("/status").status_code == 200
        body = client.get("/api/status").get_json()
        assert client.get("/api/recent").get_json() == []
        assert client.get("/api/downloads").status_code == 200
    finally:
        release.set()
    assert time.monotonic() - started < 5, "a page waited on the storage scan"
    assert body["content_ready"] is False
    assert set(body["content"]) == set(common.CONTENT_DIRS)


# ── "Drugs tab shows a 500 server error" ───────────────────────────────────────
# A truncated / corrupt index raises sqlite3.DatabaseError, which is NOT an
# OperationalError, so the old handlers let it through as a 500.

@pytest.fixture
def damaged_drug_index(idx):
    idx.DRUG_INDEX_DB.write_bytes(b"this is not a sqlite database " * 200)
    idx._damage_logged.clear()
    yield idx.DRUG_INDEX_DB
    idx.DRUG_INDEX_DB.unlink(missing_ok=True)


def _accept_disclaimer(client):
    with client.session_transaction() as sess:
        sess["drug_disclaimer"] = True


def test_damaged_drug_index_is_not_a_500(client, idx, damaged_drug_index):
    _accept_disclaimer(client)
    assert idx.drug_index_state() == "damaged"
    assert idx._query_drug_index("amoxicillin") is None
    assert idx._drug_by_id(1) is None

    page = client.get("/drugs")
    assert page.status_code == 200
    assert b"index is damaged" in page.data
    assert b"build_drug_index.py" in page.data

    assert client.get("/drugs?q=amoxicillin").status_code == 200
    detail = client.get("/drugs/1")
    assert detail.status_code == 302 and detail.headers["Location"].endswith("/drugs")
    api = client.get("/api/drugs/interactions?a=1&b=warfarin")
    assert api.status_code == 404 and api.is_json


def test_missing_drug_index_still_says_not_downloaded(client, idx):
    _accept_disclaimer(client)
    idx.DRUG_INDEX_DB.unlink(missing_ok=True)
    page = client.get("/drugs")
    assert page.status_code == 200
    assert b"not downloaded yet" in page.data and b"index is damaged" not in page.data


def test_damaged_filename_index_is_discarded_not_fatal(client, idx):
    idx.INDEX_DB.write_bytes(b"garbage" * 500)
    try:
        assert idx._query_search_index("doctor") is None     # -> caller falls back to the walk
        assert not idx.INDEX_DB.exists()                     # removed so it rebuilds
        idx.INDEX_DB.write_bytes(b"garbage" * 500)
        assert idx._index_meta() == {"built_at": None, "count": 0}
        assert client.get("/search?q=doctor").status_code == 200
    finally:
        idx.INDEX_DB.unlink(missing_ok=True)


def test_damaged_document_index_is_not_fatal(client, idx):
    idx.CONTENT_INDEX_DB.write_bytes(b"garbage" * 500)
    idx._damage_logged.clear()
    try:
        assert idx._query_doc_index("water") is None
        assert client.get("/search?q=water").status_code == 200
    finally:
        idx.CONTENT_INDEX_DB.unlink(missing_ok=True)


def test_healthy_drug_index_reports_ok(idx):
    conn = sqlite3.connect(str(idx.DRUG_INDEX_DB))
    conn.execute("CREATE TABLE drugs (id INTEGER PRIMARY KEY, brand_name TEXT)")
    conn.commit()
    conn.close()
    try:
        assert idx.drug_index_state() == "ok"
    finally:
        idx.DRUG_INDEX_DB.unlink(missing_ok=True)


# ── "There are four AI choices and only one works" ─────────────────────────────
# Models too large for the Pi are killed while loading; the page listed them
# like any other and the failure read "AI service error (HTTP 500)".

GB = 1024 ** 3


def test_models_too_large_for_this_pi_are_flagged(ai, monkeypatch):
    monkeypatch.setattr(ai, "ollama_memory_budget_mb", lambda: 5852)      # an 8 GB Pi
    notes = ai._model_fit_notes([
        {"name": "qwen3.5:4b", "size": int(3.3 * GB)},
        {"name": "gemma4:e2b", "size": int(4.6 * GB)},
        {"name": "gemma4:e4b", "size": int(6.6 * GB)},
        {"name": "llama3.2:1b", "size": int(1.3 * GB)},
        {"name": "odd", "size": None},
    ])
    assert list(notes) == ["gemma4:e4b"]
    assert "too large" in notes["gemma4:e4b"]


def test_remote_ollama_is_not_judged_by_local_memory(ai, monkeypatch):
    monkeypatch.setattr(ai, "OLLAMA_IS_REMOTE", True)
    assert ai._model_fit_notes([{"name": "gemma4:12b", "size": 80 * GB}]) == {}


class _FakeTags:
    def __init__(self, payload):
        self._payload = json.dumps(payload).encode()

    def read(self):
        return self._payload

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def test_ai_page_lists_fitting_models_first_and_marks_the_rest(ai, client, monkeypatch):
    tags = {"models": [{"name": "gemma4:e4b", "size": int(6.6 * GB)},
                       {"name": "survive:latest", "size": int(3.3 * GB)},
                       {"name": "llama3.2:1b", "size": int(1.3 * GB)}]}
    monkeypatch.setattr(ai, "_ollama_alive", lambda: True)
    monkeypatch.setattr(ai, "ollama_memory_budget_mb", lambda: 5852)
    monkeypatch.setattr(ai.urllib.request, "urlopen", lambda *a, **k: _FakeTags(tags))
    html = client.get("/ai").get_data(as_text=True)
    options = re.findall(r'<option value="([^"]+)">([^<]*)</option>', html)
    assert [name for name, _ in options] == ["survive:latest", "llama3.2:1b", "gemma4:e4b"]
    assert "too large" in dict(options)["gemma4:e4b"]
    assert "too large" not in dict(options)["survive:latest"]


@pytest.mark.parametrize("ollama_error", [
    "llama-server process has terminated: signal: killed",
    "model requires more system memory (7.3 GiB) than is available (3.1 GiB)",
])
def test_load_failure_is_explained_not_just_http_500(ai, client, monkeypatch, ollama_error):
    def refuse(req, timeout=None):
        raise urllib.error.HTTPError(req.full_url, 500, "Internal Server Error", {},
                                     io.BytesIO(json.dumps({"error": ollama_error}).encode()))

    monkeypatch.setattr(ai, "_retrieve_context", lambda query: [])
    monkeypatch.setattr(ai.urllib.request, "urlopen", refuse)
    resp = client.post("/api/ai/chat", json={"message": "hi", "model": "gemma4:e4b"})
    assert resp.status_code == 502
    message = resp.get_json()["error"]
    assert "gemma4:e4b" in message and "memory" in message and "llama3.2:1b" in message
    assert ollama_error[:40] in message


def test_other_ollama_errors_keep_their_detail(ai):
    msg = ai._ollama_error_message("x", 500, json.dumps({"error": "template: bad syntax"}))
    assert msg == "AI service error (HTTP 500): template: bad syntax"
    assert ai._ollama_error_message("x", 503, "") == "AI service error (HTTP 503)"


def test_error_line_inside_the_stream_reaches_the_browser(ai, client, monkeypatch):
    class Upstream:
        def __iter__(self):
            return iter([b'{"message":{"content":"Boil "}}\n',
                         b'{"error":"llama-server process has terminated: signal: killed"}\n'])

        def close(self):
            pass

    monkeypatch.setattr(ai, "_retrieve_context", lambda query: [])
    monkeypatch.setattr(ai.urllib.request, "urlopen", lambda req, timeout=None: Upstream())
    lines = [json.loads(ln) for ln in
             client.post("/api/ai/chat", json={"message": "hi"}).get_data(as_text=True).splitlines()]
    assert lines[1] == {"delta": "Boil "}
    assert "could not be loaded" in lines[-1]["error"]
    assert not any("done" in ln for ln in lines)


# ── Sessions that worked on one request and not the next ───────────────────────

def test_workers_starting_together_share_one_secret_key(server, tmp_path, monkeypatch):
    """Two gunicorn workers booting at once must end up with the SAME key, or
    cookies signed by one are rejected by the other until the next restart."""
    monkeypatch.delenv("SECRET_KEY", raising=False)
    monkeypatch.setattr(server, "WEB_DIR", tmp_path / "web")

    class App:
        secret_key = None

    apps = [App() for _ in range(8)]
    barrier = threading.Barrier(len(apps))

    def boot(app):
        barrier.wait()
        server._configure_secret_key(app)

    threads = [threading.Thread(target=boot, args=(a,)) for a in apps]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    keys = {a.secret_key for a in apps}
    assert len(keys) == 1 and len(keys.pop()) == 64
    key_file = tmp_path / "config" / ".secret_key"
    assert key_file.stat().st_mode & 0o777 == 0o600
    assert list((tmp_path / "config").glob("*.tmp")) == []


@pytest.mark.parametrize("content", [b"", b"\n", b"\x00" * 64, b"short"])
def test_a_key_file_that_holds_no_key_is_replaced(server, tmp_path, monkeypatch, content):
    """Seen on a real Pi: /drugs answered 500 while every other tab worked.
    An empty .secret_key gives Flask no key, so any page that renders a form
    (csrf_token() writes the session) fails. An unusable file must be replaced,
    not trusted because it exists."""
    monkeypatch.delenv("SECRET_KEY", raising=False)
    monkeypatch.setattr(server, "WEB_DIR", tmp_path / "web")
    key_file = tmp_path / "config" / ".secret_key"
    key_file.parent.mkdir()
    key_file.write_bytes(content)

    class App:
        secret_key = None

    app = App()
    server._configure_secret_key(app)
    assert len(app.secret_key) == 64
    assert key_file.read_text() == app.secret_key
    assert key_file.stat().st_mode & 0o777 == 0o600


def test_a_good_key_file_is_kept(server, tmp_path, monkeypatch):
    monkeypatch.delenv("SECRET_KEY", raising=False)
    monkeypatch.setattr(server, "WEB_DIR", tmp_path / "web")
    key_file = tmp_path / "config" / ".secret_key"
    key_file.parent.mkdir()
    key_file.write_text("k" * 40 + "\n")

    class App:
        secret_key = None

    app = App()
    server._configure_secret_key(app)
    assert app.secret_key == "k" * 40
    assert key_file.read_text() == "k" * 40 + "\n"


def test_form_pages_render_for_a_first_time_visitor(client):
    """The pages that call csrf_token() for an anonymous visitor."""
    for path in ("/drugs", "/shared"):
        assert client.get(path).status_code == 200, path


# ── Is the running dashboard actually the new code? ────────────────────────────

def test_health_reports_the_running_build(client, cfg):
    body = client.get("/health").get_json()
    assert body["status"] == "ok"
    assert body["build"] == cfg.BUILD_ID


# ── "Lots of features stopped working" — the storage drive went read-only ──────
# Linux remounts a filesystem read-only after a disk error. Reads still work,
# so the dashboard looked healthy while every save failed and nothing said why.

def test_read_only_drive_shows_a_banner_and_is_reported(common, client, monkeypatch):
    common._readonly_cache.invalidate()
    assert b"storage drive is read-only" not in client.get("/").data
    assert client.get("/api/status").get_json()["storage"]["read_only"] is False

    monkeypatch.setattr(common, "_mount_is_readonly", lambda mountinfo, path: True)
    common._readonly_cache.invalidate()
    try:
        for path in ("/", "/status", "/notes", "/ai", "/drugs"):
            page = client.get(path)
            assert page.status_code == 200, path
            assert b"storage drive is read-only" in page.data, path
            assert b"scripts/doctor.sh" in page.data
        assert client.get("/api/status").get_json()["storage"]["read_only"] is True
    finally:
        common._readonly_cache.invalidate()


# Lines as /proc/self/mountinfo prints them. The third is the state seen on a
# real Pi after disk read errors: findmnt showed "rw,noatime,emergency_ro".
_MOUNTINFO = """\
25 1 179:2 / / rw,noatime shared:1 - ext4 /dev/mmcblk0p2 rw
36 25 8:0 / /mnt/survive {opts} shared:5 - ext4 /dev/sda {superopts}
40 25 8:16 / /mnt/survive\\040two rw,noatime shared:6 - ext4 /dev/sdb rw
"""


@pytest.mark.parametrize("opts,superopts,expected", [
    ("rw,noatime", "rw", False),
    ("ro,noatime", "ro", True),
    ("rw,noatime", "rw,emergency_ro", True),            # ext4 error state: still says rw
    ("rw,noatime", "rw,errors=remount-ro", False),      # the policy, not the state
])
def test_read_only_state_is_read_from_mount_options(common, opts, superopts, expected):
    info = _MOUNTINFO.format(opts=opts, superopts=superopts)
    assert common._mount_is_readonly(info, "/mnt/survive") is expected
    assert common._mount_is_readonly(info, "/mnt/survive/notes/x.md") is expected
    assert common._mount_is_readonly(info, "/home/pi") is False          # root fs is rw
    assert common._mount_is_readonly(info, "/mnt/survive two/a") is False  # its own, healthy, mount
    assert common._mount_is_readonly(info, "/mnt/survive-other") is False  # prefix, not a child


def test_emergency_read_only_is_detected_even_though_access_says_writable(common, monkeypatch):
    """The trap: in ext4's emergency state access(2) still returns success, so
    a check built on os.access (or `test -w`) reports a healthy drive."""
    info = _MOUNTINFO.format(opts="rw,noatime", superopts="rw,emergency_ro")
    monkeypatch.setattr(common.os, "access", lambda path, mode: True)
    monkeypatch.setattr(common.Path, "read_text", lambda self, **kw: info)
    monkeypatch.setattr(common.Path, "resolve", lambda self: common.Path("/mnt/survive"))
    monkeypatch.setattr(common.Path, "is_dir", lambda self: True)
    assert common._compute_storage_readonly() is True


def test_missing_storage_is_not_called_read_only(common, monkeypatch, tmp_path):
    monkeypatch.setattr(common, "STORAGE_PATH", tmp_path / "not-there")
    assert common._compute_storage_readonly() is False


# ── The Status page's Downloads card must describe what is really there ────────

@pytest.fixture
def dl_storage(sysm, tmp_path, monkeypatch):
    """An empty storage dir for the status blueprint alone (the session-wide
    one is shared with tests that fill it with files)."""
    monkeypatch.setattr(sysm, "STORAGE_PATH", tmp_path)
    return tmp_path


def _dl(sysm, monkeypatch, sizes=None, running=()):
    """_compute_download_status() with a fixed scan result and process list."""
    sizes = sizes or {}
    monkeypatch.setattr(sysm, "get_content_stats", lambda: {
        d: {"count": 1, "size_gb": gb, "exists": True} for d, gb in sizes.items()})
    monkeypatch.setattr(sysm, "_running_download_scripts", lambda: set(running))
    status = sysm._compute_download_status()
    return status, {c["id"]: c for c in status["categories"]}


def test_files_on_disk_do_not_mean_a_download_is_running(sysm, dl_storage, monkeypatch):
    """Seen on a real Pi: 'DOWNLOADING' on four categories with nothing running.
    It only meant 'has files but was never marked complete'."""
    _, cats = _dl(sysm, monkeypatch, sizes={"zim": 456.71, "drugs": 1.75})
    assert cats["kiwix"]["status"] == "partial"
    assert cats["drugs"]["status"] == "partial"
    assert cats["videos"]["status"] == "pending"


def test_downloading_means_the_script_is_running(sysm, dl_storage, monkeypatch):
    _, cats = _dl(sysm, monkeypatch, sizes={"zim": 10}, running={"kiwix_content.sh", "videos.sh"})
    assert cats["kiwix"]["status"] == "in_progress"
    assert cats["videos"]["status"] == "in_progress"       # just started, nothing on disk yet
    assert cats["maps"]["status"] == "pending"


def test_a_completed_category_stays_complete_while_it_is_refreshed(sysm, dl_storage, monkeypatch):
    (dl_storage / ".download_progress").write_text("videos\n")
    status, cats = _dl(sysm, monkeypatch, sizes={"videos": 204.19}, running={"videos.sh"})
    assert cats["videos"]["status"] == "complete"
    assert status["complete"] == 1


def test_kolibri_is_not_reported_as_zero_gb_pending(sysm, dl_storage, monkeypatch):
    """The storage scan skips kolibri/ on purpose, so its size is unknown —
    which the card showed as '0 / 200 GB, PENDING' however much was installed."""
    _, cats = _dl(sysm, monkeypatch)
    assert cats["kolibri"]["measured"] is False and cats["kolibri"]["size_gb"] is None
    assert cats["kolibri"]["status"] == "pending"
    # Kolibri's own databases exist as soon as it has run once; only imported
    # channel content counts.
    (dl_storage / "kolibri").mkdir()
    (dl_storage / "kolibri" / "db.sqlite3").write_text("x")
    _, cats = _dl(sysm, monkeypatch)
    assert cats["kolibri"]["status"] == "pending"
    (dl_storage / "kolibri" / "content" / "storage" / "a").mkdir(parents=True)
    _, cats = _dl(sysm, monkeypatch)
    assert cats["kolibri"]["has_content"] is True
    assert cats["kolibri"]["status"] == "partial"


def test_failed_downloads_are_counted_once_per_item(sysm, dl_storage, monkeypatch):
    """Two categories were COMPLETE on a Pi whose log held 413 failed items."""
    logs = dl_storage / ".logs"
    logs.mkdir(exist_ok=True)
    (logs / "failed_downloads.log").write_text(
        "2026-08-22 12:07:06 FAILED [Peace Corps: PC_Agroforestry] https://example.org/a.pdf\n"
        "2026-08-23 09:00:00 FAILED [Peace Corps: PC_Agroforestry] https://example.org/a.pdf\n"
        "2026-08-22 12:07:17 FAILED [WHO Field Guide] https://example.org/b.pdf\n")
    (dl_storage / "zim").mkdir(exist_ok=True)
    (dl_storage / "zim" / ".failed_downloads.log").write_text(
        "2026-08-22T12:00:00-05:00 wikipedia_en_all :: checksum mismatch\n")
    status, _ = _dl(sysm, monkeypatch)
    assert status["failed"]["count"] == 3
    assert len(status["failed"]["files"]) == 2
    assert re.fullmatch(r"\d{4}-\d\d-\d\d", status["failed"]["last"])


def test_no_failure_logs_means_no_failures(sysm, dl_storage, monkeypatch):
    status, _ = _dl(sysm, monkeypatch)
    assert status["failed"] == {"count": 0, "last": None, "files": []}


def test_an_old_log_is_not_shown_as_current_activity(sysm, dl_storage, monkeypatch):
    """The card showed a months-old 'FAILED ...' line as if it were live."""
    logs = dl_storage / ".logs"
    logs.mkdir(exist_ok=True)
    failed = logs / "failed_downloads.log"
    failed.write_text("2026-08-22 12:07:23 FAILED [Red Cross] https://example.org/x.pdf\n")
    old = logs / "videos.log"
    old.write_text("[download] 100% of 12.3MiB\n")
    stale = time.time() - 3600
    os.utime(old, (stale, stale))
    assert sysm._tail_active_log() is None                  # failures and history are not activity
    os.utime(old, None)
    assert sysm._tail_active_log() == {"file": "videos.log", "line": "[download] 100% of 12.3MiB"}


def test_download_scripts_are_found_in_the_process_list(sysm):
    """Reads /proc: this test process is not a download script; a child is."""
    assert sysm._running_download_scripts() == set()
    script = REPO / "download" / "videos.sh"
    assert script.exists()
    # Same shape as `bash download/videos.sh ...`: the script path is in argv.
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)", str(script)])
    try:
        time.sleep(0.2)
        assert sysm._running_download_scripts() == {"videos.sh"}
    finally:
        child.kill()
        child.wait()


def test_download_categories_match_the_orchestrator():
    """Ids must be download_all.sh's run_category names, and each script the
    one it runs — the card reads completion by id and liveness by script."""
    from constants import DOWNLOAD_CATEGORIES
    text = (REPO / "download" / "download_all.sh").read_text()
    wired = dict(re.findall(r"^\s*run_category\s+(\S+)\s+\S+\s+(\S+\.sh)", text, re.M))
    assert {c["id"]: c["script"] for c in DOWNLOAD_CATEGORIES} == wired
    for cat in DOWNLOAD_CATEGORIES:
        assert (REPO / "download" / cat["script"]).exists()


def test_status_page_renders_every_download_state(client, sysm, dl_storage, monkeypatch):
    (dl_storage / ".download_progress").write_text("videos\n")
    monkeypatch.setattr(sysm, "get_content_stats", lambda: {
        "zim": {"count": 9, "size_gb": 456.71, "exists": True},
        "videos": {"count": 9, "size_gb": 204.19, "exists": True}})
    monkeypatch.setattr(sysm, "_running_download_scripts", lambda: {"maps.sh"})
    sysm._downloads_cache.invalidate()
    try:
        page = client.get("/status")
    finally:
        sysm._downloads_cache.invalidate()
    assert page.status_code == 200
    html = page.get_data(as_text=True)
    for label in ("COMPLETE", "DOWNLOADING", "NOT CONFIRMED", "NOT DOWNLOADED"):
        assert label in html, label
    assert "download_all.sh --only kiwix" in html
    assert "size not measured" not in html and "nothing downloaded" in html   # kolibri: empty
