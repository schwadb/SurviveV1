#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — Ollama setup and model management
# Optimized for Raspberry Pi 5 (4 GB default). Hailo-8L does NOT accelerate
# LLMs -- only Hailo-10H (AI HAT+ 2) does. Ollama always runs on CPU here.
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_CONF="$REPO_DIR/config/survive.conf"
[[ -f "$_CONF" ]] || _CONF="${_CONF}.example"   # fall back to shipped defaults
if [[ ! -f "$_CONF" ]]; then echo "[WARN] Config not found at $_CONF -- using defaults" >&2; else source "$_CONF"; fi

STORAGE_PATH="${SURVIVE_STORAGE_PATH:-/mnt/survive}"
MODELS_DIR="$STORAGE_PATH/ai_models/ollama"
export OLLAMA_MODELS="$MODELS_DIR"

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()    { echo -e "${BLUE}[OLLAMA]${NC} $*"; }
success() { echo -e "${GREEN}[OLLAMA]${NC} $*"; }
warn()    { echo -e "${YELLOW}[OLLAMA]${NC} $*"; }

# shellcheck source=scripts/lib_storage.sh
source "$REPO_DIR/scripts/lib_storage.sh"

# Stop BEFORE downloading gigabytes that cannot be saved. `ollama pull` fetches
# every layer and only then fails writing the manifest, so without this check
# a read-only drive costs a full download per model and ends with a message
# about disk space.
require_writable_models_dir() {
    # A real write, not `test -w`: an ext4 filesystem in emergency read-only
    # state still reports itself writable to access(2).
    if mkdir -p "$MODELS_DIR" 2>/dev/null && dir_accepts_writes "$MODELS_DIR"; then
        return 0
    fi
    if storage_is_readonly "$STORAGE_PATH" || [[ -d "$MODELS_DIR" && -w "$MODELS_DIR" ]]; then
        storage_readonly_help "$STORAGE_PATH" | while IFS= read -r line; do warn "$line"; done
    else
        warn "Cannot write to $MODELS_DIR (owner: $(stat -c '%U' "$MODELS_DIR" 2>/dev/null || echo '?'), you: $(id -un))."
        warn "Is the storage drive mounted? Check with: findmnt $STORAGE_PATH"
    fi
    exit 1
}

# ── Detect total RAM in MB (used to gate model selection) ─────────────────────
# SURVIVE_RAM_MB overrides detection — for containers and VMs whose
# /proc/meminfo reports the host's memory rather than their own limit.
total_ram_mb() {
    if [[ "${SURVIVE_RAM_MB:-}" =~ ^[0-9]+$ ]]; then
        echo "$SURVIVE_RAM_MB"
        return
    fi
    awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0
}

# ── Warn if Hailo hardware is present but cannot accelerate LLMs ──────────────
detect_hailo() {
    if command -v hailortcli &>/dev/null; then
        local hw
        hw=$(hailortcli fw-control identify 2>/dev/null | awk -F: '/Device Architecture/ {print $2}' | tr -d ' ')
        if [[ -n "$hw" ]]; then
            info "Detected Hailo device: $hw"
            if [[ "$hw" == *"HAILO8"* ]] && [[ "$hw" != *"HAILO10"* ]]; then
                warn "Hailo-8L cannot accelerate LLMs (vision-only, 13 TOPS)."
                warn "Ollama will run on CPU. See docs/ai_hat_setup.md."
            fi
        fi
    fi
}

# ── Ensure Ollama is running ──────────────────────────────────────────────────
start_ollama() {
    # OLLAMA_MODELS is a SERVER-side variable. Pulling against a server that
    # was started with a different models directory silently writes there —
    # which is how the vendor's ollama.service (models in
    # /usr/share/ollama/.ollama) ends up filling the SD card. So: verify the
    # running server's directory and restart it if it disagrees.
    local pid running_dir
    pid=$(pgrep -x ollama | head -1 || true)
    if [[ -n "$pid" ]]; then
        running_dir=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null \
                      | sed -n 's/^OLLAMA_MODELS=//p' | head -1)
        if [[ "$running_dir" != "$MODELS_DIR" ]]; then
            warn "Ollama is running with models in ${running_dir:-/usr/share/ollama/.ollama (default)}"
            warn "Restarting it against $MODELS_DIR so models land on your storage drive"
            systemctl stop ollama 2>/dev/null || true
            pkill -x ollama 2>/dev/null || true
            sleep 2
            if pgrep -x ollama &>/dev/null; then
                warn "Could not stop the running server — re-run this script with sudo,"
                warn "or models will be written to ${running_dir:-the SD card}."
            fi
        fi
    fi

    if ! pgrep -x ollama &>/dev/null; then
        info "Starting Ollama server (models: $MODELS_DIR)..."
        OLLAMA_MODELS="$MODELS_DIR" ollama serve &>/var/log/survive_ollama.log &
        sleep 4
    fi
    if curl -s http://localhost:11434 &>/dev/null; then
        success "Ollama is running"
    else
        warn "Ollama may not be ready yet -- waiting..."
        sleep 5
    fi
}

