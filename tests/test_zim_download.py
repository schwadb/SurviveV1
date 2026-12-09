"""download/kiwix_content.sh and the download_all.sh summary.

Field case: on a drive with 90 GB free the run reached the 170 GB Khan Academy
archive, could not fit it, and the script ended right there — `set -e` plus a
bare `download_zim` call. Every title listed after it (medical references, the
expansion pack, TED) was never attempted, and download_all.sh then printed
"Download Complete — All selected content downloaded".

The script is run here against stand-ins for curl/aria2c/wget/kiwix-manage.
"""
import os
import sqlite3
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
KIWIX = REPO / "download" / "kiwix_content.sh"
KHAN_ID = "c9d7f950ab6b5a1199e3d6c10d7f0103"

STUBS = {
    # HEAD requests report a size (huge for names in $STUB_BIG); mirror
    # directory listings are unavailable, so pinned file names are used.
    "curl": r"""#!/usr/bin/env bash
url="${!#}"
if [[ " $* " == *" -sIL "* ]]; then
    size=2097152
    for big in $STUB_BIG; do [[ "$url" == *"$big"* ]] && size=900000000000000; done
    printf 'HTTP/2 200\r\ncontent-length: %s\r\n' "$size"
    exit 0
fi
exit 22
""",
    # Writes a 2 MB file with ZIM magic; fails for names in $STUB_FAIL.
    "aria2c": r"""#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in --dir=*) dir="${a#--dir=}" ;; --out=*) out="${a#--out=}" ;; esac
done
for bad in $STUB_FAIL; do [[ "$out" == *"$bad"* ]] && exit 1; done
printf 'ZIM\x04' > "$dir/$out" && truncate -s 2M "$dir/$out"
""",
    "wget": "#!/usr/bin/env bash\nexit 1\n",            # no checksum sidecars
    "kiwix-manage": "#!/usr/bin/env bash\nexit 0\n",
}


@pytest.fixture()
def box(tmp_path):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    for name, body in STUBS.items():
        (bindir / name).write_text(body)
        (bindir / name).chmod(0o755)
    storage = tmp_path / "storage"
    storage.mkdir()
    environ = {
        **os.environ,
        "PATH": f"{bindir}:{os.environ['PATH']}",
        "SURVIVE_CONF": str(tmp_path / "no-such.conf"),
        "SURVIVE_KOLIBRI_BIN": str(tmp_path / "no-kolibri"),   # Kolibri not installed
        "STUB_BIG": "", "STUB_FAIL": "",
    }
    for leak in ("KOLIBRI_KHAN", "CONTENT_KOLIBRI"):
        environ.pop(leak, None)
    return {"storage": storage, "environ": environ, "tmp": tmp_path}


def _run(box, *args, **extra):
    return subprocess.run(
        ["bash", str(KIWIX), "--storage", str(box["storage"]), *args],
        env={**box["environ"], **extra}, capture_output=True, text=True, timeout=120, check=False)


def _zims(box, pattern):
    return list((box["storage"] / "zim").rglob(pattern))


def _failed(box):
    log = box["storage"] / "zim" / ".failed_downloads.log"
    return log.read_text().splitlines() if log.exists() else []


def _kolibri_db(box, resources):
    """A Kolibri database that lists Khan Academy; `resources` is NULL until
    the channel's lessons have actually been imported."""
    home = box["storage"] / "kolibri"
    home.mkdir()
    con = sqlite3.connect(home / "db.sqlite3")
    con.execute("CREATE TABLE content_channelmetadata (id TEXT, name TEXT, total_resource_count INT)")
    con.execute("INSERT INTO content_channelmetadata VALUES (?, 'Khan Academy', ?)", (KHAN_ID, resources))
    con.commit()
    con.close()


# ── One failure must not end the run ─────────────────────────────────────────

def test_a_title_that_cannot_fit_does_not_hide_the_titles_after_it(box):
    proc = _run(box, STUB_BIG="khanacademy")
    assert proc.returncode == 2, proc.stdout[-2000:] + proc.stderr
    assert not _zims(box, "khanacademy_*.zim")
    for later in ("medlineplus*.zim", "mdwiki_*.zim", "zimgit-water_*.zim", "ted_mul_science_*.zim"):
        assert _zims(box, later), f"{later} was never attempted"
    failed = _failed(box)
    assert len(failed) == 1 and "Khan Academy EN :: insufficient disk space" in failed[0]
    assert "Kiwix library updated" in proc.stdout          # the library was still registered
    assert "Some downloads failed" in proc.stdout          # and the summary was reached


