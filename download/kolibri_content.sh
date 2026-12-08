#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — Kolibri course downloader
#
# Imports interactive courses into Kolibri (the dashboard's Education tab):
#   - CK-12                          textbooks + exercises          (~7 GB)
#   - PhET Interactive Simulations   science/maths simulations      (~1 GB)
#   - Khan Academy (US curriculum)   videos + exercises             (~64 GB)
#
# Khan Academy also exists as a ~170 GB ZIM. It is stored ONCE: this script
# imports it unless that ZIM is already on the drive, and kiwix_content.sh
# fetches the ZIM only when Kolibri is not going to carry it (not installed,
# CONTENT_KOLIBRI=N, or KOLIBRI_KHAN=N). Override in survive.conf:
#   KOLIBRI_KHAN="Y"   import it even if the ZIM is here      "N"   never
#
# The channel ids below are real ids from Kolibri Studio — check one with:
#   curl https://studio.learningequality.org/api/public/v1/channels/lookup/<id>
# (This script used to carry eleven ids, ten of which did not exist, and it
# called an undefined function on the first failure, so it never imported
# anything and never reported why.)
#
# Imports run fine while the Kolibri service is up, and the service shows a
# new channel without a restart, so nothing is started or stopped here.
# Exit status: 0 only when every selected channel imported.
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_CONF="${SURVIVE_CONF:-$REPO_DIR/config/survive.conf}"
[[ -f "$_CONF" ]] || _CONF="${_CONF}.example"   # fall back to shipped defaults
if [[ ! -f "$_CONF" ]]; then echo "[WARN] Config not found at $_CONF -- using defaults" >&2; else source "$_CONF"; fi

STORAGE_PATH="${SURVIVE_STORAGE_PATH:-/mnt/survive}"

while [[ $# -gt 0 ]]; do
    case $1 in
        --storage) STORAGE_PATH="$2"; shift 2 ;;
        *) shift ;;
    esac
done

KOLIBRI_HOME="$STORAGE_PATH/kolibri"
LOG_DIR="$STORAGE_PATH/.logs"
RUN_LOG="$LOG_DIR/kolibri_content.log"
FAILED_LOG="$LOG_DIR/failed_downloads.log"
STUDIO="${SURVIVE_KOLIBRI_STUDIO_URL:-https://studio.learningequality.org}"
SPACE_MARGIN_MB="${SURVIVE_SPACE_MARGIN_MB:-10240}"
export KOLIBRI_HOME

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()    { echo -e "${BLUE}[KOLIBRI]${NC} $*"; }
success() { echo -e "${GREEN}[KOLIBRI]${NC} $*"; }
warn()    { echo -e "${YELLOW}[KOLIBRI]${NC} $*"; }
error()   { echo -e "${RED}[KOLIBRI]${NC} $*" >&2; }

# id | name | size in GB used when Studio cannot be asked
CHANNELS=(
    "1d8f6d84618153c18c695d85074952a7|CK-12|7"
    "197934f144305350b5820c7c4dd8e194|PhET Interactive Simulations|2"
    "c9d7f950ab6b5a1199e3d6c10d7f0103|Khan Academy (English - US curriculum)|68"
)
KHAN_ID="c9d7f950ab6b5a1199e3d6c10d7f0103"

# ── Find Kolibri ─────────────────────────────────────────────────────────────
KOLIBRI_BIN="${SURVIVE_KOLIBRI_BIN:-}"
if [[ -z "$KOLIBRI_BIN" ]]; then
    for _cand in "$(command -v kolibri 2>/dev/null || true)" \
                 "${SURVIVE_OPT_DIR:-/opt/survive}/venv/bin/kolibri"; do
        if [[ -n "$_cand" && -x "$_cand" ]]; then KOLIBRI_BIN="$_cand"; break; fi
    done
fi
if [[ -z "$KOLIBRI_BIN" || ! -x "$KOLIBRI_BIN" ]]; then
    error "Kolibri is not installed on this machine, so there is nothing to import into."
    error "Install it:  ${SURVIVE_OPT_DIR:-/opt/survive}/venv/bin/pip install kolibri && bash scripts/update.sh"
    error "Or skip this category: set CONTENT_KOLIBRI=\"N\" in config/survive.conf"
    exit 1
fi

mkdir -p "$KOLIBRI_HOME" "$LOG_DIR"

# Kolibri's files must stay owned by the user the service runs as. Run with
# sudo, this script would leave root-owned databases the service cannot open.
_OWNER="$(stat -c %U "$KOLIBRI_HOME" 2>/dev/null || echo root)"
run_kolibri() {
    if [[ $EUID -eq 0 && "$_OWNER" != "root" && "$_OWNER" != "UNKNOWN" ]]; then
        runuser -u "$_OWNER" -- env KOLIBRI_HOME="$KOLIBRI_HOME" "$KOLIBRI_BIN" "$@"
    else
        "$KOLIBRI_BIN" "$@"
    fi
}

