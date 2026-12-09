# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Is

Offline-first survival knowledge base for Raspberry Pi 5 + Hailo-8L AI Hat. Flask dashboard at `:8080` aggregates six backend services and provides search, file browsing, and an AI chat interface over ~800 GB of curated content stored on a USB SSD at `/mnt/survive`.

**Critical hardware constraint:** The Hailo-8L NPU (13 TOPS) is a vision accelerator — it **cannot** accelerate Ollama LLMs; with an 8L, all LLM inference is CPU-only. The Hailo-10H CAN run LLMs on-NPU: install its stack with `sudo bash scripts/setup_hailo10.sh` (the 8L and 10H use different drivers — `hailo-all` vs `hailo-h10-all` — and the wrong one fails silently with "Hailo devices not found"). Even on a 10H, Ollama itself stays CPU-only; NPU LLMs come via Hailo's gen-ai packages. Model size limits by RAM: 4 GB Pi → up to ~3B params; 8 GB Pi → up to ~7B params.

---

## Commands

### Lint and test

```bash
# Shell scripts
shellcheck --severity=warning --exclude=SC1090,SC1091 --shell=bash \
  $(find . -name "*.sh" ! -path "./.git/*")

# Python (every module under web/, blueprints included)
pylint web/*.py web/blueprints/*.py \
  --disable=C0114,C0115,C0116 \
  --disable=R0903,R0913,R0914 \
  --fail-under=7.0

# Smoke tests (starts server on :18080, runs 16 assertions, tears down)
SURVIVE_STORAGE_PATH=/tmp/survive_test bash tests/test_smoke.sh
```

### Run the dashboard locally

```bash
pip install -r requirements.txt

# Dev server (single-threaded Flask)
PORT=8080 SURVIVE_STORAGE_PATH=/tmp/survive_test python3 web/server.py

# Production (gunicorn, 2 workers × 4 threads — same as systemd unit)
cd web && gunicorn --bind 0.0.0.0:8080 --workers 2 --threads 4 --timeout 120 server:app
```

### One-click install (Pi 5 target)

```bash
# Bootstrap (curl | bash) — the user entry point
curl -fsSL https://raw.githubusercontent.com/schwadb/SurviveV1/main/install/bootstrap.sh | bash

# Run wizard directly (after repo is cloned)
sudo bash install/wizard.sh

# bootstrap.sh env-var overrides:
#   SURVIVE_REPO    — git clone URL     (default: github.com/schwadb/SurviveV1.git)
#   SURVIVE_BRANCH  — branch/tag        (default: main)
#   SURVIVE_DIR     — local clone path  (default: ~/SurviveV1)
```

`install/bootstrap.sh` checks system requirements, installs git, clones the repo, and hands off to `install/wizard.sh`. The wizard handles drive detection/formatting, hostname, map region, writes `config/survive.conf`, then calls `setup/install.sh`.

The `/install-pi` skill (`.claude/skills/install-pi/SKILL.md`) contains the full end-to-end install guide — OS flashing through verification and troubleshooting. Use it when a user asks how to install SurviveV1 on a Pi.

### Content and AI

```bash
bash download/download_all.sh          # download all content (takes days)
bash ai/setup_ollama.sh                # install Ollama, pull RAM-appropriate models
bash ai/setup_ollama.sh tier           # which base model this machine gets (and its alternate)
bash ai/setup_ollama.sh check          # which INSTALLED models fit this machine's memory
bash ai/setup_ollama.sh budget         # MB Ollama may use here (= MemoryMax in ollama.service)
bash ai/setup_ollama.sh pull-alt       # fetch the other family's model for this RAM tier
bash ai/setup_ollama.sh bench          # tok/s of every installed model on THIS hardware
bash ai/query.sh "How do I purify water?"   # CLI query
bash ai/query.sh --model phi3:mini "..."    # explicit model
bash ai/query.sh --interactive              # open chat session
```

### Services

