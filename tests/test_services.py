"""scripts/generate_services.sh — what it installs, against a fake systemd tree."""
import os
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent

# The replacement unit an earlier SurviveV1 installed (abridged). It started
# Jellyfin with no options, so the package's /etc/default/jellyfin was ignored.
OLD_OVERRIDE = """[Unit]
Description=Jellyfin Media Server (SurviveV1 override)
[Service]
ExecStart=/usr/bin/jellyfin
"""

PACKAGE_UNIT = """[Service]
EnvironmentFile = /etc/default/jellyfin
ExecStart = /usr/bin/jellyfin $JELLYFIN_WEB_OPT $JELLYFIN_FFMPEG_OPT
"""


@pytest.fixture
def gen(tmp_path):
    """Run generate_services.sh into tmp_path; returns (run, etc_dir, pkg_dir, calls)."""
    etc, pkg, bindir = tmp_path / "etc", tmp_path / "pkg", tmp_path / "bin"
    for d in (etc, pkg, bindir):
        d.mkdir()
    calls = tmp_path / "systemctl.log"
    stub = bindir / "systemctl"
    stub.write_text(
        "#!/usr/bin/env bash\n"
        f'echo "$*" >> "{calls}"\n'
        '[[ "$1" == is-enabled ]] && [[ -f "$STUB_ENABLED" ]] && exit 0\n'
        '[[ "$1" == is-enabled ]] && exit 1\n'
        "exit 0\n")
    stub.chmod(0o755)

    def run(storage="/mnt/survive", enabled=True):
        marker = tmp_path / "enabled"
        if enabled:
            marker.touch()
        conf = tmp_path / "survive.conf"
        conf.write_text(f'SURVIVE_STORAGE_PATH="{storage}"\n')
        env = dict(os.environ,
                   SURVIVE_CONF=str(conf),
                   PATH=f"{bindir}:{os.environ['PATH']}",
                   SURVIVE_SYSTEMD_DIR=str(etc),
                   SURVIVE_PACKAGE_UNIT_DIRS=str(pkg),
                   SURVIVE_ENV_FILE=str(tmp_path / "survive.env"),
                   SURVIVE_SERVICE_USER="root",
                   STUB_ENABLED=str(marker))
        proc = subprocess.run(["bash", str(REPO / "scripts" / "generate_services.sh")],
                              env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, proc.stdout + proc.stderr
        return proc.stdout

    return run, etc, pkg, calls


def test_repo_ships_no_replacement_unit_for_jellyfin():
    """Jellyfin's package owns its unit; this repo only adds a drop-in."""
    assert not (REPO / "systemd" / "jellyfin.service").exists()
    dropin = (REPO / "systemd" / "jellyfin.service.d" / "survive.conf").read_text()
    assert "RequiresMountsFor=/mnt/survive" in dropin
    settings = [ln for ln in dropin.splitlines() if ln and not ln.startswith("#")]
    assert not any(ln.startswith(("ExecStart", "User", "EnvironmentFile")) for ln in settings)


def test_outdated_jellyfin_override_is_replaced_by_a_dropin(gen):
    """Seen on a real Pi: Jellyfin exited at once with 'the provided content
    directory is either invalid or empty' because our replacement unit ran a
    bare /usr/bin/jellyfin and dropped the package's --webdir."""
    run, etc, pkg, calls = gen
    (pkg / "jellyfin.service").write_text(PACKAGE_UNIT)
    (etc / "jellyfin.service").write_text(OLD_OVERRIDE)
    out = run(storage="/media/bigdisk")
    assert not (etc / "jellyfin.service").exists()
    assert "Removed outdated replacement unit" in out
    dropin = (etc / "jellyfin.service.d" / "survive.conf").read_text()
    assert "RequiresMountsFor=/media/bigdisk" in dropin
    assert "/mnt/survive" not in dropin
    log = calls.read_text()
    assert "reenable jellyfin.service" in log
    assert log.index("daemon-reload") < log.index("reenable jellyfin.service")


def test_a_disabled_jellyfin_is_not_enabled_by_the_cleanup(gen):
    run, etc, pkg, calls = gen
    (pkg / "jellyfin.service").write_text(PACKAGE_UNIT)
    (etc / "jellyfin.service").write_text(OLD_OVERRIDE)
    run(enabled=False)
    assert not (etc / "jellyfin.service").exists()
    assert "reenable" not in calls.read_text()


def test_a_unit_someone_else_wrote_is_left_alone(gen):
    run, etc, pkg, _ = gen
    (pkg / "jellyfin.service").write_text(PACKAGE_UNIT)
    (etc / "jellyfin.service").write_text("[Service]\nExecStart=/opt/custom/jellyfin\n")
    run()
    assert (etc / "jellyfin.service").read_text() == "[Service]\nExecStart=/opt/custom/jellyfin\n"
    assert (etc / "jellyfin.service.d" / "survive.conf").exists()


def test_no_dropin_when_jellyfin_is_not_installed(gen):
    run, etc, _, _ = gen
    (etc / "jellyfin.service").write_text(OLD_OVERRIDE)
    out = run()
    assert not (etc / "jellyfin.service").exists()
    assert not (etc / "jellyfin.service.d").exists()
    assert "jellyfin -> not installed" in out


def test_the_other_units_are_still_generated(gen):
    run, etc, _, _ = gen
    run(storage="/srv/x")
    for name in ("survive-dashboard.service", "kiwix.service", "ollama.service"):
        assert (etc / name).exists(), name
    assert "/mnt/survive" not in (etc / "kiwix.service").read_text()
