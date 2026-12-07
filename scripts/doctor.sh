#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — Doctor: a read-only health report
#
#   bash scripts/doctor.sh              # print the report
#   bash scripts/doctor.sh --save       # also write it to ~/survive_doctor.txt
#
# Changes nothing. It checks the things that have actually gone wrong on real
# installs — a stale dashboard process, a service whose unit points at a
# missing binary, a model too large for the Pi's memory, a full disk, a damaged
# index — and ends with a list of what failed and the command that fixes it.
# When asking for help, paste the whole output.
# =============================================================================
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_CONF="$REPO_DIR/config/survive.conf"
[[ -f "$_CONF" ]] || _CONF="${_CONF}.example"
# shellcheck disable=SC1090
[[ -f "$_CONF" ]] && source "$_CONF"

STORAGE_PATH="${SURVIVE_STORAGE_PATH:-/mnt/survive}"
# shellcheck source=scripts/lib_storage.sh
source "$REPO_DIR/scripts/lib_storage.sh"
DASH="${SURVIVE_DASHBOARD_URL:-http://127.0.0.1:8080}"
OLLAMA_URL="${SURVIVE_OLLAMA_HOST:-http://127.0.0.1:11434}"

SAVE=""
[[ "${1:-}" == "--save" ]] && SAVE="${HOME:-/tmp}/survive_doctor.txt"

if [[ -t 1 && -z "$SAVE" ]]; then
    GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
else
    GREEN=''; RED=''; YELLOW=''; BLUE=''; NC=''
fi

PROBLEMS=()     # "what is wrong|command that fixes it"
section() { echo ""; echo -e "${BLUE}── $* ──${NC}"; }
ok()      { echo -e "  ${GREEN}OK  ${NC} $*"; }
bad()     { echo -e "  ${RED}FAIL${NC} $1"; PROBLEMS+=("$1|${2:-}"); }
note()    { echo -e "  ${YELLOW}NOTE${NC} $*"; }
have()    { command -v "$1" >/dev/null 2>&1; }

# journalctl needs group membership or root; use passwordless sudo when offered.
jctl() {
    if journalctl -n 0 >/dev/null 2>&1; then journalctl "$@" 2>/dev/null
    elif sudo -n true 2>/dev/null; then sudo -n journalctl "$@" 2>/dev/null
    fi
}

# curl prints 000 itself when nothing answers; never append a second one.
http_code() {
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-20}" "$1" 2>/dev/null) || true
    echo "${code:-000}"
}

# NOTE on style: this script runs with pipefail, and `producer | grep -q`
# makes grep exit at the first match, which kills the producer with SIGPIPE
# and turns a MATCH into a failed pipeline. So output is captured into a
# variable first and tested with [[ ]] instead.

report() {
echo "SurviveV1 doctor — $(date '+%Y-%m-%d %H:%M:%S')"
echo "repo: $REPO_DIR  (commit $(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo '?'), branch $(git -C "$REPO_DIR" branch --show-current 2>/dev/null || echo '?'))"

# ── Machine ───────────────────────────────────────────────────────────────────
section "Machine"
[[ -r /proc/device-tree/model ]] && echo "  model:  $(tr -d '\0' < /proc/device-tree/model)"
ram_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
avail_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
swap_mb=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo)
swap_free=$(awk '/SwapFree/ {print int($2/1024)}' /proc/meminfo)
echo "  memory: ${ram_mb} MB total, ${avail_mb} MB available; swap ${swap_mb} MB (${swap_free} MB free)"
echo "  uptime: $(uptime -p 2>/dev/null || true); load $(cut -d' ' -f1-3 /proc/loadavg)"
if (( avail_mb < 300 )); then
    bad "Only ${avail_mb} MB of memory is available — everything will crawl" \
        "sudo systemctl restart ollama   # frees a loaded AI model"