```bash
bash scripts/update.sh           # UPDATE AN INSTALLED PI: pull, deploy to /opt/survive, regenerate units, restart, verify
bash scripts/doctor.sh           # read-only health report: what is wrong + the command that fixes it
bash scripts/start_services.sh   # start all services, health-checks dashboard
bash scripts/stop_services.sh    # stop all
bash scripts/status.sh           # show running/stopped state
bash scripts/update_content.sh   # re-run download scripts for newer versions
bash scripts/update_content.sh --scheduled   # what the nightly timer runs (quiet when offline)
bash scripts/rescan_library.sh   # register ZIMs copied onto the drive by hand
bash scripts/download_zim.sh <kiwix-url>     # one catalog item (dashboard uses this)
bash download/comms.sh           # Meshtastic web client + repeater folder
bash download/kolibri_content.sh # Kolibri: Khan Academy, CK-12, PhET (~75 GB)
bash download/maps.sh --region us            # tiles + fonts + satellite overlay + national park PDFs
```

---

## Architecture

### Web server (`web/`)

Flask app split into an app factory plus feature blueprints. URL paths are unchanged from the old single-file layout; only endpoint names carry a blueprint prefix (`url_for("notes.note_view")`, `url_for("core.index")`). Templates use literal paths, not `url_for`.