# ── Memory: what Ollama may use, and what each model needs ───────────────────
# Ollama (0.40) loads a model's weights AND its bundled vision encoder into
# ordinary process memory — none of it is reclaimable file cache — so a model
# either fits in RAM or its runner is killed while loading. The figures below
# are measured resident sizes at num_ctx 4096 (MB), not download sizes; the
# download-size guesses this script used before were 2-3x too low.
model_need_mb() {
    case "$1" in
        gemma3:1b)          echo 1222 ;;
        llama3.2:1b)        echo 1908 ;;
        qwen3.5:0.8b)       echo 2212 ;;
        qwen3.5:2b-q4_K_M)  echo 2472 ;;
        llama3.2:3b)        echo 2813 ;;
        qwen3.5:2b)         echo 3501 ;;
        qwen3.5:4b)         echo 4081 ;;
        gemma4:e2b)         echo 5100 ;;
        qwen3.5:9b)         echo 6697 ;;
        gemma4:e4b)         echo 7310 ;;
        gemma4:12b)         echo 9826 ;;
        *)                  echo 0 ;;      # unknown: cannot judge
    esac
}

# Memory Ollama may use on a machine with $1 MB of RAM: everything except a
# reserve for the OS, dashboard, Kiwix, Kolibri and Jellyfin.
# scripts/generate_services.sh writes this into ollama.service as MemoryMax.
# KEEP IN SYNC with ollama_memory_budget_mb() in web/common.py (a test
# compares the two).
ollama_budget_mb() {
    local ram_mb="${1:-$(total_ram_mb)}" reserve
    if   (( ram_mb < 3072  )); then reserve=512
    elif (( ram_mb < 6144  )); then reserve=1024
    elif (( ram_mb < 14336 )); then reserve=2048
    else                            reserve=3072
    fi
    local budget=$(( ram_mb - reserve ))
    (( budget >= 768 )) || budget=768
    echo "$budget"
}

# True when model $1 fits a machine with $2 MB of RAM, with 256 MB to spare
# for a long conversation's context. Unknown models are given the benefit of
# the doubt.
model_fits() {
    local need
    need=$(model_need_mb "$1")
    (( need == 0 )) && return 0
    (( need + 256 <= $(ollama_budget_mb "${2:-$(total_ram_mb)}") ))
}

# ── RAM tier -> model ─────────────────────────────────────────────────────────
# CPU-only inference (Hailo-8L accelerates vision, not LLMs). Each RAM tier has
# ONE primary base model and one alternate from another family, both chosen to
# FIT that tier's memory budget, so the two can be compared on real hardware
# (`pull-alt`, then `bench`):
#
#   RAM        budget    primary             needs    alternate    needs
#   < 3 GB     ~1.4 GB   gemma3:1b           1.2 GB   llama3.2:1b  1.9 GB   (too small: expect trouble)
#   3-6 GB     ~2.9 GB   qwen3.5:2b-q4_K_M   2.5 GB   gemma3:1b    1.2 GB
#   6-14 GB    ~6.0 GB   qwen3.5:4b          4.1 GB   gemma4:e2b   5.1 GB
#   >= 14 GB   ~13 GB    qwen3.5:9b          6.7 GB   gemma4:12b   9.8 GB
#   always               llama3.2:1b         1.9 GB   (fast fallback)
#
# Why these: Qwen 3.5 4B/9B score higher on knowledge questions than the Gemma 4
# model that fits the same tier. gemma4:e2b and gemma4:e4b, the old 4 GB and
# 8 GB choices, need 5.1 GB and 7.3 GB — neither ever fit the Pi it was
# assigned to. Speed on a Pi 5 is unmeasured for most of these: use `bench`.
#
# Echoes "<primary> <alternate>" for a RAM size in MB.
models_for_ram() {
    local ram_mb="$1"
    if   (( ram_mb >= 14336 )); then echo "qwen3.5:9b gemma4:12b"
    elif (( ram_mb >= 6144  )); then echo "qwen3.5:4b gemma4:e2b"
    elif (( ram_mb >= 3072  )); then echo "qwen3.5:2b-q4_K_M gemma3:1b"
    else                             echo "gemma3:1b llama3.2:1b"
    fi
}

