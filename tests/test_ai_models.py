"""Model-tier selection in ai/setup_ollama.sh.

Runs the real script's read-only `tier` subcommand, which prints
"<base> <alternate>" for a RAM size. No Ollama needed; nothing is written.
"""

import os
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "ai" / "setup_ollama.sh"

# A developer's own config/survive.conf may pin SURVIVE_AI_BASE_MODEL, which
# would (correctly) change every answer below. CI has only the .example file.
pytestmark = pytest.mark.skipif(
    (REPO / "config" / "survive.conf").exists(),
    reason="local config/survive.conf may pin a base model",
)


def _run(*args, **env):
    clean = {k: v for k, v in os.environ.items()
             if k not in ("SURVIVE_AI_BASE_MODEL", "SURVIVE_RAM_MB")}
    result = subprocess.run(
        ["bash", str(SCRIPT), *[str(a) for a in args]],
        capture_output=True, text=True, check=True, timeout=30,
        env={**clean, **env},
    )
    return result.stdout.split(), result.stderr


def _tier(ram_mb, **env):
    return _run("tier", ram_mb, **env)


# Real resident memory of each tier model (MB, Ollama 0.40, num_ctx 4096).
# Duplicated from model_need_mb() on purpose: the point of the tests below is
# that the tier table can never again hand a Pi a model it cannot hold.
NEEDS = {"gemma3:1b": 1222, "llama3.2:1b": 1908, "qwen3.5:2b-q4_K_M": 2472,
         "qwen3.5:4b": 4081, "gemma4:e2b": 5100, "qwen3.5:9b": 6697, "gemma4:12b": 9826}


@pytest.mark.parametrize("ram_mb,base,alternate", [
    (3792, "qwen3.5:2b-q4_K_M", "gemma3:1b"),   # 4 GB Pi 4/5 (smallest MemTotal seen)
    (4045, "qwen3.5:2b-q4_K_M", "gemma3:1b"),
    (6143, "qwen3.5:2b-q4_K_M", "gemma3:1b"),   # just under the 8 GB tier
    (6144, "qwen3.5:4b", "gemma4:e2b"),
    (7900, "qwen3.5:4b", "gemma4:e2b"),         # 8 GB Pi 5 reports ~7.9 GB
    (14335, "qwen3.5:4b", "gemma4:e2b"),
    (14336, "qwen3.5:9b", "gemma4:12b"),
    (15900, "qwen3.5:9b", "gemma4:12b"),        # 16 GB Pi 5
])
def test_ram_tiers(ram_mb, base, alternate):
    models, _ = _tier(ram_mb)
    assert models == [base, alternate]


@pytest.mark.parametrize("ram_mb", [3792, 4045, 7900, 8053, 15900, 16218])
def test_tier_models_fit_the_memory_ceiling(ram_mb):
    """The regression that broke real Pis: every tier's base, alternate and
    the fallback must fit under the ceiling ollama.service is given, with room
    to spare — otherwise the model is killed while loading."""
    budget = int(_run("budget", ram_mb)[0][0])
    base, alternate = _tier(ram_mb)[0]
    for model in (base, alternate, "llama3.2:1b"):
        assert NEEDS[model] + 256 <= budget, f"{model} does not fit a {ram_mb} MB machine"


@pytest.mark.parametrize("ram_mb,old_default", [(3792, "gemma4:e2b"), (7900, "gemma4:e4b")])
def test_old_defaults_are_recognised_as_too_big(ram_mb, old_default):
    need = {"gemma4:e2b": 5100, "gemma4:e4b": 7310}[old_default]
    assert need > int(_run("budget", ram_mb)[0][0])


def test_ram_override_env():
    assert _run("tier", SURVIVE_RAM_MB="7900")[0] == ["qwen3.5:4b", "gemma4:e2b"]
    assert _run("budget", SURVIVE_RAM_MB="7900")[0] == ["5852"]


@pytest.mark.parametrize("ram_mb", [512, 1900, 3071, 3072, 3792, 6143, 6144, 8053, 14335, 14336, 16218, 64000])
def test_budget_matches_the_dashboard(ram_mb, common):
    """ai/setup_ollama.sh (which sets ollama.service's MemoryMax) and
    web/common.py (which warns in the model dropdown) must agree."""
    assert int(_run("budget", ram_mb)[0][0]) == common.ollama_memory_budget_mb(ram_mb)


def test_pinned_base_model_wins_and_alternate_swaps():
    models, _ = _tier(7900, SURVIVE_AI_BASE_MODEL="gemma4:e2b")
    assert models == ["gemma4:e2b", "qwen3.5:4b"]