| File | Owns |
|------|------|
| `server.py` | Builds `app`: config, per-route body limits, CSRF + limiter `init_app`, `_inject_globals()`, security headers, error pages, blueprint registration, starts the index refresher. gunicorn target is still `server:app`. |
| `settings.py` | Everything read from the environment at startup: `STORAGE_PATH`, `REPO_DIR`, timeouts, `OLLAMA_BASE`, `ADMIN_PASSWORD_FILE`, captive-portal hosts. (Named `settings`, not `config`, so it never collides with the repo's `config/` directory on `sys.path`.) |
| `extensions.py` | The `csrf` and `limiter` instances, created app-less so blueprints can decorate with them. |
| `common.py` | `_TTLCache` (`get` blocks, `peek` never does), `_safe_walk`, admin auth (`is_admin`, `_admin_required`), `_require_json`, the storage scan (`get_content_stats`, `get_recent_downloads`), service probes (`check_all_services`), connectivity, `ollama_memory_budget_mb`, and the detached-job helpers (`_launch_detached`, `_read_job_state`). |
| `search_index.py` | Read side of the SQLite indexes (`.search_index.db`, `.content_index.db`, `.drug_index.db`), the FTS filename-index builder + refresher thread, and the Kiwix full-text search wrapper. |
| `constants.py` | Ports, `SERVICES`, `CATEGORIES`, `DOWNLOAD_CATEGORIES` — **never hardcode ports**. |
| `textutils.py` | Pure helpers: Markdown subset, pins/GPX/GeoJSON, Kiwix catalog XML, repeater CSV. |
| `blueprints/core.py` | `/`, `/category`, `/files`, `/serve`, `/apps`, `/search`, `/health`, captive-portal probes. |
| `blueprints/ai.py` | `/ai`, `/api/ai/chat` — RAG retrieval + streaming Ollama proxy. |
| `blueprints/maps.py` | `/maps`, `/api/map/*` — pins DB, PMTiles asset discovery, relaxed CSP. |
| `blueprints/content.py` | `/content`, `/api/content/*` — Kiwix catalog proxy, ZIM downloads, rescan. |
| `blueprints/notes.py` | `/notes/*`, `/shared/*` — Markdown notebook and file drop box. |
| `blueprints/comms.py` | `/comms/*` — Morse page, mesh clients, repeater CSVs. |
| `blueprints/drugs.py` | `/drugs/*`, `/api/drugs/*` — disclaimer-gated drug reference. |
| `blueprints/system.py` | `/login`, `/logout`, `/status`, `/api/status`, `/api/downloads`, `/api/update/*`, `/api/service/*/restart`, `/api/system`, `/api/connectivity`. |

Adding a feature: create `blueprints/<name>.py` with `bp = Blueprint("<name>", __name__)`, import shared helpers from `common`/`settings`/`search_index`, and add `bp` to `ALL_BLUEPRINTS` in `blueprints/__init__.py`. Module-level paths (`STORAGE_PATH / "x"`) are fine — tests monkeypatch them per module.

Key patterns:

- **Path traversal guard:** both `/serve/<path>` and `/files?path=` use `Path.resolve().relative_to(storage_root)`. Symlinks that escape storage are caught because `resolve()` follows them before the check.
- **`_safe_walk(root)`:** `os.walk(followlinks=False)` + hidden-dir pruning. Use this instead of `Path.rglob()` everywhere to prevent symlink loops on user-supplied storage.
- **Storage scan (never in a request):** `get_content_stats()` and `get_recent_downloads()` are two views of ONE walk over `common.CONTENT_DIRS` (`_scan_storage`, 5-minute TTL). They go through `_TTLCache.peek()`, which returns the last result immediately and refreshes in a background thread; before the first scan after a restart they return zeros / `[]` and `/api/status` reports `content_ready: false` (the Status page reloads itself once it flips). Do not reintroduce a blocking walk in a route: on a full drive it takes minutes, and the Status page polls every 15 s. `kolibri/` and `ai_models/` are deliberately not scanned. `server.py` calls `warm_storage_scan()` at import. `_TTLCache` tracks emptiness explicitly — `time.monotonic()` starts near zero at boot, so comparing against a `0.0` timestamp used to call an empty cache fresh.
- **Index readers never raise:** everything in `search_index.py` returns `None` for an absent *or unreadable* index (sqlite reports truncated/corrupt files as `DatabaseError`, which is not `OperationalError` — catching only the latter turned a damaged `.drug_index.db` into a 500 on the Drugs tab). A damaged filename index is deleted and rebuilt; `drug_index_state()` lets the Drugs page say "damaged" vs "not downloaded".
- **Nav highlight is path-based:** `base.html`'s `tab()` macro compares `request.path`, never `request.endpoint` (endpoint names changed when routes moved into blueprints and every tab silently lost its highlight).
- **Secret key creation is locked, and an unusable file is replaced:** `_configure_secret_key` takes an `flock`, re-reads, then writes a temp file and renames it into place, so two gunicorn workers booting together end up with the same key. A key file that exists but holds no key (empty, whitespace, NUL bytes after a power cut) is regenerated rather than trusted — Flask treats an empty key as none, and then only the pages that call `csrf_token()` for an anonymous visitor (`/drugs`, `/shared`) answer 500, which looks like one broken tab. The doctor checks the deployed file.
- **`/health` carries `build`:** `scripts/update.sh` writes the deployed commit to `web/.build`; the doctor compares it to the repo so a stale process serving old code is detected instead of assumed away.
- **Concurrent service checks:** `check_all_services()` uses `ThreadPoolExecutor` to probe all six backend ports in parallel. Page load cost = one `TIMEOUT_SERVICE_CHECK` period (~1 s), not N × 1 s.
- **Rate limiting:** Flask-Limiter at 120/min default, 30/min on `/search`, 5/min on `/api/ai/chat`.
- **CSRF:** Flask-WTF `CSRFProtect` on HTML form POSTs; `/api/ai/chat` is `@csrf.exempt` but enforces `Content-Type: application/json` (browsers cannot send that cross-origin without a CORS preflight).
- **AI RAG + streaming:** `ai_chat()` first calls `_retrieve_context()` (Kiwix full-text search → article excerpts) and injects them into the system prompt via `_build_rag_prompt()`. The Ollama completion is streamed to the client as newline-delimited JSON (`{"sources":...}`, then `{"delta":...}`, then `{"done":...}`). Pre-stream errors keep real HTTP status codes; mid-stream failures become an `{"error":...}` line. Requires gunicorn `--threads` (a stream holds a worker) and nginx `proxy_buffering off` on `/api/ai/chat`. The payload always carries `"think": settings.AI_THINK` (default `false`): Ollama turns thinking ON for Gemma 4 / Qwen 3.5 when the field is omitted, and since only `message.content` is forwarded, hidden reasoning would just be minutes of blank screen on a Pi. `false` is accepted by models that cannot think (verified on real Ollama 0.40 for Llama 3.2, Qwen 3.5 and Gemma 4). `ai/query.sh` passes `--think=false` when the installed `ollama` knows the flag; `setup_ollama.sh` talks to the HTTP API instead of `ollama run`, which blocks reading stdin whenever it is not a terminal. `/ai` marks installed models too large for this machine (`_model_fit_notes`) and lists them last; a load failure is translated by `_ollama_error_message` ("could not be loaded — needs more memory") rather than shown as a bare HTTP 500, including when Ollama reports it as an `{"error"}` line mid-stream.
- **Search index:** `/search` queries a SQLite **FTS5** filename index (`$STORAGE/.search_index.db`) built by a background thread (`search_index._index_refresher`, 6 h cadence, on-demand rebuild via `_trigger_index_build`). Falls back to `_search_walk()` until the index exists. Download scripts `rm` the DB on completion to force a rebuild. A second `/search` section shows in-article Kiwix hits via `_kiwix_search()`.
- **Download progress:** `/api/downloads` (`_compute_download_status`) reports four states, and each means one thing: `complete` = the category is in `.download_progress` (written only by `download_all.sh`'s `run_category` on exit 0, so running a category's own script never marks it — `download_all.sh --only <id>` does); `in_progress` = its script has a live process (`_running_download_scripts` reads `/proc`); `partial` ("NOT CONFIRMED") = files on the drive, nothing running, never confirmed; `pending` = nothing there. It used to say "in progress" for any category that merely had files, which read as a download that never ends. Kolibri is not in the storage scan, so it has `size_gb: null` and is probed with one `scandir` (`"probe"` in `DOWNLOAD_CATEGORIES`) instead of showing a false 0 GB. `failed` counts distinct lines in `.logs/failed_downloads.log` and `zim/.failed_downloads.log`: most scripts carry on past a dead link and still exit 0, so a COMPLETE category can be missing items. `active_log` ignores the failure log and anything untouched for 15 minutes. Category ids in `constants.DOWNLOAD_CATEGORIES` **must** match the `run_category` names and each `"script"` must be the file that category runs (`test_download_categories_match_the_orchestrator` checks both). A download script that could not fetch everything must exit non-zero (`drug_reference.sh` does when a partition is missing or the index build fails), or the category is marked complete over a hole.
- **Kolibri courses (`download/kolibri_content.sh`):** imports CK-12, PhET and Khan Academy's Kolibri channel with `kolibri manage importchannel|importcontent network <id>`. **Khan Academy is stored once.** It exists as a Kolibri channel (~64 GB) and as a ZIM (171 GB — it never fit beside the rest on a 1 TB drive). `kolibri_content.sh` imports the channel unless a `khanacademy_en_*.zim` is already on the drive; `kiwix_content.sh` (`dl_khan`) fetches the ZIM only when Kolibri will not carry it — `khan_via_kolibri`: the channel is in `kolibri/db.sqlite3` with a non-NULL `total_resource_count` (NULL = `importchannel` ran but the lessons were never imported), or Kolibri is installed and `CONTENT_KOLIBRI=Y`. `KOLIBRI_KHAN` = `auto`/`Y`/`N` in `survive.conf`; `kiwix_content.sh --only khan` forces the ZIM. Never predict which copy a given drive has from sizes — the field Pi had neither (its 457 GB of ZIMs were Wikipedia 115 + Stack Overflow 75 + Gutenberg **211** + small ones), and the first run of the repaired script imported 64 GB the user had been told would be skipped. Channel ids must be real: check each with `curl https://studio.learningequality.org/api/public/v1/channels/lookup/<id>` (404 = does not exist; the response's `published_size` drives the free-space check). The script shipped with eleven ids of which ten were invented, discarded stderr, and called an undefined `warn` on the first failure, so it imported nothing and said nothing. Verified on Kolibri 0.19: imports work while the service is running and the server lists the new channel without a restart — the script must never `kolibri start`/`stop` (a `stop` takes the Education tab down, and `Restart=on-failure` does not bring it back). It runs Kolibri as the owner of `kolibri/` when invoked with sudo. `tests/test_course_downloads.py` drives it with a stub `kolibri` and a Studio API served from `file://`, and checks every `download/*.sh` defines the log helpers it calls (shellcheck does not).
- **ZIM downloads (`download/kiwix_content.sh`):** `download_zim` is a wrapper that never returns non-zero; the work is in `_download_zim`. The script runs under `set -e`, and a bare call that returned 1 used to end the run at the first title that could not be fetched: everything listed after it was never attempted, `register_zims` never ran, and the failure summary + `exit 2` at the end of `main()` was unreachable. Failures go to `zim/.failed_downloads.log` (truncated at the start of each run); a non-empty log is the exit status. `download_all.sh` collects categories whose script failed and ends with "NOT everything was downloaded" + exit 1 — it used to print "Download Complete — All selected content downloaded" straight after "kiwix download failed". `tests/test_zim_download.py` runs both against stand-ins for curl/aria2c/wget. Config files win over the environment in every script (`source "$_CONF"`), so tests pass settings through a file named by `SURVIVE_CONF`, never env vars the shipped `survive.conf.example` also sets.
- **App depot (`download/app_depot.sh`):** counts failures of the current run (`FAILED`) and exits 1 on any — the shared `failed_downloads.log` only grows, so testing it for non-emptiness reported "Some apps failed" forever. VLC comes from `download.videolan.org/pub/videolan/vlc/last/win64/`; `get.videolan.org` answers a browser User-Agent with an HTML page, which the `MZ` check then discards.
- **One-click update:** `POST /api/update/start` launches `scripts/update_content.sh` detached (`start_new_session`); state is reconstructed from disk (`.logs/update_content.{log,pid}` + an `UPDATE_FINISHED exit=N` marker the bash wrapper appends) because gunicorn workers don't share memory. `GET /api/update/status` polls it; button UI lives in `status.html`. The refresh is gap-fill only — `download_zim` skips any title already owned (any build, any path) and enforces a 10 GB free-space margin; ZIM build upgrades stay manual (`kiwix_content.sh --update`). The same log/marker convention is reused by `_launch_detached()`/`_read_job_state()` for ZIM downloads (`ZIMDL_FINISHED`) and library rescans (`RESCAN_FINISHED`).
- **Nightly auto-update:** `systemd/survive-content-update.timer` runs `update_content.sh --scheduled` (skips when offline or when a manual update is running, caps bandwidth with `SURVIVE_AUTO_UPDATE_RATE_LIMIT`). `GET/POST /api/update/schedule` reads the timer with `systemctl show` and flips it with the two exact `enable/disable --now` commands allowlisted by `scripts/install_sudoers.sh`. `generate_services.sh` rewrites `OnCalendar` from `SURVIVE_AUTO_UPDATE_TIME` and exports `SURVIVE_REPO_DIR` so the installed dashboard (a copy under `/opt/survive`) can find the scripts in the clone.
- **Maps page (`/maps`):** MapLibre + the PMTiles JS protocol read `maps/pmtiles/*.pmtiles` straight through `/serve/` with HTTP range requests, so no tile server is involved. Basemap style comes from the vendored `@protomaps/basemaps` (`web/static/vendor/`), glyphs/sprites from `maps/fonts` and `maps/sprites` (fetched by `maps.sh dl_map_assets`); text/icon layers are dropped when those are missing. Pins live in SQLite at `$STORAGE/.map_pins.db` via `/api/map/pins` (open to the LAN, JSON-only CSRF defence); GPX/GeoJSON conversion is in `web/textutils.py`. The route sets a relaxed CSP (`blob:` workers) and `Permissions-Policy: geolocation=(self)` — the site-wide headers use `setdefault`, so per-route values win.
- **Library manager (`/content`):** `/api/content/catalog` proxies `library.kiwix.org/catalog/v2` (15-min cache, parsed by `textutils.parse_kiwix_catalog`) and marks entries installed by matching `zim_name_prefix()` against files on disk. Admin `POST /api/content/download` validates the host (`download.kiwix.org` only) and free space, then runs `scripts/download_zim.sh` detached (max 2 jobs). `scripts/rescan_library.sh` rebuilds `.kiwix_library.xml` from scratch (so deleted files drop out), clears the search index and restarts kiwix.
- **Notes & shared files:** notes are `$STORAGE/notes/<slug>.md`, rendered by `textutils.render_markdown()` — a deliberately small subset that HTML-escapes everything first and only allows http(s)/relative links. Writes are open to the LAN (CSRF form), deletes are admin-only; `/search` includes a notes section. `/shared/upload` streams multipart files into `$STORAGE/shared/`. Per-route body limits (`_BODY_LIMITS`, via a `Request` subclass) lift the 64 KB global cap only for uploads, note saves and pin imports.
- **Comms (`/comms`):** Morse tool is pure client-side JS; Meshtastic web client is a static build fetched by `download/comms.sh` and served by `survive-meshtastic.service` (python `http.server` on 8084 — the build uses absolute asset paths so it needs its own origin). MeshCore's web client is the same idea on 8085 (`survive-meshcore.service`): a Flutter build fetched from the author's file server, with `useLocalCanvasKit` patched into `flutter_bootstrap.js` so it stops loading CanvasKit from Google's CDN; its Android/Windows apps go into the app depot. Repeater lists are user-imported CSVs under `comms/repeaters/` (RepeaterBook's terms forbid bundling their data), parsed by `textutils.parse_repeater_csv`.

