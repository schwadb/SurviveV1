"""download/kolibri_content.sh and download/app_depot.sh.

kolibri_content.sh shipped with eleven channel ids of which ten did not exist,
hid every error, and called an undefined `warn` on the first failure — so it
never imported anything and never said why. These run it against a stub
`kolibri` and a Studio API served from disk.
"""
import json
import os
import re
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "download" / "kolibri_content.sh"

CK12 = "1d8f6d84618153c18c695d85074952a7"
PHET = "197934f144305350b5820c7c4dd8e194"
KHAN = "c9d7f950ab6b5a1199e3d6c10d7f0103"

STUB = """#!/usr/bin/env bash
# Stand-in for the kolibri CLI: records every call, fails for ids in $FAIL_IDS.
echo "$*" >> "$STUB_CALLS"
if [[ "$1 $2" == "manage listchannels" ]]; then
    cat "$STUB_INSTALLED" 2>/dev/null
    exit 0
fi
for bad in $FAIL_IDS; do
    if [[ "$*" == *"$bad"* ]]; then echo "404 Client Error: Not Found" >&2; exit 1; fi
done
exit 0
"""


@pytest.fixture()
def env(tmp_path):
    storage = tmp_path / "storage"
    (storage / "zim" / "education").mkdir(parents=True)
    stub = tmp_path / "kolibri"
    stub.write_text(STUB)
    stub.chmod(0o755)
    studio = tmp_path / "studio" / "api" / "public" / "v1" / "channels" / "lookup"
    studio.mkdir(parents=True)
    for cid in (CK12, PHET, KHAN):
        (studio / cid).write_text(json.dumps([{"id": cid, "published_size": 5_000_000.0}]))
    return {
        "storage": storage,
        "calls": tmp_path / "calls.txt",
        "installed": tmp_path / "installed.txt",
        "environ": {
            **os.environ,
            "SURVIVE_CONF": str(tmp_path / "no-such.conf"),
            "SURVIVE_KOLIBRI_BIN": str(stub),
            "SURVIVE_KOLIBRI_STUDIO_URL": f"file://{tmp_path / 'studio'}",
            "STUB_CALLS": str(tmp_path / "calls.txt"),
            "STUB_INSTALLED": str(tmp_path / "installed.txt"),
            "FAIL_IDS": "",
        },
    }


def _run(env, **extra):
    proc = subprocess.run(
        ["bash", str(SCRIPT), "--storage", str(env["storage"])],
        env={**env["environ"], **extra}, capture_output=True, text=True, timeout=60, check=False)
    calls = env["calls"].read_text().splitlines() if env["calls"].exists() else []
    return proc, calls


def _khan_zim(env):
    zim = env["storage"] / "zim" / "education" / "khanacademy_en_all_2023-03.zim"
    with open(zim, "wb") as fh:
        fh.truncate(2 * 1024 ** 3)          # sparse: 2 GB apparent, no disk used


def test_every_channel_is_imported_then_its_content(env):
    proc, calls = _run(env)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    for cid in (CK12, PHET, KHAN):
        assert f"manage importchannel network {cid}" in calls
        assert f"manage importcontent network {cid}" in calls
        assert (calls.index(f"manage importchannel network {cid}")
                < calls.index(f"manage importcontent network {cid}"))
    assert "ready" in proc.stdout
    # It must not start or stop the server: imports work while the service
    # runs, and `kolibri stop` used to take the Education tab down with it.
    assert not any(c.startswith(("start", "stop")) for c in calls)


def test_khan_academy_is_not_stored_twice(env):
    _khan_zim(env)
    proc, calls = _run(env)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert not any(KHAN in c for c in calls)
    assert "already on this drive as a ZIM" in proc.stdout
    assert any(CK12 in c for c in calls) and any(PHET in c for c in calls)


def test_khan_academy_can_be_forced_or_refused(env):
    _khan_zim(env)
    _, calls = _run(env, KOLIBRI_KHAN="Y")
    assert any(KHAN in c for c in calls)
    env["calls"].unlink()
    (env["storage"] / "zim" / "education" / "khanacademy_en_all_2023-03.zim").unlink()
    _, calls = _run(env, KOLIBRI_KHAN="N")
    assert not any(KHAN in c for c in calls)


def test_a_failed_channel_fails_the_run_but_not_the_others(env):
    proc, calls = _run(env, FAIL_IDS=CK12)
    assert proc.returncode == 1
    assert "INCOMPLETE" in proc.stderr
    assert "404 Client Error" in proc.stdout              # the reason is shown, not hidden
    assert f"manage importcontent network {PHET}" in calls  # carried on past the failure
    assert f"manage importcontent network {CK12}" not in calls
    failed = (env["storage"] / ".logs" / "failed_downloads.log").read_text()
    assert "CK-12" in failed and failed.count("FAILED") == 1


def test_a_channel_that_cannot_fit_is_skipped_and_reported(env):
    proc, calls = _run(env, SURVIVE_SPACE_MARGIN_MB=str(10 ** 9))
    assert proc.returncode == 1
    assert "does not have that much free" in proc.stdout
    assert not any("importc" in c for c in calls)


def test_an_installed_channel_is_topped_up_even_when_space_is_tight(env):
    """Re-running must be able to finish a channel that is already there; the
    size check is for starting a new one."""
    env["installed"].write_text(f"1  {PHET}  PhET Interactive Simulations\n")
    proc, calls = _run(env, SURVIVE_SPACE_MARGIN_MB=str(10 ** 9), KOLIBRI_KHAN="N")
    assert f"manage importcontent network {PHET}" in calls
    assert f"manage importcontent network {CK12}" not in calls
    assert proc.returncode == 1                            # CK-12 still missing


def test_missing_kolibri_is_an_error_with_a_way_out(env):
    proc, _ = _run(env, SURVIVE_KOLIBRI_BIN=str(env["storage"] / "nope"))
    assert proc.returncode == 1
    assert "not installed" in proc.stderr and "CONTENT_KOLIBRI" in proc.stderr


# ── Every download script ────────────────────────────────────────────────────

_LOG_HELPERS = ("info", "success", "warn", "error")


@pytest.mark.parametrize("script", sorted((REPO / "download").glob("*.sh")), ids=lambda p: p.name)
def test_download_scripts_define_the_log_helpers_they_call(script):
    """shellcheck does not flag a call to a function that was never defined;
    bash reports it only when that line runs — in kolibri_content.sh that was
    the error path, so the first failed import killed the script."""
    text = script.read_text()
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    for helper in _LOG_HELPERS:
        called = re.search(rf'(?:^|\|\||&&|;|then|else|do|\{{)\s*{helper}\s+["$\']', code, re.M)
        defined = re.search(rf"^\s*{helper}\s*\(\)", code, re.M)
        assert not called or defined, f"{script.name} calls {helper} but never defines it"


def test_app_depot_fails_when_an_app_is_missing_and_ignores_old_failures(tmp_path):
    """The failed-downloads log is shared and only grows, so 'log is not
    empty' reported 'Some apps failed' forever — and a run that really lost an
    app still exited 0, which marks the category COMPLETE."""
    text = (REPO / "download" / "app_depot.sh").read_text()
    assert '[[ -s "$FAILED_LOG" ]]' not in text
    assert re.search(r"if \(\( FAILED > 0 \)\); then.*?exit 1", text, re.S)
    # get.videolan.org answers a browser User-Agent with an HTML page.
    assert "get.videolan.org" not in "\n".join(
        ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
