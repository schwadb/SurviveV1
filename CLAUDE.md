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
bash ai/setup_ollama.sh pull-alt       # fetch the other family's model for this RAM tier
bash ai/setup_ollama.sh bench          # tok/s of every installed model on THIS hardware
bash ai/query.sh "How do I purify water?"   # CLI query
bash ai/query.sh --model phi3:mini "..."    # explicit model
bash ai/query.sh --interactive              # open chat session
```

### Services

```bash
bash scripts/start_services.sh   # start all services, health-checks dashboard
bash scripts/stop_services.sh    # stop all
bash scripts/status.sh           # show running/stopped state
bash scripts/update_content.sh   # re-run download scripts for newer versions
bash scripts/update_content.sh --scheduled   # what the nightly timer runs (quiet when offline)
bash scripts/rescan_library.sh   # register ZIMs copied onto the drive by hand
bash scripts/download_zim.sh <kiwix-url>     # one catalog item (dashboard uses this)
bash download/comms.sh           # Meshtastic web client + repeater folder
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
| `common.py` | `_TTLCache`, `_safe_walk`, admin auth (`is_admin`, `_admin_required`), `_require_json`, storage/content stats, service probes (`check_all_services`), connectivity, and the detached-job helpers (`_launch_detached`, `_read_job_state`). |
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
- **TTL caches:** `get_content_stats()` and `get_recent_downloads()` wrap expensive storage walks with a 60-second cache (`_content_stats_cache`, `_recent_cache`). Update `_CACHE_TTL` if tuning.
- **Concurrent service checks:** `check_all_services()` uses `ThreadPoolExecutor` to probe all six backend ports in parallel. Page load cost = one `TIMEOUT_SERVICE_CHECK` period (~1 s), not N × 1 s.
- **Rate limiting:** Flask-Limiter at 120/min default, 30/min on `/search`, 5/min on `/api/ai/chat`.
- **CSRF:** Flask-WTF `CSRFProtect` on HTML form POSTs; `/api/ai/chat` is `@csrf.exempt` but enforces `Content-Type: application/json` (browsers cannot send that cross-origin without a CORS preflight).
- **AI RAG + streaming:** `ai_chat()` first calls `_retrieve_context()` (Kiwix full-text search → article excerpts) and injects them into the system prompt via `_build_rag_prompt()`. The Ollama completion is streamed to the client as newline-delimited JSON (`{"sources":...}`, then `{"delta":...}`, then `{"done":...}`). Pre-stream errors keep real HTTP status codes; mid-stream failures become an `{"error":...}` line. Requires gunicorn `--threads` (a stream holds a worker) and nginx `proxy_buffering off` on `/api/ai/chat`. The payload always carries `"think": settings.AI_THINK` (default `false`): Ollama turns thinking ON for Gemma 4 / Qwen 3.5 when the field is omitted, and since only `message.content` is forwarded, hidden reasoning would just be minutes of blank screen on a Pi. `false` is accepted by models that cannot think. The CLI paths (`ai/query.sh`, `setup_ollama.sh test`) pass `--think=false` when the installed `ollama` knows the flag.
- **Search index:** `/search` queries a SQLite **FTS5** filename index (`$STORAGE/.search_index.db`) built by a background thread (`search_index._index_refresher`, 6 h cadence, on-demand rebuild via `_trigger_index_build`). Falls back to `_search_walk()` until the index exists. Download scripts `rm` the DB on completion to force a rebuild. A second `/search` section shows in-article Kiwix hits via `_kiwix_search()`.
- **Download progress:** `/api/downloads` (`_compute_download_status`) reads `.download_progress` (written by `download_all.sh`'s `run_category`), content sizes, and the `.logs` tail. Category ids in `constants.DOWNLOAD_CATEGORIES` **must** match the `run_category` names.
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

Base model by RAM (Hailo-8L is vision-only — all inference is CPU). Sizes are Ollama registry downloads, i.e. Q4 weights **plus** the ~0.7–1 GB vision encoder each tag bundles:

| RAM | Base (`models_for_ram`) | Download | Alternate | Download |
|-----|------|----------|-----------|----------|
| < 6 GB (4 GB Pi) | `gemma4:e2b` | 4.6 GB | `qwen3.5:2b` | 2.7 GB |
| 6–14 GB (8 GB Pi) | `qwen3.5:4b` | 3.3 GB | `gemma4:e4b` | 6.6 GB |
| ≥ 14 GB (16 GB Pi) | `qwen3.5:9b` | 6.6 GB | `gemma4:12b` | 8.0 GB |
| always | `llama3.2:1b` | 1.3 GB | fast fallback | |

Why: on independent benchmarks (Artificial Analysis, non-reasoning mode) Qwen 3.5 4B/9B beat the same-tier Gemma 4 on knowledge questions (GPQA 71 vs 55 at the 8 GB tier, 79 vs 66 at 16 GB) at an equal or smaller download; Gemma follows instructions somewhat better (IFBench). At the 2B size the only published Pi 5 head-to-head had Gemma 4 E2B roughly twice as fast as Qwen 3.5 2B (~5 vs ~2 tok/s) and more accurate, so the 4 GB tier stays on Gemma. **No Pi 5 speed measurements exist for the 4B/9B pairs** — don't quote tok/s for them; `bash ai/setup_ollama.sh bench` measures the installed models on the actual board.

`select_base_model()` returns `SURVIVE_AI_BASE_MODEL` from `survive.conf` when set (validated, since it is spliced into the `FROM` line), else the tier's base; `pull_models` pulls exactly that model plus the fallback. `pull-alt` fetches the tier's alternate so the two can be compared; to switch, pin it with `SURVIVE_AI_BASE_MODEL` and re-run `bash ai/setup_ollama.sh setup`. The read-only `tier [ram_mb]` subcommand prints `<base> <alternate>` and is what `tests/test_ai_models.py` exercises. The tier labels shown by `install/wizard.sh` are plain strings — keep them in sync with `models_for_ram`.

### Systemd (`systemd/*.service`)

Production deployment runs gunicorn under `User=pi` at `/opt/survive`. Path `/opt/survive/web` with venv at `/opt/survive/venv`. `ExecStartPost` polls `/health` to confirm readiness before systemd marks the unit active. Use `scripts/generate_services.sh` to rewrite the service files after changing `SURVIVE_STORAGE_PATH`.

### Templates (`web/templates/`)

All templates extend `base.html` and link with literal paths (`/notes`, `/api/...`), never `url_for`, so moving a route between blueprints needs no template change. The nav bar in `base.html` uses `PORT_KIWIX`, `PORT_KOLIBRI`, etc. injected by `_inject_globals()`. A sticky amber banner is shown automatically when `storage_mounted` is `False` (injected alongside the port constants).

### CI (`.github/workflows/test.yml`)

Three jobs: `shellcheck` (all `*.sh`), `python` (pylint on `web/*.py` + `web/blueprints/*.py` + `scripts/*.py`, pytest in `tests/`, smoke tests), `validate-configs` (nginx + YAML). ShellCheck excludes `SC1090`/`SC1091` — dynamic `source "$_CONF"` is intentional. Pylint threshold is 7.0 with docstring and naming rules disabled.