Environment variables the server reads at startup (all have defaults):

| Var | Default | Effect |
|-----|---------|--------|
| `SURVIVE_STORAGE_PATH` | `/mnt/survive` | Root for all content; falls back to `repo/data` if missing |
| `PORT` | `8080` | Listen port |
| `SECRET_KEY` | auto-generated | Flask session key (persisted to `config/.secret_key`) |
| `SURVIVE_SERVICE_CHECK_TIMEOUT` | `1` | TCP probe timeout (s) |
| `SURVIVE_OLLAMA_LIST_TIMEOUT` | `2` | Ollama model-list fetch timeout (s) |
| `SURVIVE_AI_CHAT_TIMEOUT` | `300` | AI chat idle timeout between stream chunks (s); must cover a cold model load |
| `SURVIVE_AI_THINK` | `false` | Let the model reason before answering. Only worth `true` with a fast remote `SURVIVE_OLLAMA_HOST` |
| `SURVIVE_RAM_MB` | detected | Override detected RAM (containers); drives the model-fit warnings, and in `survive.conf` the tier choice and Ollama's `MemoryMax` |
| `SURVIVE_ADMIN_PASSWORD_FILE` | `<web>/../config/.admin_password` | `generate_services.sh` points it at the clone's `config/`, where `scripts/set_admin_password.py` writes |
| `SURVIVE_REPO_DIR` | `web/..` | Where the scripts live (set by `generate_services.sh` for the `/opt/survive` copy) |
| `SURVIVE_AUTO_UPDATE_TIME` | `02:30` | Shown on the Status page; the timer itself is generated from `survive.conf` |
| `MAP_REGION` | `""` | Shown in the maps page's setup hint |

