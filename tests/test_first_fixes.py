"""The phone menu, symlinks on the drive, the production server, and the
list of URLs behind the weekly link check."""

import importlib.util
import os
import re
import shlex
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent


# ── Phone menu ────────────────────────────────────────────────────────────────
# The links were hidden at 768px and below with nothing to open them, and the
# home page has no link to /drugs.

def test_phone_menu_button_controls_the_links(client):
    html = client.get("/").get_data(as_text=True)
    button = re.search(r'<button[^>]*id="navToggle"[^>]*>', html).group(0)
    assert 'aria-controls="navLinks"' in button
    assert 'aria-expanded="false"' in button
    links = html[html.index('id="navLinks"'):html.index('class="nav-search"')]
    assert 'href="/drugs"' in links
    assert ".nav-links.open" in html


# ── Symlinks on the drive ─────────────────────────────────────────────────────

@pytest.fixture
def linked_storage(server, tmp_path, monkeypatch):  # pylint: disable=unused-argument
    from blueprints import core, notes  # noqa: PLC0415 — needs the server fixture first
    storage = tmp_path / "storage"
    outside = tmp_path / "outside-secret.pdf"
    outside.write_bytes(b"x" * 3 * 1024 * 1024)
    for folder in (storage, storage / "pdfs" / "medical", storage / "shared",
                   storage / "apps" / "android"):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "real.pdf").write_bytes(b"real")
        (folder / "inside.pdf").symlink_to(folder / "real.pdf")
        (folder / "broken.pdf").symlink_to(storage / "gone.pdf")
        (folder / "escape.pdf").symlink_to(outside)
    monkeypatch.setattr(core, "STORAGE_PATH", storage)
    monkeypatch.setattr(notes, "STORAGE_PATH", storage)
    monkeypatch.setattr(notes, "SHARED_DIR", storage / "shared")
    return storage


@pytest.mark.parametrize("path", ["/files", "/category/medical", "/apps", "/shared"])
def test_listings_skip_broken_and_escaping_links(client, linked_storage, path):
    resp = client.get(path)
    assert resp.status_code == 200
    html = resp.get_data(as_text=True)
    assert "real" in html
    assert "inside" in html
    assert "broken" not in html
    assert "escape.pdf" not in html and ">escape<" not in html


# ── Production server ─────────────────────────────────────────────────────────
# The other tests use Flask's test client or the dev server, so a gunicorn
# update was never exercised. Start it with the flags the Pi's service uses.

def _service_command():
    unit = (REPO / "systemd" / "survive-dashboard.service").read_text()
    command = re.search(r"^ExecStart=(.*(?:\\\n.*)*)", unit, re.M).group(1)
    return shlex.split(command.replace("\\\n", " "))[1:]


@pytest.mark.skipif(importlib.util.find_spec("gunicorn") is None, reason="gunicorn not installed")
def test_dashboard_runs_under_gunicorn_with_the_service_flags(tmp_path):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    args = _service_command()
    args[args.index("--bind") + 1] = f"127.0.0.1:{port}"
    env = {**os.environ, "SURVIVE_STORAGE_PATH": str(tmp_path), "HOME": str(tmp_path)}
    log = tmp_path / "gunicorn.log"
    with log.open("w") as out, subprocess.Popen(
        [sys.executable, "-m", "gunicorn", *args], cwd=REPO / "web", env=env,
        stdout=out, stderr=subprocess.STDOUT,
    ) as proc:
        try:
            for path in ("/health", "/", "/files", "/drugs"):
                for _ in range(60):
                    try:
                        with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=5) as r:
                            assert r.status == 200
                            break
                    except urllib.error.HTTPError:
                        raise
                    except OSError:
                        assert proc.poll() is None, log.read_text()
                        time.sleep(0.5)
                else:
                    pytest.fail(f"{path} never answered\n{log.read_text()}")
        finally:
            proc.terminate()
            proc.wait(timeout=40)


# ── Weekly link check ─────────────────────────────────────────────────────────
# Its pattern matched nothing, so every run stopped before the first URL.

def test_url_list_is_full_and_public():
    out = subprocess.run(["bash", str(REPO / "scripts" / "list_download_urls.sh")],
                         capture_output=True, text=True, check=True).stdout
    urls = out.split()
    assert len(urls) > 150
    assert "https://f-droid.org/F-Droid.apk" in urls
    for url in urls:
        assert not re.search(r"[$*{}\"'`]|localhost|127\.0\.0\.1|10\.42\.|\.local\b", url), url