def test_pinned_unrelated_model_keeps_tier_alternate():
    models, _ = _tier(7900, SURVIVE_AI_BASE_MODEL="phi4-mini:latest")
    assert models == ["phi4-mini:latest", "gemma4:e2b"]


@pytest.mark.parametrize("bad", ["x|y", "a b", "$(reboot)", "name;rm"])
def test_invalid_pin_is_ignored(bad):
    models, stderr = _tier(7900, SURVIVE_AI_BASE_MODEL=bad)
    assert models == ["qwen3.5:4b", "gemma4:e2b"]
    assert "Ignoring SURVIVE_AI_BASE_MODEL" in stderr


def test_ollama_unit_has_no_fixed_cap():
    """The template must not carry a fixed ceiling: a 3.5 GB one sized for the
    4 GB Pi killed every model on 8 and 16 GB boards. generate_services.sh
    fills in the real figure."""
    unit = (REPO / "systemd" / "ollama.service").read_text()
    assert "MemoryMax=infinity" in unit
    assert "MemoryHigh" not in "".join(
        ln for ln in unit.splitlines(keepends=True) if not ln.lstrip().startswith("#"))
    gen = (REPO / "scripts" / "generate_services.sh").read_text()
    assert "MemoryMax=infinity$|MemoryMax=$OLLAMA_MEMORY_MAX" in gen


def test_tier_does_not_create_the_models_dir():
    # `tier` is read-only: asking which model a machine would get must not
    # create ai_models/ under a storage mount that may not be attached yet
    # (the shipped config points at /mnt/survive).
    models_dir = Path("/mnt/survive/ai_models/ollama")
    existed = models_dir.exists()
    _tier(7900)
    assert models_dir.exists() == existed


# ── Read-only storage detection (scripts/lib_storage.sh) ──────────────────────

def _lib(snippet):
    return subprocess.run(
        ["bash", "-c", f'source "{REPO}/scripts/lib_storage.sh"; {snippet}'],
        capture_output=True, text=True, timeout=30)


@pytest.mark.parametrize("opts,readonly", [
    ("ro,relatime", True),
    ("rw,noatime,ro", True),
    ("ro", True),
    ("rw,relatime", False),
    # ext4's "remount read-only on error" POLICY is not the read-only STATE:
    ("rw,noatime,errors=remount-ro", False),
    ("ro,noatime,errors=remount-ro", True),
    # Seen on a real Pi after disk read errors — begins with rw:
    ("rw,noatime,emergency_ro", True),
    ("", False),
])
def test_mount_options_read_only_flag(opts, readonly):
    result = _lib(f'mount_opts_readonly "{opts}" && echo yes || echo no')
    assert result.stdout.strip() == ("yes" if readonly else "no")


def test_storage_helpers_cope_with_a_path_that_is_not_mounted():
    result = _lib('storage_is_readonly /definitely/not/a/path && echo yes || echo no')
    assert result.returncode == 0 and result.stdout.strip() == "no"


def test_setup_refuses_to_download_onto_an_unwritable_drive(tmp_path):
    """`ollama pull` downloads every layer before failing on the manifest, so
    an unwritable models dir must stop setup BEFORE any download."""
    blocked = tmp_path / "blocked"
    blocked.write_text("a file where the storage directory should be")
    conf = REPO / "config" / "survive.conf"
    assert not conf.exists()            # guarded by the module-level skipif
    conf.write_text(f'SURVIVE_STORAGE_PATH="{blocked}"\n')
    try:
        result = subprocess.run(["bash", str(SCRIPT), "pull"], capture_output=True,
                                text=True, timeout=30, stdin=subprocess.DEVNULL)
    finally:
        conf.unlink()
    assert result.returncode == 1
    assert "Cannot write to" in result.stdout + result.stderr
    assert "Pulling" not in result.stdout


def test_write_probe_is_a_real_write(tmp_path):
    ok = _lib(f'dir_accepts_writes "{tmp_path}" && echo yes || echo no')
    assert ok.stdout.strip() == "yes"
    assert list(tmp_path.iterdir()) == []            # the probe file is removed
    missing = _lib(f'dir_accepts_writes "{tmp_path}/nope" && echo yes || echo no')
    assert missing.stdout.strip() == "no"


@pytest.mark.parametrize("source,disk", [
    ("/dev/sda", "sda"), ("/dev/sda1", "sda"), ("/dev/sdb12", "sdb"),
    ("/dev/nvme0n1p2", "nvme0n1"), ("/dev/nvme0n1", "nvme0n1"), ("/dev/mmcblk0p2", "mmcblk0"),
])
def test_disk_name_from_partition(source, disk):
    # Stand in for findmnt so the name logic can be tested without that mount.
    result = _lib(f'findmnt() {{ echo "{source}"; }}; storage_disk_name /anything')
    assert result.stdout.strip() == disk