# ── Helpers ──────────────────────────────────────────────────────────────────
# Published size of a channel in bytes, from Studio; empty when unreachable.
channel_size_bytes() {
    curl -sL --max-time 30 "$STUDIO/api/public/v1/channels/lookup/$1" 2>/dev/null \
        | python3 -c '
import json, sys
try:
    print(int(json.load(sys.stdin)[0]["published_size"]))
except Exception:
    pass' 2>/dev/null || true
}

space_ok() {  # space_ok <bytes needed>
    local avail_kb
    avail_kb=$(df --output=avail -k "$KOLIBRI_HOME" 2>/dev/null | tail -1 | tr -dc '0-9')
    [[ -z "$avail_kb" ]] && return 0          # cannot measure: do not block
    (( avail_kb * 1024 - $1 > SPACE_MARGIN_MB * 1024 * 1024 ))
}

khan_zim_present() {
    [[ -n "$(find "$STORAGE_PATH/zim" -type f -name 'khanacademy_en_*.zim' \
             -size +1G -print -quit 2>/dev/null)" ]]
}

FAILED=0
mark_failed() {  # mark_failed <name> <reason>
    FAILED=$(( FAILED + 1 ))
    echo "$(date '+%Y-%m-%d %H:%M:%S') FAILED [Kolibri: $1] $2" >> "$FAILED_LOG"
}

# Run one kolibri management command, keeping its output in the run log (and
# on screen) instead of throwing it away.
kolibri_step() {  # kolibri_step <what> <args...>
    local what="$1"; shift
    if run_kolibri "$@" 2>&1 | tee -a "$RUN_LOG"; then
        return 0
    fi
    warn "$what failed — the reason is in the lines above and in $RUN_LOG"
    return 1
}

import_channel() {  # import_channel <id> <name> <fallback GB>
    local id="$1" name="$2" fallback_gb="$3" size

    if grep -q "$id" <<< "$INSTALLED"; then
        info "$name: already in Kolibri — fetching anything still missing"
    else
        size=$(channel_size_bytes "$id")
        [[ -n "$size" ]] || size=$(( fallback_gb * 1024 * 1024 * 1024 ))
        if ! space_ok "$size"; then
            warn "$name: needs about $(( size / 1024 / 1024 / 1024 + 1 )) GB and the drive does not have that much free (keeping $(( SPACE_MARGIN_MB / 1024 )) GB spare) — skipped"
            mark_failed "$name" "insufficient disk space"
            return 1
        fi
        info "$name: about $(( size / 1024 / 1024 / 1024 + 1 )) GB to download"
    fi

    info "$name: reading the course list..."
    if ! kolibri_step "$name (course list)" manage importchannel network "$id"; then
        mark_failed "$name" "importchannel $id"
        return 1
    fi
    info "$name: downloading the lessons (this is the long part; safe to re-run if interrupted)..."
    if ! kolibri_step "$name (lessons)" manage importcontent network "$id"; then
        mark_failed "$name" "importcontent $id"
        return 1
    fi
    success "$name: imported"
}

# ── Main ─────────────────────────────────────────────────────────────────────
info "Kolibri: $KOLIBRI_BIN"
info "Course storage: $KOLIBRI_HOME"
echo "=== $(date '+%Y-%m-%d %H:%M:%S') kolibri_content.sh ===" >> "$RUN_LOG"

INSTALLED="$(run_kolibri manage listchannels 2>/dev/null || true)"

for entry in "${CHANNELS[@]}"; do
    IFS='|' read -r ch_id ch_name ch_gb <<< "$entry"
    if [[ "$ch_id" == "$KHAN_ID" ]]; then
        case "${KOLIBRI_KHAN:-auto}" in
            [Nn]*) info "$ch_name: skipped (KOLIBRI_KHAN=N)"; continue ;;
            [Yy]*) ;;
            *)  if khan_zim_present; then
                    info "$ch_name: skipped — Khan Academy is already on this drive as a ZIM"
                    info "  (open it from the Wikipedia tab). To also have it inside Kolibri,"
                    info "  set KOLIBRI_KHAN=\"Y\" in config/survive.conf and run this again (~64 GB)."
                    continue
                fi ;;
        esac
    fi
    import_channel "$ch_id" "$ch_name" "$ch_gb" || true
done

du -sh "$KOLIBRI_HOME" 2>/dev/null || true
if (( FAILED > 0 )); then
    error "Kolibri courses are INCOMPLETE: $FAILED channel(s) could not be imported."
    error "Run this again to retry. Details: $RUN_LOG"
    exit 1
fi
success "Kolibri courses are ready — open the Education tab (port 8082)."
