#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — storage-drive checks shared by update.sh, doctor.sh and
# ai/setup_ollama.sh. Source it; it defines functions and runs nothing.
#
# The case these exist for: Linux remounts a filesystem READ-ONLY by itself
# when it hits a disk error (ext4's errors=remount-ro), and some filesystems
# mount read-only when marked dirty. Everything still *reads* fine, so the
# dashboard looks alive while every write fails — AI model downloads, notes,
# map pins, index rebuilds — and Kolibri and Jellyfin, which must write to
# start, stay down.
# =============================================================================

# True when a mount-options string says the filesystem is read-only. Two
# spellings exist, both whole options (never the substring in ext4's
# "errors=remount-ro" POLICY):
#   ro            an ordinary read-only mount
#   emergency_ro  newer kernels (6.14+): ext4 hit an error and refuses writes,
#                 while the options STILL BEGIN WITH "rw" — as seen on a real
#                 Pi: "rw,noatime,emergency_ro". In this state access(2) and
#                 `test -w` also still answer "writable"; only the option, or
#                 an actual write, tells the truth.
mount_opts_readonly() {
    [[ ",$1," == *",ro,"* || ",$1," == *",emergency_ro,"* ]]
}

# True when a file can really be created in directory $1 (and removes it).
# The only test that cannot be fooled; use it where the caller is about to
# write anyway, not in read-only diagnostics.
dir_accepts_writes() {
    local probe="$1/.write_probe.$$"
    if ( : > "$probe" ) 2>/dev/null; then
        rm -f "$probe" 2>/dev/null
        return 0
    fi
    return 1
}

# Kernel name of the whole disk behind path $1: /dev/sda1 -> sda,
# /dev/nvme0n1p2 -> nvme0n1, /dev/sda -> sda ("" when unknown).
storage_disk_name() {
    local src
    src=$(findmnt -no SOURCE --target "$1" 2>/dev/null | head -1 || true)
    src="${src##*/}"
    case "$src" in
        nvme*n*p*|mmcblk*p*) echo "${src%p[0-9]*}" ;;
        sd*|vd*|hd*)         echo "${src%%[0-9]*}" ;;
        *)                   echo "$src" ;;
    esac
}

# Mount options of the filesystem holding path $1 ("" when unknown).
storage_mount_opts() {
    findmnt -no OPTIONS --target "$1" 2>/dev/null | head -1 || true
}

# "device fstype" of the filesystem holding path $1, e.g. "/dev/sda1 ext4".
storage_mount_source() {
    findmnt -no SOURCE,FSTYPE --target "$1" 2>/dev/null | head -1 | tr -s ' ' || true
}

# True when the filesystem holding path $1 is mounted read-only.
storage_is_readonly() {
    mount_opts_readonly "$(storage_mount_opts "$1")"
}

# What to tell a person, in one place so every script says the same thing.
storage_readonly_help() {
    local path="$1"
    echo "The storage drive at $path ($(storage_mount_source "$path")) is READ-ONLY."
    echo "Linux does that by itself after a disk error, to protect the data."
    echo "Nothing can be saved until it is dealt with. Find out why first:"
    echo "    sudo dmesg | grep -iE 'ext4|i/o error|medium|remount|usb.*(reset|disconnect)|voltage' | tail -30"
    echo "then follow \"Storage drive is read-only\" in docs/TROUBLESHOOTING.md."
    echo "If that shows 'I/O error' lines, back up notes/ and shared/ before anything else."
}