### Configuration (`config/survive.conf`)

Bash-sourced by every shell script. Standard pattern at the top of each script:

```bash
_CONF="$REPO_DIR/config/survive.conf"
if [[ ! -f "$_CONF" ]]; then echo "[WARN] Config not found at $_CONF -- using defaults" >&2
else source "$_CONF"; fi
```

`SURVIVE_STORAGE_PATH` in this file drives every script's path resolution. `SURVIVE_AI_MODEL` sets the default Ollama model name (default: `survive`, the custom Modelfile-derived model).

### Storage layout

All content under `$SURVIVE_STORAGE_PATH` (`/mnt/survive` by default):

```
/mnt/survive/
├── zim/                  # Kiwix ZIM archives (Wikipedia, Stack Exchange, etc.)
├── videos/<category>/    # yt-dlp downloads
├── books/<category>/     # EPUB files
├── pdfs/<category>/      # PDF files
├── maps/                 # Martin tile server files + martin_config.yaml
├── ai_models/ollama/     # Ollama model blobs (OLLAMA_MODELS env var)
├── kolibri/              # Kolibri app data (KOLIBRI_HOME env var)
├── notes/                # Shared Markdown notes (dashboard /notes)
├── shared/               # Personal file drop box (dashboard /shared)
├── comms/                # meshtastic-web/ static client, repeaters/*.csv
├── .map_pins.db          # Saved map pins (SQLite)
├── .kiwix_library.xml    # Kiwix library index (auto-generated)
└── .logs/                # Per-script download logs and yt-dlp archives
```