# ── Select the base model for the `survive` assistant ────────────────────────
# SURVIVE_AI_BASE_MODEL (survive.conf) pins it; otherwise the RAM tier decides.
# $1 = RAM in MB (defaults to this machine's).
select_base_model() {
    local ram_mb="${1:-$(total_ram_mb)}" pinned="${SURVIVE_AI_BASE_MODEL:-}"
    if [[ -n "$pinned" ]]; then
        # The name is spliced into the Modelfile's FROM line; accept only
        # characters an Ollama model reference can contain.
        if [[ "$pinned" =~ ^[a-zA-Z0-9._:/-]+$ ]]; then
            echo "$pinned"
            return
        fi
        warn "Ignoring SURVIVE_AI_BASE_MODEL='$pinned' (not a valid model name)" >&2
    fi
    local pair
    pair=$(models_for_ram "$ram_mb")
    echo "${pair%% *}"
}

# The model to compare the base against: the tier's alternate, or the tier's
# primary when the alternate is the one that has been pinned.
select_alt_model() {
    local ram_mb="${1:-$(total_ram_mb)}" pair base
    pair=$(models_for_ram "$ram_mb")
    base=$(select_base_model "$ram_mb")
    if [[ "$base" == "${pair##* }" ]]; then echo "${pair%% *}"; else echo "${pair##* }"; fi
}

# Say so, loudly, when a model cannot fit — a pinned one, or one left over
# from an older tier table.
warn_if_too_big() {
    local model="$1" ram_mb="${2:-$(total_ram_mb)}"
    if ! model_fits "$model" "$ram_mb"; then
        warn "$model needs ~$(model_need_mb "$model") MB but Ollama's budget on this ${ram_mb} MB machine is $(ollama_budget_mb "$ram_mb") MB."
        warn "It will be killed while loading. Use the tier default instead: $(models_for_ram "$ram_mb" | cut -d' ' -f1)"
        return 1
    fi
    return 0
}

# One tiny model always comes along: it answers in seconds when the primary is
# too slow for an urgent question, and covers a failed primary download.
FALLBACK_MODEL="llama3.2:1b"

pull_one() {
    local model="$1"
    info "Pulling $model..."
    if OLLAMA_MODELS="$MODELS_DIR" ollama pull "$model"; then
        success "$model downloaded"
    else
        warn "$model failed -- see the error above (no internet, disk full, or the drive is not writable)"
    fi
}

# ── Pull the model for this machine (plus the fallback) ───────────────────────
pull_models() {
    local ram_mb primary
    ram_mb=$(total_ram_mb)
    primary=$(select_base_model "$ram_mb")
    info "Detected ${ram_mb} MB total RAM"

    # ONE model per RAM tier. These gates used to be cumulative, so a 16 GB Pi
    # downloaded every tier -- 35 GB of models where ~9 GB was wanted, and the
    # extras can never be loaded at once anyway (they exceed RAM).
    local models=("$primary" "$FALLBACK_MODEL")
    if [[ "${PULL_ALL:-false}" == "true" ]]; then
        models=("qwen3.5:9b" "gemma4:12b" "qwen3.5:4b" "gemma4:e2b" \
                "qwen3.5:2b-q4_K_M" "gemma3:1b" "$FALLBACK_MODEL")
        warn "--all requested: pulling every tier (~27 GB); the larger ones will not load on a small Pi"
    else
        info "Base model -> $primary  (+ $FALLBACK_MODEL as a fast fallback)"
        info "Memory: Ollama may use $(ollama_budget_mb "$ram_mb") MB here; $primary needs ~$(model_need_mb "$primary") MB"
        warn_if_too_big "$primary" "$ram_mb" || true
        info "Alternate for this tier: $(select_alt_model "$ram_mb")  ('pull-alt' fetches it, 'bench' compares)"
    fi

    local free_gb
    free_gb=$(df -BG "$MODELS_DIR" | tail -1 | awk '{print $4}' | tr -d 'G')
    if [[ "$free_gb" =~ ^[0-9]+$ ]] && (( free_gb < 15 )); then
        warn "Only ${free_gb} GB free at $MODELS_DIR -- downloads may fail"
    fi

    local model
    for model in "${models[@]}"; do
        pull_one "$model"
    done
}

