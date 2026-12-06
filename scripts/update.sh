#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — Update an installed Pi to the code in this folder
#
#   bash scripts/update.sh              # everything, from any directory
#   bash scripts/update.sh --no-pull    # skip `git pull` (already pulled / offline)
#   bash scripts/update.sh --no-models  # leave AI models alone
#
# Run it as your normal user; it asks for sudo once for the system steps.
#
# What it does, in order, and why each step exists:
#   1. git pull                 get the new code
#   2. copy web/ to /opt/survive  the dashboard runs from that COPY, not from here
#   3. install Python packages  in case requirements changed
#   4. regenerate service files   picks up new settings, this Pi's memory ceiling
#                                 for Ollama, and each program's real location
#   5. restart services         the dashboard and Ollama always; others if down
#   6. rebuild the AI assistant on the model sized for this Pi
#   7. scripts/doctor.sh        prove it worked, list anything still wrong
#
# This is NOT the installer: it never upgrades system packages, reformats
# anything, or touches downloaded content.
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
OPT_DIR="${SURVIVE_OPT_DIR:-/opt/survive}"
_CONF="$REPO_DIR/config/survive.conf"
[[ -f "$_CONF" ]] || _CONF="${_CONF}.example"
# shellcheck disable=SC1090
[[ -f "$_CONF" ]] && source "$_CONF"
STORAGE_PATH="${SURVIVE_STORAGE_PATH:-/mnt/survive}"
# shellcheck source=scripts/lib_storage.sh
source "$REPO_DIR/scripts/lib_storage.sh"

PULL=true; MODELS=true
for arg in "$@"; do
    case "$arg" in
        --no-pull)   PULL=false ;;
        --no-models) MODELS=false ;;
        -h|--help)   sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg (try --help)"; exit 2 ;;
    esac
done

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
step() { echo ""; echo -e "${BLUE}[$1/7]${NC} $2"; }
ok()   { echo -e "  ${GREEN}done${NC} $*"; }
warn() { echo -e "  ${YELLOW}note${NC} $*"; }
die()  { echo -e "${RED}[update]${NC} $*" >&2; exit 1; }

# Privileged steps go through sudo; when already root (no sudo on the box, or
# the script was started with sudo) run them directly and do the git/user
# steps as the person who owns the checkout.
if [[ $EUID -eq 0 ]]; then
    SUDO=()
    OWNER="${SUDO_USER:-$(stat -c '%U' "$REPO_DIR")}"
    as_owner() { if [[ "$OWNER" != "root" ]] && id "$OWNER" &>/dev/null; then sudo -u "$OWNER" "$@"; else "$@"; fi; }
else
    command -v sudo >/dev/null || die "sudo is required (or run this as root)."
    SUDO=(sudo)
    OWNER="$(id -un)"
    as_owner() { "$@"; }
    sudo -v || die "This needs sudo for the system steps."
fi

# ── 1. Get the code ───────────────────────────────────────────────────────────
step 1 "Getting the latest code"
if [[ "$PULL" == "true" ]]; then
    before=$(git rev-parse HEAD)
    if as_owner git pull --ff-only; then
        after=$(git rev-parse HEAD)
        if [[ "$before" != "$after" ]]; then
            ok "updated $(git rev-parse --short "$before") -> $(git rev-parse --short "$after")"
            # This script may itself have changed: continue with the new copy.
            again=(--no-pull)
            [[ "$MODELS" == "true" ]] || again+=(--no-models)
            exec bash "$REPO_DIR/scripts/update.sh" "${again[@]}"
        fi
        ok "already up to date ($(git rev-parse --short HEAD))"
    else
        warn "git pull failed (offline, or local edits). Continuing with the code already here."
    fi
else
    ok "skipped (--no-pull); using $(git rev-parse --short HEAD 2>/dev/null || echo 'this folder')"
fi
BUILD="$(git rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)"