### AI model (`ai/Modelfile.survival`)

Defines the `survive` Ollama model: a large survival-domain system prompt on top of a base model. The `FROM gemma4:e2b` line in the file is only a default — `ai/setup_ollama.sh` rewrites it at build time to the base chosen for the machine. `num_ctx 4096` keeps the KV cache small enough for every tier.

**Memory decides everything.** Ollama 0.40 loads a model's weights *and* its bundled vision encoder into ordinary (non-reclaimable) process memory: a model either fits in RAM or its runner is killed while loading. The numbers below are measured resident sizes at `num_ctx 4096` on real Ollama — they are larger than the download, and 2–3× the guesses this file used to contain (gemma4:e2b is 5.1 GB resident, not "~1.5 GB"; it never fit a 4 GB Pi).

| RAM | Ollama's budget | Base (`models_for_ram`) | Needs | Alternate | Needs |
|-----|-----------------|------|-------|-----------|-------|
| < 3 GB | ~1.4 GB | `gemma3:1b` | 1.2 GB | `llama3.2:1b` | 1.9 GB |
| 3–6 GB (4 GB Pi) | ~2.8–3.0 GB | `qwen3.5:2b-q4_K_M` | 2.5 GB | `gemma3:1b` | 1.2 GB |
| 6–14 GB (8 GB Pi) | ~5.9 GB | `qwen3.5:4b` | 4.1 GB | `gemma4:e2b` | 5.1 GB |
| ≥ 14 GB (16 GB Pi) | ~12.8 GB | `qwen3.5:9b` | 6.7 GB | `gemma4:12b` | 9.8 GB |
| always | | `llama3.2:1b` | 1.9 GB | fast fallback | |

