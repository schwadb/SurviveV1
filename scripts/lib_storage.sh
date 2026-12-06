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

# True when a mount-options string ("rw,noatime", "ro,relatime", ...) contains
# the read-only flag as a whole option (not as part of "errors=remount-ro").
mount_opts_readonly() {
    [[ ",$1," == *",ro,"* ]]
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
    echo "The storage drive at $path ($(storage_mount_source "$path")) is mounted READ-ONLY."
    echo "Linux does that by itself after a disk error, to protect the data."
    echo "Nothing can be saved until it is repaired. Find out why first:"
    echo "    sudo dmesg | grep -iE 'ext4|i/o error|remount|usb.*(reset|disconnect)|voltage' | tail -30"
    echo "then follow \"Storage drive is read-only\" in docs/TROUBLESHOOTING.md."
}