fi
# Under-voltage is the classic cause of a USB drive dropping out mid-write.
if have vcgencmd; then
    throttled=$(vcgencmd get_throttled 2>/dev/null | sed -n 's/.*=//p')
    if [[ -n "$throttled" && "$throttled" != "0x0" ]]; then
        if (( throttled & 0x1 )); then
            bad "The Pi is under-voltage RIGHT NOW (get_throttled=$throttled) — USB drives disconnect and corrupt under this" \
                "use the official 27 W (5 V / 5 A) power supply; power the drive from a powered hub if it has no supply of its own"
        elif (( throttled & 0x10000 )); then
            note "under-voltage has occurred since boot (get_throttled=$throttled) — a weak power supply can make the USB drive drop out"
        fi
    fi
fi
oom=$(jctl -k -b --no-pager | grep -ci 'out of memory\|oom-kill' || true)
if [[ "${oom:-0}" =~ ^[0-9]+$ ]] && (( oom > 0 )); then
    bad "The kernel killed processes for lack of memory $oom time(s) since boot" \
        "bash ai/setup_ollama.sh check   # find models too large for this Pi"
    jctl -k -b --no-pager | grep -i 'killed process' | tail -3 | sed 's/^/        /'
fi

# ── Disks ─────────────────────────────────────────────────────────────────────
section "Disks"
root_free_mb=$(df -Pm / | awk 'NR==2 {print $4}')
echo "  /             $(df -Ph / | awk 'NR==2 {print $4 " free of " $2 " (" $5 " used)"}')"
if (( root_free_mb < 1024 )); then
    bad "The system disk (SD card) has only ${root_free_mb} MB free" \
        "du -xsh /usr/share/ollama /var/log /var/cache/apt 2>/dev/null   # AI models on the SD card are the usual culprit"