# A read-only storage drive does not stop the dashboard being updated (that
# lives on the system disk), but nothing can be downloaded or built onto it.
# Say so now, before a multi-gigabyte model download that can only fail.
STORAGE_RO=false
if storage_is_readonly "$STORAGE_PATH"; then
    STORAGE_RO=true
    echo ""
    echo -e "${RED}!! $(storage_readonly_help "$STORAGE_PATH" | sed '2,$s/^/   /')${NC}"
    echo "   Continuing with the steps that do not need the drive; the AI step will be skipped."
fi

# ── 2. Deploy the dashboard ───────────────────────────────────────────────────
step 2 "Copying the dashboard to $OPT_DIR/web"
"${SUDO[@]}" mkdir -p "$OPT_DIR/web" "$OPT_DIR/config"
if command -v rsync >/dev/null; then
    # --delete removes files that no longer exist in the repo, so a renamed or
    # removed module can never linger and shadow the new one.
    "${SUDO[@]}" rsync -a --delete --exclude '__pycache__' --exclude '.build' "$REPO_DIR/web/" "$OPT_DIR/web/"
else
    "${SUDO[@]}" cp -r "$REPO_DIR/web/." "$OPT_DIR/web/"
fi
# $OPT_DIR/config holds the session secret key; it is deliberately left alone.
# The admin password now lives in the clone (where set_admin_password.py
# writes it); carry over one that was placed beside the deployed copy.
if "${SUDO[@]}" test -f "$OPT_DIR/config/.admin_password" && [[ ! -f "$REPO_DIR/config/.admin_password" ]]; then
    "${SUDO[@]}" cp "$OPT_DIR/config/.admin_password" "$REPO_DIR/config/.admin_password"
    "${SUDO[@]}" chown "$OWNER" "$REPO_DIR/config/.admin_password"
    "${SUDO[@]}" chmod 600 "$REPO_DIR/config/.admin_password"
fi
echo "$BUILD" | "${SUDO[@]}" tee "$OPT_DIR/web/.build" >/dev/null
SVC_USER="$OWNER"
"${SUDO[@]}" chown -R "$SVC_USER":"$(id -gn "$SVC_USER")" "$OPT_DIR/web" "$OPT_DIR/config"
ok "build $BUILD deployed, owned by $SVC_USER"

# ── 3. Python packages ────────────────────────────────────────────────────────
step 3 "Checking Python packages"
if [[ -x "$OPT_DIR/venv/bin/pip" ]]; then
    if "${SUDO[@]}" "$OPT_DIR/venv/bin/pip" install -q --disable-pip-version-check -r "$REPO_DIR/requirements.txt" 2>/dev/null; then
        ok "requirements satisfied"
    else
        warn "pip could not reach the internet; keeping the packages already installed."
    fi
else
    warn "no virtualenv at $OPT_DIR/venv — this Pi was not set up by setup/install.sh; skipping."
fi

# ── 4. Service files ──────────────────────────────────────────────────────────
step 4 "Regenerating service files"
if command -v systemctl >/dev/null && [[ -d /etc/systemd/system ]]; then
    "${SUDO[@]}" bash "$REPO_DIR/scripts/generate_services.sh" | sed 's/^/  /'
    HAVE_SYSTEMD=true
else
    warn "systemd not found; skipping (services must be started by hand)."
    HAVE_SYSTEMD=false
fi