Other measured sizes (for pins): `qwen3.5:0.8b` 2.2 GB, `llama3.2:3b` 2.8 GB, `qwen3.5:2b` (Q8) 3.5 GB, `gemma4:e4b` 7.3 GB.

- **Budget** = RAM − reserve for the OS, dashboard, Kiwix, Kolibri and Jellyfin (512 MB / 1 GB / 2 GB / 3 GB by tier). One rule, two implementations kept in sync by `tests/test_ai_models.py`: `ollama_budget_mb()` in `ai/setup_ollama.sh` and `ollama_memory_budget_mb()` in `web/common.py`.
- **`systemd/ollama.service`** ships `MemoryMax=infinity`; `generate_services.sh` replaces it with the budget. It used to be a fixed `MemoryHigh=3G` / `MemoryMax=3500M` "for the 4 GB Pi", which killed every tier model on 8 and 16 GB boards (reproduced: under 3500 MB only `llama3.2:1b` loads). Never add a fixed cap back, and never `MemoryHigh` — a model over a soft limit is throttled into uselessness instead of failing clearly.
- **Adding or changing a tier model:** measure it first (`ollama run`, then `RssAnon` of the `llama-server` process), add it to `model_need_mb()`, and keep `NEEDS` in the test in step — `test_tier_models_fit_the_memory_ceiling` fails if any tier's base, alternate or the fallback exceeds that tier's budget minus 256 MB.
- **Quality rationale:** on Artificial Analysis (non-reasoning) Qwen 3.5 4B/9B beat the Gemma 4 model that fits the same tier on knowledge questions. **No Pi 5 speed measurements exist for most of these** — don't quote tok/s; `bash ai/setup_ollama.sh bench` measures the installed models on the actual board (it unloads each model after timing it and skips any that cannot fit).

`select_base_model()` returns `SURVIVE_AI_BASE_MODEL` from `survive.conf` when set (validated, since it is spliced into the `FROM` line; `warn_if_too_big` shouts if it cannot fit), else the tier's base; `pull_models` pulls exactly that model plus the fallback. `pull-alt` fetches the tier's alternate; `check` lists installed models against the budget; the read-only `tier [ram_mb]` and `budget [ram_mb]` subcommands print the choice and are what the tests exercise. The tier labels shown by `install/wizard.sh` are plain strings — keep them in sync with `models_for_ram`.

### Updating and diagnosing an installed Pi

The dashboard runs from a **copy** at `/opt/survive/web`, under systemd units generated from `systemd/*.service` — so `git pull` alone changes nothing that is running. `scripts/update.sh` is the only supported update path: pull → rsync `web/` to `/opt/survive/web` (+ `.build`) → pip → `generate_services.sh` → restart dashboard and Ollama, start any enabled-but-down unit → `setup_ollama.sh setup` → `doctor.sh`. `setup/install.sh` is for first installs only (it upgrades system packages and reruns vendor installers); its `install_services()` now delegates to `generate_services.sh` so there is one code path for unit files. `scripts/doctor.sh` is read-only and safe to run any time; when adding a failure mode you have seen in the field, add a check there with the fixing command.