fi
if mountpoint -q "$STORAGE_PATH" 2>/dev/null || [[ -d "$STORAGE_PATH/zim" ]]; then
    echo "  $STORAGE_PATH  $(df -Ph "$STORAGE_PATH" | awk 'NR==2 {print $4 " free of " $2 " (" $5 " used)"}')"
    st_free_mb=$(df -Pm "$STORAGE_PATH" | awk 'NR==2 {print $4}')
    (( st_free_mb < 5120 )) && bad "The storage drive has only ${st_free_mb} MB free" \
        "bash ai/setup_ollama.sh check   # then 'ollama rm <model>' for ones marked TOO LARGE"
    mountpoint -q "$STORAGE_PATH" 2>/dev/null || note "$STORAGE_PATH is a plain folder, not a mounted drive"
    # Read/write errors reported by the disk itself, since boot. Three cases
    # that need different advice:
    #   * the disk went SILENT (timeouts, "not ready", size 0): the dock,
    #     cable or power, far more often than the drive's memory;
    #   * repeats on the SAME few sectors: unreadable areas on the drive;
    #   * a drive that went silent, came back, and has been quiet and
    #     writable since: history, not a current fault — the kernel log keeps
    #     the lines until the next reboot, and reporting them as a failure
    #     forever would teach people to ignore this report. Bad sectors get no
    #     such amnesty: they only complain when read, so quiet proves nothing.
    disk=$(storage_disk_for "$STORAGE_PATH")
    if [[ -n "$disk" ]]; then
        klog=$(jctl -k -b --no-pager || true)
        io_lines=$(printf '%s\n' "$klog" | grep "I/O error, dev $disk" || true)
        if [[ -n "$io_lines" ]]; then
            io_count=$(printf '%s\n' "$io_lines" | wc -l)
            io_sectors=$(printf '%s\n' "$io_lines" | grep -o 'sector [0-9]*' | sort -u | wc -l)
            io_recent=$(jctl -k -b --no-pager --since "-30min" | grep -c "I/O error, dev $disk" || true)
            io_last=$(printf '%s\n' "$io_lines" | tail -1 | awk '{print $1, $2, $3}')
            went_offline=false
            if printf '%s\n' "$klog" | kernel_log_shows_disk_offline "$disk"; then went_offline=true; fi
            if [[ "$went_offline" == "true" && "${io_recent:-0}" == "0" ]] && ! storage_is_readonly "$STORAGE_PATH"; then
                note "The drive (/dev/$disk) stopped answering earlier since boot ($io_count failed read/write(s), last: $io_last). None in the last 30 minutes and it is writable now."
                echo "        A drive going silent is usually the dock/enclosure, cable or power, not a bad spot on the drive."
                echo "        If it happens again, see \"The drive stops answering\" in docs/TROUBLESHOOTING.md."
                echo "        (This note clears at the next reboot.)"
            elif [[ "$went_offline" == "true" ]]; then
                bad "The drive (/dev/$disk) stopped answering ($io_count failed read/write(s) since boot) — usually the dock/enclosure, cable or power rather than the drive itself" \
                    "see \"The drive stops answering\" in docs/TROUBLESHOOTING.md (do not run fsck while it is silent)"
            else
                bad "The drive (/dev/$disk) reported $io_count read/write error(s) since boot, on $io_sectors different sector(s) — it has unreadable areas or is failing" \
                    "copy notes/, shared/ and .map_pins.db off the drive NOW, then see \"The drive reports I/O errors\" in docs/TROUBLESHOOTING.md"
                printf '%s\n' "$io_lines" | grep -o 'sector [0-9]*' | sort | uniq -c | sort -rn | head -5 | sed 's/^/        errors per /'
            fi
        fi
        # A USB 3 drive that negotiated USB 2 works, ten times slower — and it
        # means a black port, a USB 2 cable, or a USB-C adapter the wrong way up.
        usb_speed=$(disk_usb_speed "$disk")
        if [[ "$usb_speed" == "480" ]]; then
            note "The storage drive is connected at USB 2 speed (480 Mb/s), about ten times slower than USB 3."
            echo "        Use a blue USB port. If its USB-C plug goes into an adapter, turn the plug over (many adapters"
            echo "        carry USB 3 one way up only), or use a cable marked SS / USB 3.  Check: lsusb -t"
        fi
    fi
    if storage_is_readonly "$STORAGE_PATH"; then
        # The single most disruptive state there is: everything still reads,
        # so pages load, while every write fails and write-dependent services
        # (Kolibri, Jellyfin) cannot start.
        bad "The storage drive is mounted READ-ONLY ($(storage_mount_source "$STORAGE_PATH")) — nothing can be saved: AI model downloads, notes, map pins and indexes fail, and Kolibri and Jellyfin cannot start" \
            "see \"Storage drive is read-only\" in docs/TROUBLESHOOTING.md — find the cause before repairing"
        why=$(jctl -k -b --no-pager | grep -iE 'remounting filesystem read-only|emergency_ro|EXT4-fs (error|warning)|I/O error|medium error|unrecovered read|exFAT-fs.*error|FAT-fs.*error|ntfs.*(dirty|error)|usb.*(reset|disconnect)|under-?voltage' | tail -6)
        if [[ -n "$why" ]]; then
            echo "    kernel log (why it happened):"
            printf '%s\n' "$why" | sed 's/^/        /'
        else
            echo "    no cause in this boot's kernel log readable without sudo; run: sudo dmesg | grep -iE 'ext4|i/o error|remount|usb|voltage' | tail -30"
        fi
    elif [[ ! -w "$STORAGE_PATH" ]]; then
        note "$STORAGE_PATH is not writable by $(id -un)"
    fi
else
    bad "Storage drive is not mounted at $STORAGE_PATH" "sudo mount $STORAGE_PATH"
fi