# ── 5. Restart ────────────────────────────────────────────────────────────────
step 5 "Restarting services"
dashboard_build() { curl -s --max-time 5 http://127.0.0.1:8080/health 2>/dev/null | sed -n 's/.*"build" *: *"\([^"]*\)".*/\1/p'; }
if [[ "$HAVE_SYSTEMD" == "true" ]]; then
    # A dashboard started by hand (scripts/start_services.sh without systemd)
    # holds port 8080, so the service could never start and the OLD code kept
    # answering. Stop any such process first.
    if [[ -f /tmp/survive_dashboard.pid ]]; then
        "${SUDO[@]}" kill "$(cat /tmp/survive_dashboard.pid)" 2>/dev/null || true
        "${SUDO[@]}" rm -f /tmp/survive_dashboard.pid
    fi
    "${SUDO[@]}" pkill -f "python3 server.py" 2>/dev/null || true
    "${SUDO[@]}" systemctl enable survive-dashboard >/dev/null 2>&1 || true
    "${SUDO[@]}" systemctl reset-failed survive-dashboard ollama 2>/dev/null || true
    "${SUDO[@]}" systemctl restart survive-dashboard || warn "survive-dashboard failed to restart (see the doctor report below)"
    for _ in $(seq 1 20); do [[ "$(dashboard_build)" == "$BUILD" ]] && break; sleep 1; done
    if [[ "$(dashboard_build)" == "$BUILD" ]]; then
        ok "dashboard is running build $BUILD"
    else
        warn "dashboard is answering as '$(dashboard_build)' instead of '$BUILD' (see the doctor report below)"
    fi
    # Ollama: restart so the new memory ceiling applies.
    if [[ "$(systemctl list-unit-files ollama.service 2>/dev/null || true)" == *ollama* ]]; then
        "${SUDO[@]}" systemctl enable ollama >/dev/null 2>&1 || true
        "${SUDO[@]}" systemctl restart ollama && ok "ollama restarted (memory ceiling: $(systemctl show -p MemoryMax --value ollama | awk '{ if ($1 ~ /^[0-9]+$/) printf "%d MB", $1/1048576; else print $1 }'))"
    fi
    # Everything else: start it if it is enabled but not running.
    for unit in kiwix kolibri calibre-web jellyfin martin-tiles survive-meshtastic survive-meshcore; do
        if systemctl is-enabled --quiet "$unit" 2>/dev/null && ! systemctl is-active --quiet "$unit" 2>/dev/null; then
            "${SUDO[@]}" systemctl reset-failed "$unit" 2>/dev/null || true
            if "${SUDO[@]}" systemctl start "$unit" 2>/dev/null; then ok "$unit was down — started"; else warn "$unit would not start (see the doctor report below)"; fi
        fi
    done
else
    warn "no systemd: restart the dashboard yourself (bash scripts/stop_services.sh && bash scripts/start_services.sh)."
fi

# ── 6. AI assistant ───────────────────────────────────────────────────────────
step 6 "AI assistant"
if [[ "$MODELS" != "true" ]]; then
    ok "skipped (--no-models)"
elif [[ "$STORAGE_RO" == "true" ]]; then
    warn "skipped: the storage drive is read-only, so no model can be downloaded or built."
    warn "After repairing the drive, run: bash scripts/update.sh --no-pull"
elif ! command -v ollama >/dev/null; then
    warn "ollama is not installed; skipping."
else
    for _ in $(seq 1 20); do curl -s --max-time 2 http://127.0.0.1:11434/api/version >/dev/null 2>&1 && break; sleep 1; done
    echo "  This Pi's model: $(bash "$REPO_DIR/ai/setup_ollama.sh" tier | cut -d' ' -f1) (downloads it if missing — needs internet the first time)"
    as_owner bash "$REPO_DIR/ai/setup_ollama.sh" setup </dev/null 2>&1 | sed 's/^/  /' || warn "AI setup reported a problem (see above)"
fi

# ── 7. Verify ─────────────────────────────────────────────────────────────────
step 7 "Health check"
if as_owner bash "$REPO_DIR/scripts/doctor.sh"; then
    echo ""
    echo -e "${GREEN}Update complete — everything checked out.${NC} Dashboard: http://$(hostname).local:8080"
else
    echo ""
    echo -e "${YELLOW}Update finished, but the doctor found problems (listed above with fixes).${NC}"
    echo "Run 'bash scripts/doctor.sh --save' and share ~/survive_doctor.txt if you need help."
    exit 1
fi