# ── A drive that goes silent vs. one with bad sectors ─────────────────────────

# Kernel lines from a real Pi: an NVMe SSD in a USB dock lost contact with the
# dock's bridge chip. The bridge kept answering; every read failed.
OFFLINE_LOG = """\
Dec 06 15:22:01 survive kernel: sd 0:0:0:0: [sda] tag#3 Sense Key : 0x4 [current]
Dec 06 15:22:01 survive kernel: I/O error, dev sda, sector 0 op 0x0:(READ) flags 0x80700 phys_seg 2 prio class 2
Dec 06 15:22:01 survive kernel: sd 0:0:0:0: [sda] Unit Not Ready
Dec 06 15:22:01 survive kernel: sd 0:0:0:0: [sda] Read Capacity(16) failed: Result: hostbyte=0x07 driverbyte=DRIVER_OK
Dec 06 15:22:02 survive kernel: sda: detected capacity change from 2000409264 to 0
"""

# A drive that answers but cannot return particular sectors.
BAD_SECTOR_LOG = """\
Dec 06 13:54:35 survive kernel: sd 0:0:0:0: [sda] tag#7 Sense Key : Medium Error [current]
Dec 06 13:54:35 survive kernel: I/O error, dev sda, sector 163856016 op 0x0:(READ) flags 0x0 phys_seg 1 prio class 2
Dec 06 13:54:36 survive kernel: I/O error, dev sda, sector 163856016 op 0x0:(READ) flags 0x0 phys_seg 1 prio class 2
Dec 06 13:55:00 survive kernel: sda: detected capacity change from 0 to 2000409264
"""


def _offline(log, disk="sda"):
    result = subprocess.run(
        ["bash", "-c", f'source "{REPO}/scripts/lib_storage.sh"; '
                       f'kernel_log_shows_disk_offline {disk} && echo offline || echo answering'],
        input=log, capture_output=True, text=True, check=False)
    return result.stdout.strip()


@pytest.mark.parametrize("line", [
    "kernel: sd 0:0:0:0: [sda] Unit Not Ready",
    "kernel: sd 0:0:0:0: [sda] tag#3 timing out command, waited 180s",
    "kernel: sd 0:0:0:0: [sda] Read Capacity(10) failed: Result: hostbyte=0x07",
    "kernel: sda: detected capacity change from 2000409264 to 0",
    "[ 1172.455595] sda: detected capacity change from 2000409264 to 0",
])
def test_a_silent_drive_is_recognised(line):
    assert _offline(line + "\n") == "offline"
    assert _offline(OFFLINE_LOG) == "offline"


def test_bad_sectors_are_not_mistaken_for_a_silent_drive():
    assert _offline(BAD_SECTOR_LOG) == "answering"
    # Another disk going silent says nothing about this one.
    assert _offline(OFFLINE_LOG, disk="sdb") == "answering"
    # A size change that is not "to 0" (the drive coming BACK) is not silence.
    assert _offline("kernel: sda: detected capacity change from 0 to 2000409264\n") == "answering"
    assert _offline("kernel: sda: detected capacity change from 5 to 0123\n") == "answering"


def test_usb_speed_of_the_storage_disk(tmp_path):
    """480 = USB 2. Found by walking up sysfs from the block device to the USB
    device that carries a `speed` file."""
    usb = tmp_path / "devices" / "platform" / "usb4" / "4-1"
    scsi = usb / "4-1:1.0" / "host0" / "target0:0:0" / "0:0:0:0"
    scsi.mkdir(parents=True)
    (usb / "speed").write_text("480\n")
    (tmp_path / "block" / "sda").mkdir(parents=True)
    (tmp_path / "block" / "sda" / "device").symlink_to(scsi)
    # An SD card: no `speed` anywhere above it.
    mmc = tmp_path / "devices" / "platform" / "mmc0" / "mmc0:0001"
    mmc.mkdir(parents=True)
    (tmp_path / "block" / "mmcblk0").mkdir()
    (tmp_path / "block" / "mmcblk0" / "device").symlink_to(mmc)

    def speed(disk):
        return subprocess.run(
            ["bash", "-c", f'source "{REPO}/scripts/lib_storage.sh"; disk_usb_speed {disk}'],
            env=dict(os.environ, SURVIVE_SYSFS=str(tmp_path)),
            capture_output=True, text=True, check=True).stdout.strip()

    assert speed("sda") == "480"
    assert speed("mmcblk0") == ""
    assert speed("nosuchdisk") == ""