# ── Dashboard ─────────────────────────────────────────────────────────────────
section "Dashboard ($DASH)"
health=$(curl -s --max-time 10 "$DASH/health" 2>/dev/null || true)
if [[ "$health" == *'"status"'* ]]; then
    build=$(printf '%s' "$health" | sed -n 's/.*"build" *: *"\([^"]*\)".*/\1/p')
    want=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo "")
    echo "  running build: ${build:-<none: predates scripts/update.sh>}   repo: ${want:-?}"
    if [[ -n "$want" && "${build:-}" != "$want" ]]; then
        bad "The running dashboard is not the code in this folder (running '${build:-old}', folder has '$want')" \
            "bash scripts/update.sh --no-pull"
    else
        ok "dashboard is running the current code"
    fi
else
    bad "Dashboard does not answer on $DASH/health" "bash scripts/update.sh --no-pull"
fi
if have ss; then
    listener=$(ss -ltnpH 'sport = :8080' 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)",pid=\([0-9]*\).*/\1 (pid \2)/p' | head -1)
    [[ -n "$listener" ]] && echo "  port 8080 is held by: $listener"
fi
echo "  pages (HTTP status, seconds):"
for path in / /files /ai /maps /notes /comms /apps /drugs /content /status /search?q=water \
            /api/status /api/system /api/downloads /api/recent; do
    out=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 60 "$DASH$path" 2>/dev/null || echo "000 0")
    code=${out%% *}; secs=${out##* }
    printf '    %-18s %s  %ss\n' "$path" "$code" "$secs"
    if [[ "$code" != 2* && "$code" != 3* ]]; then
        bad "Dashboard page $path returns HTTP $code" "bash scripts/update.sh --no-pull   # then re-run the doctor"
    fi
done
errs=$(jctl -u survive-dashboard -b --no-pager -n 400 | grep -c 'Traceback' || true)
if [[ "${errs:-0}" =~ ^[0-9]+$ ]] && (( errs > 0 )); then
    note "$errs Python error(s) in the dashboard log since boot; the most recent:"
    jctl -u survive-dashboard -b --no-pager -n 400 | grep -A14 'Traceback' | tail -16 | sed 's/^/        /'
fi

# The session key. A file that exists but holds no key (empty, or NUL bytes
# after a power cut) breaks only the pages with a form in them — Drugs, Shared
# files, note editing — so it looks like one broken tab, not a broken install.
KEY_FILE="${SURVIVE_OPT_DIR:-/opt/survive}/config/.secret_key"
if [[ -f "$KEY_FILE" ]]; then
    if [[ -r "$KEY_FILE" ]]; then
        key_len=$(tr -d '\000 \t\r\n' < "$KEY_FILE" | wc -c)
    else
        key_len=$(stat -c %s "$KEY_FILE" 2>/dev/null || echo 0)
    fi
    if (( key_len < 16 )); then
        bad "The dashboard's session key file holds no key ($KEY_FILE) — pages with forms (Drugs, Shared files, note editing) answer HTTP 500" \
            "sudo rm $KEY_FILE && sudo systemctl restart survive-dashboard"
    fi
fi

# ── Indexes ───────────────────────────────────────────────────────────────────
section "Indexes on the storage drive"
check_db() {   # name, file, table, rebuild command
    local name="$1" file="$2" table="$3" fix="$4"
    if [[ ! -f "$file" ]]; then note "$name: not built yet ($fix)"; return; fi
    if python3 - "$file" "$table" <<'PY' 2>/dev/null
import sqlite3, sys
conn = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True, timeout=5)
conn.execute(f"SELECT 1 FROM {sys.argv[2]} LIMIT 1").fetchone()
PY
    then ok "$name is readable"
    else bad "$name is damaged ($file)" "$fix"
    fi
}
check_db "drug index"      "$STORAGE_PATH/.drug_index.db"    drugs  "python3 scripts/build_drug_index.py"
check_db "document index"  "$STORAGE_PATH/.content_index.db" chunks "python3 scripts/index_documents.py"
check_db "filename index"  "$STORAGE_PATH/.search_index.db"  files  "rm $STORAGE_PATH/.search_index.db   # it rebuilds itself"