def test_a_failed_transfer_is_recorded_and_the_run_continues(box):
    proc = _run(box, STUB_FAIL="mdwiki wikipedia_en")
    assert proc.returncode == 2
    assert not _zims(box, "mdwiki_*.zim") and _zims(box, "ted_mul_science_*.zim")
    assert len(_failed(box)) == 2


def test_a_clean_run_exits_zero_and_a_rerun_downloads_nothing(box):
    first = _run(box)
    assert first.returncode == 0, first.stdout[-2000:] + first.stderr
    assert _failed(box) == []
    count = len(_zims(box, "*.zim"))
    again = _run(box, STUB_FAIL="zim")                     # any transfer would fail now
    assert again.returncode == 0 and len(_zims(box, "*.zim")) == count


# ── Khan Academy is stored once ──────────────────────────────────────────────

def test_khan_archive_is_skipped_when_kolibri_already_has_khan_academy(box):
    _kolibri_db(box, resources=27701)
    proc = _run(box, STUB_BIG="khanacademy")
    assert proc.returncode == 0, proc.stdout[-2000:]
    assert not _zims(box, "khanacademy_*.zim") and _failed(box) == []
    assert "delivered through Kolibri" in proc.stdout


def test_khan_archive_is_skipped_when_kolibri_is_installed_and_will_import_it(box):
    kolibri = box["tmp"] / "kolibri"
    kolibri.write_text("#!/bin/sh\n")
    kolibri.chmod(0o755)
    proc = _run(box, SURVIVE_KOLIBRI_BIN=str(kolibri))
    assert proc.returncode == 0 and not _zims(box, "khanacademy_*.zim")


@pytest.mark.parametrize("extra", [
    {},                                                     # Kolibri not installed
    {"KOLIBRI_KHAN": "N"},
    {"CONTENT_KOLIBRI": "N"},
])
def test_khan_archive_is_downloaded_when_kolibri_will_not_carry_it(box, extra):
    if extra:
        kolibri = box["tmp"] / "kolibri"
        kolibri.write_text("#!/bin/sh\n")
        kolibri.chmod(0o755)
        extra = {**extra, "SURVIVE_KOLIBRI_BIN": str(kolibri)}
    proc = _run(box, **extra)
    assert proc.returncode == 0 and _zims(box, "khanacademy_*.zim")


def test_a_khan_channel_without_its_lessons_does_not_count(box):
    _kolibri_db(box, resources=None)                        # importchannel ran, importcontent did not
    proc = _run(box)
    assert proc.returncode == 0 and _zims(box, "khanacademy_*.zim")


def test_asking_for_the_khan_archive_by_name_always_fetches_it(box):
    _kolibri_db(box, resources=27701)
    proc = _run(box, "--only", "khan")
    assert proc.returncode == 0 and _zims(box, "khanacademy_*.zim")


# ── download_all.sh tells the truth at the end ───────────────────────────────

def _download_all(tmp_path, kolibri_stub_body):
    storage = tmp_path / "storage"
    storage.mkdir()
    stub = tmp_path / "kolibri"
    stub.write_text(kolibri_stub_body)
    stub.chmod(0o755)
    conf = tmp_path / "survive.conf"         # the config file wins over the environment
    conf.write_text('KOLIBRI_KHAN="N"\n')
    proc = subprocess.run(
        ["bash", str(REPO / "download" / "download_all.sh"),
         "--storage", str(storage), "--only", "kolibri"],
        env={**os.environ, "SURVIVE_KOLIBRI_BIN": str(stub), "SURVIVE_CONF": str(conf),
             "SURVIVE_KOLIBRI_STUDIO_URL": f"file://{tmp_path}/no-studio",
             "SURVIVE_SPACE_MARGIN_MB": "0", "SURVIVE_MIN_FREE_GB": "0"},
        capture_output=True, text=True, timeout=120, check=False)
    progress = storage / ".download_progress"
    return proc, (progress.read_text() if progress.exists() else "")


def test_download_all_reports_an_unfinished_category(tmp_path):
    proc, progress = _download_all(tmp_path, "#!/bin/sh\necho 'boom' >&2\nexit 1\n")
    out = proc.stdout + proc.stderr
    assert proc.returncode == 1
    assert "NOT everything was downloaded" in out and "--only kolibri" in out
    assert "All selected content downloaded" not in out
    assert "kolibri" not in progress


def test_download_all_reports_success_only_when_everything_finished(tmp_path):
    proc, progress = _download_all(tmp_path, "#!/bin/sh\nexit 0\n")
    out = proc.stdout + proc.stderr
    assert proc.returncode == 0, out[-1500:]
    assert "All selected content downloaded" in out
    assert "kolibri" in progress
