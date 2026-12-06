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

# ── Detect total RAM in MB (used to gate model selection) ─────────────────────
total_ram_mb() {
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

# ── RAM tier -> model ─────────────────────────────────────────────────────────
# CPU-only inference (Hailo-8L accelerates vision, not LLMs). Each RAM tier has
# ONE primary base model and one alternate from the other family, so the two
# can be compared on real hardware (`pull-alt`, then `bench`):
#
#   RAM        primary      download   alternate    download
#   < 6 GB     gemma4:e2b   4.6 GB     qwen3.5:2b   2.7 GB
#   6-14 GB    qwen3.5:4b   3.3 GB     gemma4:e4b   6.6 GB
#   >= 14 GB   qwen3.5:9b   6.6 GB     gemma4:12b   8.0 GB
#   always     llama3.2:1b  1.3 GB     (fast fallback)
#
# Downloads are the Ollama registry sizes (weights + vision encoder). Why these:
# on independent benchmarks Qwen 3.5 4B/9B answer knowledge questions better
# than the Gemma 4 model of the same tier at an equal or smaller download; at
# the 2B size the one published Pi 5 measurement had Gemma 4 E2B about twice as
# fast as Qwen 3.5 2B and more accurate, so the smallest tier stays on Gemma.
# Nobody has published Pi 5 speeds for the larger pairs: measure with `bench`.
#
# Echoes "<primary> <alternate>" for a RAM size in MB.
models_for_ram() {
    local ram_mb="$1"
    if   (( ram_mb >= 14336 )); then echo "qwen3.5:9b gemma4:12b"
    elif (( ram_mb >= 6144  )); then echo "qwen3.5:4b gemma4:e4b"
    else                             echo "gemma4:e2b qwen3.5:2b"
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

# One tiny model always comes along: it answers in seconds when the primary is
# too slow for an urgent question, and covers a failed primary download.
FALLBACK_MODEL="llama3.2:1b"

pull_one() {
    local model="$1"
    info "Pulling $model..."
    if OLLAMA_MODELS="$MODELS_DIR" ollama pull "$model"; then
        success "$model downloaded"
    else
        warn "$model failed -- check disk space"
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
        models=("qwen3.5:9b" "gemma4:12b" "qwen3.5:4b" "gemma4:e4b" \
                "gemma4:e2b" "qwen3.5:2b" "$FALLBACK_MODEL")
        warn "--all requested: pulling every tier (~33 GB)"
    else
        info "Base model -> $primary  (+ $FALLBACK_MODEL as a fast fallback)"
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

# ── `ollama run` without hidden reasoning ────────────────────────────────────
# Gemma 4 and Qwen 3.5 "think" before answering unless told not to, which on a
# Pi is minutes of extra CPU per question. Ollama builds older than the flag
# reject it, so probe before using it. Fills the THINK_ARGS array.
THINK_ARGS=()
detect_think_flag() {
    THINK_ARGS=()
    if ollama run --help 2>&1 | grep -q -- '--think'; then
        THINK_ARGS=(--think=false)
    fi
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
    info "First run of each model includes loading it from disk (LOAD column)."
    printf '%-26s %8s %8s %8s  %s\n' "MODEL" "LOAD s" "TOKENS" "TOK/S" "ANSWER (start)"
    while IFS= read -r model; do
        body=$(python3 -c 'import json, sys
print(json.dumps({"model": sys.argv[1], "prompt": sys.argv[2], "stream": False,
                  "think": False, "options": {"num_predict": 120}}))' "$model" "$prompt")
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
        info "Quick test with $TEST_MODEL..."
        detect_think_flag
        RESPONSE=$(OLLAMA_MODELS="$MODELS_DIR" ollama run "$TEST_MODEL" "${THINK_ARGS[@]}" \
            "In one sentence: how do you purify water by boiling?" 2>/dev/null || echo "FAILED")
        echo "Response: $RESPONSE"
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
        tier) ;;
        *) mkdir -p "$MODELS_DIR" ;;
    esac
    case "$cmd" in
        setup)
            detect_hailo
            start_ollama
            pull_models
            create_survival_model "$(select_base_model)"
            test_models
            print_usage
            ;;
        pull) pull_models ;;
        pull-all) PULL_ALL=true pull_models ;;
        pull-alt) start_ollama && pull_one "$(select_alt_model)" ;;
        bench) start_ollama && bench_models "${2:-}" ;;
        # Prints "<base> <alternate>" for this machine, or for a given RAM in MB.
        tier) echo "$(select_base_model "${2:-$(total_ram_mb)}") $(select_alt_model "${2:-$(total_ram_mb)}")" ;;
        test) start_ollama && test_models ;;
        list) OLLAMA_MODELS="$MODELS_DIR" ollama list ;;
        *) echo "Usage: $0 [setup|pull|pull-all|pull-alt|bench [\"prompt\"]|tier [ram_mb]|test|list]" ;;
    esac
}

main "$@"