# ── Services ──────────────────────────────────────────────────────────────────
section "Services"
check_service() {   # label, unit, port
    local label="$1" unit="$2" port="$3" state enabled code exe
    local unit_files
    unit_files=$(have systemctl && systemctl list-unit-files "$unit.service" 2>/dev/null || true)
    if [[ "$unit_files" == *"$unit"* ]]; then
        state=$(systemctl is-active "$unit" 2>/dev/null || true)
        enabled=$(systemctl is-enabled "$unit" 2>/dev/null || true)
    else
        state="no-unit"; enabled="-"
    fi
    code=$(http_code "http://127.0.0.1:$port/" 8)
    printf '  %-26s unit=%-9s enabled=%-9s port %-5s -> HTTP %s\n' "$label" "$state" "$enabled" "$port" "$code"
    [[ "$state" == "no-unit" || "$enabled" == "disabled" || "$enabled" == "masked" ]] && return
    if [[ "$state" != "active" || "$code" == "000" ]]; then
        # ConditionPathExists units (mesh clients) are meant to stay off until installed.
        if [[ "$state" == "inactive" && "$(systemctl show -p ConditionResult --value "$unit" 2>/dev/null)" == "no" ]]; then
            return
        fi
        exe=$(systemctl show -p ExecStart --value "$unit" 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -1)
        if [[ -n "$exe" && ! -x "$exe" ]]; then
            bad "$label is down: its service file points at $exe, which does not exist" \
                "sudo bash scripts/generate_services.sh && sudo systemctl restart $unit"
        else
            bad "$label is down (unit: $state, port $port: HTTP $code)" "sudo systemctl restart $unit"
        fi
        jctl -u "$unit" -b --no-pager -n 4 | sed 's/^/        /'
    fi
}
# An older SurviveV1 replaced Jellyfin's whole service file with one that
# starts it without the package's settings; it then exits at once because it
# cannot find its own web interface.
if grep -qs 'SurviveV1 override' /etc/systemd/system/jellyfin.service; then
    bad "Videos (Jellyfin) is started by an outdated SurviveV1 service file that ignores Jellyfin's own settings" \
        "bash scripts/update.sh --no-pull"
fi
check_service "Wikipedia (Kiwix)"      kiwix               8081
check_service "Education (Kolibri)"    kolibri             8082
check_service "E-books (Calibre-Web)"  calibre-web         8083
check_service "Videos (Jellyfin)"      jellyfin            8096
check_service "AI (Ollama)"            ollama              11434
check_service "Mesh (Meshtastic)"      survive-meshtastic  8084
check_service "Mesh (MeshCore)"        survive-meshcore    8085