# ── Compare installed models on this hardware ─────────────────────────────────
# Runs one short prompt through every installed model (thinking off, 120 tokens
# max) and prints load time and generation speed, so the tier choice can be
# checked against reality instead of someone else's benchmark.
bench_models() {
    local prompt="${1:-In three sentences: how do I purify water by boiling?}"
    local models model body
    models=$(OLLAMA_MODELS="$MODELS_DIR" ollama list 2>/dev/null | tail -n +2 | awk '{print $1}')
    if [[ -z "$models" ]]; then
        warn "No models installed yet -- run: bash $0 setup"
        return
    fi
    info "Prompt: $prompt"
    info "Each model is loaded from disk (LOAD column), timed, then unloaded."
    printf '%-26s %8s %8s %8s  %s\n' "MODEL" "LOAD s" "TOKENS" "TOK/S" "ANSWER (start)"
    local base_name
    while IFS= read -r model; do
        # `survive:latest` is its base model plus a prompt; judge it by the base.
        base_name="${model%:latest}"
        [[ "$base_name" == "survive" ]] && base_name=$(select_base_model)
        if [[ "${BENCH_ALL:-false}" != "true" ]] && ! model_fits "$base_name"; then
            printf '%-26s skipped: needs ~%s MB, budget here is %s MB (BENCH_ALL=true to try anyway)\n' \
                "$model" "$(model_need_mb "$base_name")" "$(ollama_budget_mb)"
            continue
        fi
        # keep_alive 0: unload as soon as the answer is done, so the next model
        # starts from free memory instead of competing with this one.
        body=$(python3 -c 'import json, sys
print(json.dumps({"model": sys.argv[1], "prompt": sys.argv[2], "stream": False,
                  "think": False, "keep_alive": 0, "options": {"num_predict": 120}}))' "$model" "$prompt")
        curl -s --max-time 1200 http://localhost:11434/api/generate -d "$body" \
        | python3 -c 'import json, sys
name = sys.argv[1]
try:
    data = json.load(sys.stdin)
except ValueError:
    print(f"{name:<26} no response from Ollama")
    sys.exit(0)
error = data.get("error")
if error:
    print(f"{name:<26} error: {error}")
    sys.exit(0)
tokens = data.get("eval_count") or 0
seconds = (data.get("eval_duration") or 0) / 1e9
load = (data.get("load_duration") or 0) / 1e9
rate = tokens / seconds if seconds else 0.0
answer = " ".join((data.get("response") or "").split())[:60]
print(f"{name:<26} {load:>8.1f} {tokens:>8d} {rate:>8.1f}  {answer}")' "$model" || true
    done <<< "$models"
    echo ""
    info "To build the assistant on a different base: set SURVIVE_AI_BASE_MODEL in"
    info "config/survive.conf, then run: bash $0 setup"
}

# ── Which installed models can actually load here ────────────────────────────
check_models() {
    local ram_mb budget models model base_name need verdict
    ram_mb=$(total_ram_mb); budget=$(ollama_budget_mb "$ram_mb")
    info "RAM ${ram_mb} MB -> Ollama may use ${budget} MB. Tier default: $(select_base_model "$ram_mb")"
    models=$(OLLAMA_MODELS="$MODELS_DIR" ollama list 2>/dev/null | tail -n +2 | awk '{print $1}')
    if [[ -z "$models" ]]; then
        warn "No models installed (or Ollama is not running)"
        return
    fi
    printf '%-26s %10s  %s\n' "MODEL" "NEEDS MB" "VERDICT"
    while IFS= read -r model; do
        base_name="${model%:latest}"
        need=$(model_need_mb "$base_name")
        if [[ "$base_name" == "survive" ]]; then
            verdict="the assistant (built on its base model; rebuild with: bash $0 setup)"
            need="-"
        elif (( need == 0 )); then verdict="unknown size — try it with: bash $0 bench"; need="?"
        elif model_fits "$base_name" "$ram_mb"; then verdict="fits"
        else verdict="TOO LARGE — will be killed on load; remove with: ollama rm $model"
        fi
        printf '%-26s %10s  %s\n' "$model" "$need" "$verdict"
    done <<< "$models"
}

# ── Create survival-optimized Modelfile ──────────────────────────────────────
create_survival_model() {
    local base_model="$1"
    info "Creating survival-optimized model from $base_model..."
    local MODELFILE="$REPO_DIR/ai/Modelfile.survival"
    if [[ ! -f "$MODELFILE" ]]; then
        warn "Modelfile not found at $MODELFILE -- skipping survive model creation"
        return
    fi
    # Patch the FROM line at build time so the correct base is baked in.
    local TMP_MF
    TMP_MF=$(mktemp)
    sed "s|^FROM .*|FROM ${base_model}|" "$MODELFILE" > "$TMP_MF"
    OLLAMA_MODELS="$MODELS_DIR" ollama create survive -f "$TMP_MF" \
        && success "Custom 'survive' model created (base: $base_model)" \
        || warn "Custom model creation failed"
    rm -f "$TMP_MF"
}

# ── Test models ───────────────────────────────────────────────────────────────
test_models() {
    info "Testing installed models..."
    MODELS_LIST=$(OLLAMA_MODELS="$MODELS_DIR" ollama list 2>/dev/null | tail -n +2 | awk '{print $1}')

    if [[ -z "$MODELS_LIST" ]]; then
        warn "No models installed yet"
        return
    fi

    echo "Installed models:"
    OLLAMA_MODELS="$MODELS_DIR" ollama list

    # Test with the best available model in priority order.
    local TEST_MODEL=""
    for candidate in survive gemma4:e2b llama3.2:1b; do
        if OLLAMA_MODELS="$MODELS_DIR" ollama list 2>/dev/null | grep -q "^${candidate}"; then
            TEST_MODEL="$candidate"
            break
        fi
    done

    if [[ -n "$TEST_MODEL" ]]; then
        info "Quick test with $TEST_MODEL (first answer includes loading the model)..."
        # Through the HTTP API, not `ollama run`: the CLI reads stdin whenever
        # it is not a terminal (this script runs under `curl | bash`, from the
        # updater, from systemd) and then waits forever for input that never
        # comes. curl also gives the test a time limit.
        RESPONSE=$(curl -s --max-time 300 http://localhost:11434/api/generate \
            -d "{\"model\":\"$TEST_MODEL\",\"prompt\":\"In one sentence: how do you purify water by boiling?\",\"stream\":false,\"think\":false,\"options\":{\"num_predict\":80}}" \
            | python3 -c 'import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print("FAILED (no answer within 5 minutes)")
else:
    print("FAILED: " + str(d["error"]) if d.get("error") else " ".join((d.get("response") or "").split()))' \
            || echo "FAILED")
        echo "Response: $RESPONSE"
        if [[ "$RESPONSE" == FAILED* ]]; then
            warn "$TEST_MODEL did not answer. Check memory with: bash $0 check"
        fi
    else
        warn "No testable model found"
    fi
}

# ── Print usage ───────────────────────────────────────────────────────────────
print_usage() {
    success "Ollama setup complete!"
    echo ""
    echo "  List models:    ollama list"
    echo "  Chat with AI:   ollama run survive"
    echo "  Quick query:    bash ai/query.sh 'How do I start a fire?'"
    echo "  Compare models: bash ai/setup_ollama.sh pull-alt && bash ai/setup_ollama.sh bench"
    echo "  Web UI:         http://localhost:8080/ai"
    echo ""
    echo "  Models stored:  $MODELS_DIR"
    du -sh "$MODELS_DIR" 2>/dev/null || true
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    local cmd="${1:-setup}"
    # `tier` only reports the choice; everything else works in the models dir.
    case "$cmd" in
        tier|budget) ;;
        setup|pull|pull-all|pull-alt) require_writable_models_dir ;;
        *) mkdir -p "$MODELS_DIR" 2>/dev/null || true ;;
    esac
    case "$cmd" in
        setup)
            detect_hailo
            start_ollama
            pull_models
            warn_if_too_big "$(select_base_model)" || true
            create_survival_model "$(select_base_model)"
            test_models
            print_usage
            ;;
        pull) pull_models ;;
        pull-all) PULL_ALL=true pull_models ;;
        pull-alt) start_ollama && pull_one "$(select_alt_model)" ;;
        check) check_models ;;
        # Prints the MB Ollama may use on this machine, or for a given RAM in MB.
        budget) ollama_budget_mb "${2:-$(total_ram_mb)}" ;;
        bench) start_ollama && bench_models "${2:-}" ;;
        # Prints "<base> <alternate>" for this machine, or for a given RAM in MB.
        tier) echo "$(select_base_model "${2:-$(total_ram_mb)}") $(select_alt_model "${2:-$(total_ram_mb)}")" ;;
        test) start_ollama && test_models ;;
        list) OLLAMA_MODELS="$MODELS_DIR" ollama list ;;
        *) echo "Usage: $0 [setup|pull|pull-all|pull-alt|bench [\"prompt\"]|check|tier [ram_mb]|budget [ram_mb]|test|list]" ;;
    esac
}

main "$@"
