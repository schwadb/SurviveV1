#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — Offline drug reference (openFDA drug labels)
#
# Downloads the openFDA drug-label dataset (~1.8 GB across ~14 zip partitions,
# US-government public domain) into $STORAGE/drugs/raw/, then builds a
# searchable SQLite index so the dashboard answers "what is this pill", "what
# treats this symptom", and "do these interact" with no internet.
#
#   bash download/drug_reference.sh --storage /mnt/survive
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_CONF="$REPO_DIR/config/survive.conf"
[[ -f "$_CONF" ]] || _CONF="${_CONF}.example"
if [[ ! -f "$_CONF" ]]; then echo "[WARN] Config not found at $_CONF -- using defaults" >&2; else source "$_CONF"; fi

STORAGE_PATH="${SURVIVE_STORAGE_PATH:-/mnt/survive}"
while [[ $# -gt 0 ]]; do
    case $1 in
        --storage) STORAGE_PATH="$2"; shift 2 ;;
        *) shift ;;
    esac
done

RAW_DIR="$STORAGE_PATH/drugs/raw"
LOG_DIR="$STORAGE_PATH/.logs"
mkdir -p "$RAW_DIR" "$LOG_DIR"

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()    { echo -e "${BLUE}[DRUGS]${NC} $*"; }
success() { echo -e "${GREEN}[DRUGS]${NC} $*"; }
warn()    { echo -e "${YELLOW}[DRUGS]${NC} $*"; }

FAILED_LOG="$LOG_DIR/failed_downloads.log"
SPACE_MARGIN_MB="${SURVIVE_SPACE_MARGIN_MB:-10240}"

_space_ok() {  # _space_ok <need-bytes>
    local need="$1" avail_kb
    avail_kb=$(df --output=avail -k "$STORAGE_PATH" 2>/dev/null | tail -1 | tr -dc '0-9')
    [[ -z "$avail_kb" ]] && return 0
    (( avail_kb * 1024 - need > SPACE_MARGIN_MB * 1024 * 1024 ))
}

_is_zip() { [[ "$(head -c 2 "$1" 2>/dev/null)" == "PK" ]]; }

# Overridable so the tests can serve a manifest and partitions from disk.
MANIFEST_URL="${SURVIVE_OPENFDA_MANIFEST_URL:-https://api.fda.gov/download.json}"
PARTITION_PREFIX="${SURVIVE_OPENFDA_PARTITION_PREFIX:-https://download.open.fda.gov/}"

info "Fetching the openFDA drug-label file list..."
MANIFEST_FILE=$(mktemp)
trap 'rm -f "$MANIFEST_FILE"' EXIT
curl -fsSL --retry 3 --max-time 60 "$MANIFEST_URL" -o "$MANIFEST_FILE" \
    || { warn "Could not reach $MANIFEST_URL (is this Pi online?)"; exit 1; }

# Extract the partition URLs (drug/label section).
#
# The manifest goes to python on STDIN, never as a command-line argument: it
# lists every openFDA dataset and is ~600 KB, and Linux refuses any single
# argument over 128 KB ("Argument list too long"). Passed as an argument, with
# stderr hidden, that looked like "No partitions found" on every run.
# Only https zips from openFDA's own download host are accepted, since each
# URL is handed straight to curl.
PARSE_ERR=$(mktemp)
mapfile -t URLS < <(python3 -c '
import json, sys
prefix = sys.argv[1]
data = json.load(sys.stdin)
for part in data["results"]["drug"]["label"]["partitions"]:
    url = str(part.get("file", ""))
    if url.startswith(prefix) and url.endswith(".zip") and not any(c.isspace() for c in url):
        print(url)
' "$PARTITION_PREFIX" < "$MANIFEST_FILE" 2>"$PARSE_ERR")

if [[ ${#URLS[@]} -eq 0 ]]; then
    warn "No drug-label partitions found in the openFDA file list — aborting"
    if [[ -s "$PARSE_ERR" ]]; then
        warn "The list could not be read: $(tail -1 "$PARSE_ERR")"
    else
        warn "openFDA may have changed its format ($(wc -c < "$MANIFEST_FILE") bytes received from $MANIFEST_URL)."
    fi
    rm -f "$PARSE_ERR"
    exit 1
fi
rm -f "$PARSE_ERR"
info "openFDA lists ${#URLS[@]} partitions (~1.8 GB total)."

# Any partition that could not be fetched makes this run a failure (exit 1),
# so download_all.sh does not record the category as complete on a partial set.
MISSING=0
for url in "${URLS[@]}"; do
    fname=$(basename "$url")
    dest="$RAW_DIR/$fname"
    if [[ -f "$dest" ]] && _is_zip "$dest"; then
        info "[$fname] already downloaded"
        continue
    fi
    # Each partition is ~130 MB; require headroom before fetching.
    if ! _space_ok $((200 * 1024 * 1024)); then
        warn "[$fname] low disk space — skipping remaining partitions"
        echo "$(date '+%Y-%m-%d %H:%M:%S') FAILED [drug $fname] insufficient space" >> "$FAILED_LOG"
        MISSING=$((MISSING + 1))
        break
    fi
    info "Downloading $fname ..."
    if curl -fsSL --retry 3 --max-time 600 "$url" -o "$dest" && _is_zip "$dest"; then
        success "$fname"
    else
        rm -f "$dest"
        warn "[$fname] download failed"
        echo "$(date '+%Y-%m-%d %H:%M:%S') FAILED [drug $fname] $url" >> "$FAILED_LOG"
        MISSING=$((MISSING + 1))
    fi
done

info "Building the searchable drug index (this takes a while on a Pi)..."
BUILD_OK=true
if command -v python3 &>/dev/null; then
    nice -n 19 python3 "$REPO_DIR/scripts/build_drug_index.py" --storage "$STORAGE_PATH" \
        || { warn "Drug index build failed"; BUILD_OK=false; }
else
    warn "python3 not found — cannot build the index"
    BUILD_OK=false
fi

if (( MISSING > 0 )) || [[ "$BUILD_OK" != "true" ]]; then
    (( MISSING > 0 )) && warn "$MISSING partition(s) could not be downloaded — run this again to fetch the rest."
    warn "Drug reference is INCOMPLETE."
    exit 1
fi
success "Drug reference ready. Browse it at the dashboard's /drugs page."