# ── AI ────────────────────────────────────────────────────────────────────────
section "AI models"
if have ollama && curl -s --max-time 5 "$OLLAMA_URL/api/version" >/dev/null 2>&1; then
    echo "  ollama $(curl -s --max-time 5 "$OLLAMA_URL/api/version" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
    if have systemctl; then
        cap=$(systemctl show -p MemoryMax --value ollama 2>/dev/null || true)
        budget=$(bash "$REPO_DIR/ai/setup_ollama.sh" budget 2>/dev/null || echo 0)
        if [[ "$cap" =~ ^[0-9]+$ ]]; then
            cap_mb=$(( cap / 1048576 ))
            echo "  service memory ceiling: ${cap_mb} MB (this Pi should have ${budget} MB)"
            if (( cap_mb + 64 < budget )); then
                bad "Ollama's service is capped at ${cap_mb} MB, below what this Pi's models need (${budget} MB)" \
                    "sudo bash scripts/generate_services.sh && sudo systemctl restart ollama"
            fi
        elif [[ -n "$cap" ]]; then
            echo "  service memory ceiling: $cap"
        fi
        hi=$(systemctl show -p MemoryHigh --value ollama 2>/dev/null || true)
        if [[ "$hi" =~ ^[0-9]+$ ]] && (( hi / 1048576 + 64 < budget )); then
            bad "Ollama's service still has the old $(( hi / 1048576 )) MB soft memory limit" \
                "sudo bash scripts/generate_services.sh && sudo systemctl restart ollama"
        fi
    fi
    pid=$(pgrep -x ollama | head -1 || true)
    if [[ -n "$pid" && -r "/proc/$pid/environ" ]]; then
        mdir=$(tr '\0' '\n' < "/proc/$pid/environ" | sed -n 's/^OLLAMA_MODELS=//p' | head -1)
        echo "  models directory: ${mdir:-<default: under the SD card>}"
        if [[ "${mdir:-}" != "$STORAGE_PATH/ai_models/ollama" ]]; then
            bad "Ollama stores models in '${mdir:-its default folder on the SD card}', not on the storage drive" \
                "sudo bash scripts/generate_services.sh && sudo systemctl restart ollama"
        fi
    fi
    model_report=$(bash "$REPO_DIR/ai/setup_ollama.sh" check 2>&1 | sed 's/\x1b\[[0-9;]*m//g')
    printf '%s\n' "$model_report" | sed 's/^/  /'
    if [[ "$model_report" == *"TOO LARGE"* ]]; then
        # Not a failure — the assistant works — but these can never load here,
        # the chat page marks them "too large", and they hold disk space.
        note "Models marked TOO LARGE cannot run on this Pi. To reclaim the space:"
        printf '%s\n' "$model_report" | awk '/TOO LARGE/ {print "         ollama rm " $1}'
    fi
    installed=$(ollama list 2>/dev/null | awk 'NR>1 {print $1}')
    if [[ $'\n'"$installed" != *$'\n'survive* ]]; then
        bad "The 'survive' assistant model has not been built" "bash ai/setup_ollama.sh setup"
    else
        # Ask it one short question: "installed" is not the same as "answers".
        answer=$(curl -s --max-time 180 "$OLLAMA_URL/api/generate" \
            -d '{"model":"survive","prompt":"Reply with the single word: ready","stream":false,"think":false,"options":{"num_predict":8}}' 2>/dev/null || true)
        if [[ "$answer" == *'"response"'* && "$answer" != *'"error"'* ]]; then
            ok "the 'survive' assistant answers"
        else
            bad "The 'survive' assistant is installed but does not answer: $(printf '%s' "$answer" | cut -c1-140)" \
                "bash ai/setup_ollama.sh setup   # rebuilds it on the model sized for this Pi"
        fi
    fi
else
    bad "Ollama is not answering on $OLLAMA_URL" "sudo systemctl restart ollama"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
section "Summary"
if (( ${#PROBLEMS[@]} == 0 )); then
    echo -e "  ${GREEN}Everything checked out.${NC}"
else
    echo -e "  ${RED}${#PROBLEMS[@]} problem(s):${NC}"
    local_i=1
    for p in "${PROBLEMS[@]}"; do
        echo "  $local_i. ${p%%|*}"
        [[ -n "${p##*|}" ]] && echo "       fix: ${p##*|}"
        local_i=$((local_i + 1))
    done
    echo ""
    if storage_is_readonly "$STORAGE_PATH"; then
        echo "  Repair the READ-ONLY storage drive first (docs/TROUBLESHOOTING.md,"
        echo "  \"Storage drive is read-only\") — several other items above are caused by it."
        echo "  Then run:  bash scripts/update.sh --no-pull"
    else
        echo "  Most of these are repaired by:  bash scripts/update.sh"
    fi
fi
return "${#PROBLEMS[@]}"
}

if [[ -n "$SAVE" ]]; then
    report | tee "$SAVE"
    rc=${PIPESTATUS[0]}
    echo ""; echo "Saved to $SAVE"
else
    report
    rc=$?
fi
(( rc > 0 )) && exit 1
exit 0