**Read-only storage** is the failure that looks like "everything broke at once": Linux remounts the drive read-only after a disk error, reads keep working, and every write fails (`ollama pull` downloads all layers and then dies on the manifest; notes/pins will not save; Kolibri and Jellyfin cannot start). `scripts/lib_storage.sh` holds the one detection rule (`mount_opts_readonly`: the `ro` option **or `emergency_ro`**, never ext4's `errors=remount-ro` policy string). `emergency_ro` is what a 6.14+ kernel shows after an ext4 error — observed on a real Pi as `rw,noatime,emergency_ro` — and in that state the options still begin with `rw` and **`access(2)`, `test -w` and `os.access` all still report writable**, so never detect read-only with those alone: read the mount options (`common._mount_is_readonly` parses both option fields of `/proc/self/mountinfo`) or attempt a real write (`dir_accepts_writes`). The doctor also counts `I/O error, dev <disk>` kernel lines and the distinct sectors — repeats on the same sectors mean an unreadable area on the drive, which no script can repair; `setup_ollama.sh` refuses to download onto an unwritable models dir, `update.sh` warns up front and skips the AI step, the doctor reports it with the kernel-log reason, and the dashboard shows a red banner (`common.storage_is_readonly`, also `storage.read_only` in `/api/status`). The repair procedure is in `docs/TROUBLESHOOTING.md`. A reboot repairs nothing and does not power-cycle a USB enclosure; it is safe only because the wizard's fstab line has `nofail` (without it, a failed boot-time fsck drops a headless Pi into emergency mode, off the network).

**A drive that goes silent is a different failure from bad sectors**, and the field case behind this was an NVMe SSD in an open push-in USB dock: the dock's bridge kept answering while the SSD behind it lost contact (`timing out command`, `Unit Not Ready`, `detected capacity change ... to 0`, every read failing including sector 0), SMART on the SSD was clean, and re-seating it fixed it. `kernel_log_shows_disk_offline` in `lib_storage.sh` recognises that pattern; the doctor then blames the dock/cable/power instead of saying the drive "has unreadable areas", and downgrades a silent-drive episode that ended more than 30 minutes ago on a now-writable drive to a note (the kernel log keeps the lines until reboot, and a permanent false FAIL teaches people to ignore the report). Bad-sector errors are never downgraded: they only appear when the sector is read, so quiet proves nothing. It also notes a storage drive negotiated at USB 2 (`disk_usb_speed` = 480): on that Pi the cause was a USB-C-to-A adapter that carries USB 3 in one plug orientation only. `e2fsck`'s "try an alternate superblock" advice is wrong while the drive is silent.

### Systemd (`systemd/*.service`)

Units that a distro package owns are **never replaced**: put a drop-in in `systemd/<unit>.service.d/*.conf` and `generate_services.sh` installs it beside the package's unit (only when that unit exists). Jellyfin is the case in point — its package unit loads `/etc/default/jellyfin` (web dir, data dir, ffmpeg); a full replacement that ran a bare `/usr/bin/jellyfin` made it exit at once when the package moved its web files, and pointed it away from the existing library. `generate_services.sh` removes that old replacement (it carries the marker `SurviveV1 override`) and re-enables the unit.

Production deployment runs gunicorn under `User=pi` at `/opt/survive`. Path `/opt/survive/web` with venv at `/opt/survive/venv`. `ExecStartPost` polls `/health` to confirm readiness before systemd marks the unit active. Use `scripts/generate_services.sh` to rewrite the service files after changing `SURVIVE_STORAGE_PATH`.

### Templates (`web/templates/`)

All templates extend `base.html` and link with literal paths (`/notes`, `/api/...`), never `url_for`, so moving a route between blueprints needs no template change. The nav bar in `base.html` uses `PORT_KIWIX`, `PORT_KOLIBRI`, etc. injected by `_inject_globals()`. A sticky amber banner is shown automatically when `storage_mounted` is `False` (injected alongside the port constants).

### CI (`.github/workflows/test.yml`)

Three jobs: `shellcheck` (all `*.sh`), `python` (pylint on `web/*.py` + `web/blueprints/*.py` + `scripts/*.py`, pytest in `tests/`, smoke tests), `validate-configs` (nginx + YAML). ShellCheck excludes `SC1090`/`SC1091` — dynamic `source "$_CONF"` is intentional. Pylint threshold is 7.0 with docstring and naming rules disabled.
