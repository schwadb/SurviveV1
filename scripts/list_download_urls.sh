#!/usr/bin/env bash
# =============================================================================
# SurviveV1 — List the public URLs baked into our shell scripts and configs
# Usage: bash scripts/list_download_urls.sh
# Used by .github/workflows/url-health.yml to find dead download links.
#
# Skipped, because nobody could fetch them: addresses on the Pi or the local
# network, and ones that contain a shell variable or a wildcard.
# =============================================================================
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# "]" must come first inside the brackets. Escaping it as "\]" ends the set
# early, and then the pattern matches nothing at all.
grep -rhoE "https?://[][A-Za-z0-9._~:/?#@!\$&'()*+,;=%{}-]+" \
        --exclude="$(basename "${BASH_SOURCE[0]}")" \
        download/ setup/ sync/ scripts/ config/ \
    | sed -E "s/[]\"').,;:]+\$//" \
    | grep -vE '[$*{}]' \
    | grep -E '^https?://[^/:]+\.[^/:]+' \
    | grep -vE '^https?://(localhost|[^/:]+\.local|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' \
    | sort -u
