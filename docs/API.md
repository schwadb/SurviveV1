# SurviveV1 Dashboard API

Base URL: `http://survive.local:8080`

All endpoints return JSON unless otherwise noted. No authentication required (local network only).

---

## GET /api/status

Returns system-wide status: storage usage, running services, content inventory.

```bash
curl http://localhost:8080/api/status
```

**Response:**
```json
{
  "storage": {
    "total_gb": 931.5,
    "used_gb": 423.1,
    "free_gb": 508.4,
    "percent": 45.4
  },
  "services": {
    "kiwix":   { "running": true,  "port": 8081 },
    "kolibri": { "running": true,  "port": 8082 },
    "calibre": { "running": false, "port": 8083 },
    "jellyfin":{ "running": true,  "port": 8096 },
    "maps":    { "running": true,  "port": 3000  },
    "ai":      { "running": true,  "port": 11434 }
  },
  "content": {
    "zim":    { "count": 12, "size_gb": 182.4, "exists": true },
    "videos": { "count": 2341, "size_gb": 148.2, "exists": true },
    "books":  { "count": 890, "size_gb": 18.4, "exists": true },
    "pdfs":   { "count": 234, "size_gb": 4.1, "exists": true },
    "maps":   { "count": 3, "size_gb": 72.1, "exists": true }
  },
  "timestamp": "2025-04-01T14:32:01.123456"
}
```

---

## GET /api/recent

Returns the 20 most recently modified content files.

```bash
curl http://localhost:8080/api/recent
```

**Response:**
```json
[
  {
    "name": "wikipedia_en_all_maxi_2024-01.zim",
    "path": "zim/wikipedia/wikipedia_en_all_maxi_2024-01.zim",
    "size_mb": 98304.0,
    "modified": "2025-03-28T09:12:44"
  }
]
```

---

## POST /api/ai/chat

Sends a message to the local Ollama AI assistant. The question first full-text
searches the local Kiwix library; the top article excerpts are injected into
the model's system prompt (retrieval-augmented generation) and returned as a
`sources` list. The completion is **streamed** as newline-delimited JSON
(`Content-Type: application/x-ndjson`).

```bash
curl -N -X POST http://localhost:8080/api/ai/chat \
  -H "Content-Type: application/json" \
  -d '{"message": "How do I purify water?", "model": "survive"}'
```

**Request body:**
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `message` | string | yes | User's question (truncated to 4096 chars) |
| `model` | string | no | Ollama model name (default: `survive`) |
| `history` | array | no | Prior turns `[{"role": "user"\|"assistant", "content": "..."}]` for multi-turn context. Only `user`/`assistant` roles are accepted (400 otherwise); the server keeps at most the last 8 turns / ~3000 chars. |

**Response (success) — one JSON object per line, in order:**
```
{"sources": [{"title": "Water purification", "url": "http://survive.local:8081/viewer#..."}]}
{"delta": "To purify "}
{"delta": "water, boil it..."}
{"done": true, "model": "survive"}
```
- `sources` is always the first line (may be an empty array if nothing matched).
- `delta` lines carry incremental token text; concatenate them for the answer.
- A mid-stream failure is emitted as a `{"error": "..."}` line.

**Pre-stream errors** keep real HTTP status codes with a JSON body (the stream
has not started yet):
| Status | Cause |
|--------|-------|
| 400 | Missing `message` |
| 415 | `Content-Type` is not `application/json` |
| 429 | Rate limit (5/min) exceeded |
| 502 | Ollama unreachable |

```json
{"error": "AI service unavailable"}
```

> Note: with streaming, `SURVIVE_AI_CHAT_TIMEOUT` is an *idle* timeout between
> chunks, not a cap on total answer length — long answers are no longer truncated.

---

## GET /api/downloads

Per-category content-download state, assembled from `.download_progress`,
content sizes, the process list and the download logs.

```bash
curl http://localhost:8080/api/downloads
```

**Response:**
```json
{
  "categories": [
    {"id": "kiwix", "name": "Wikipedia, Gutenberg & ZIM", "budget_gb": 600,
     "size_gb": 456.7, "measured": true, "has_content": true,
     "status": "partial"},
    {"id": "kolibri", "name": "Education: Khan Academy, CK-12, PhET", "budget_gb": 80,
     "size_gb": null, "measured": false, "has_content": false,
     "status": "pending"}
  ],
  "active_log": null,
  "failed": {"count": 413, "last": "2026-08-22",
             "files": ["/mnt/survive/.logs/failed_downloads.log"]},
  "complete": 5,
  "total": 10
}
```

`status` is one of:

| Value | Meaning | Label on the Status page |
|-------|---------|--------------------------|
| `complete` | The category finished a `download_all.sh` run with exit 0 (recorded in `.download_progress`). | COMPLETE |
| `in_progress` | Not complete, and its download script has a live process right now. | DOWNLOADING |
| `partial` | Files are on the drive, nothing is running, and it has never been confirmed complete — e.g. it was fetched with its own script, or its last run ended with an error. `bash download/download_all.sh --only <id>` finishes or confirms it. | NOT CONFIRMED |
| `pending` | Nothing there. | NOT DOWNLOADED |

- `size_gb` is `null` and `measured` is `false` for a category whose folder
  the storage scan skips (Kolibri); `has_content` then comes from a cheap
  look at one folder.
- `budget_gb` is a rough size estimate, not a target.
- `active_log` is the last line of a download log written in the last
  15 minutes, or `null`. `failed_downloads.log` is never shown as activity.
- `failed.count` is the number of distinct items the download scripts logged
  as failed (dead links, mostly). A `complete` category can still lack them.

---

## GET /api/system

Machine health (cached 5 s): CPU temperature, Pi firmware throttle state
(current + since-boot sticky bits), RAM/swap via MemAvailable, load average,
uptime. All fields degrade to zeros/False on non-Pi hardware.

```bash
curl http://localhost:8080/api/system
```

**Response:**
```json
{
  "temperature_c": 52.1,
  "throttle": {"undervoltage": false, "capped": false, "throttled": false,
               "soft_temp_limit": false, "occurred_since_boot": false, "raw": "0x0"},
  "memory": {"total_mb": 16384, "available_mb": 12100, "used_percent": 26.1,
             "swap_total_mb": 512, "swap_used_percent": 0.0},
  "load": {"avg_1m": 0.42, "avg_5m": 0.31, "avg_15m": 0.25, "cores": 4},
  "uptime_days": 3.2
}
```

---

## GET /api/connectivity

Server-side internet reachability check (the Pi's own connectivity, cached 30 s).

```bash
curl http://localhost:8080/api/connectivity
```

**Response:** `{"online": true}`

---

## POST /api/update/start

Launch a background "safe refresh" of all local content
(`scripts/update_content.sh`): new videos, books, PDFs, newly-added or
missing Kiwix ZIMs, and AI model updates. Existing large ZIM builds are
never replaced. Requires `Content-Type: application/json` (415 otherwise);
409 if an update is already running; 503 if the Pi is offline.
Rate-limited to 3/min.

```bash
curl -X POST http://localhost:8080/api/update/start \
  -H "Content-Type: application/json" -d '{}'
```

**Response:** `202 {"started": true, "pid": 12345}`

---

## GET /api/update/status

State of the current/last update run, reconstructed from on-disk artifacts
(log + pid file), so it survives dashboard restarts.

```bash
curl http://localhost:8080/api/update/status
```

**Response:**

```json
{
  "running": false,
  "started": "2026-08-17T10:00:00",
  "exit_code": 0,
  "log_tail": ["[UPDATE] Content update complete"]
}
```

`exit_code` is `null` while running or before any run; the log lives at
`$STORAGE/.logs/update_content.log`.

---

## GET /search

Search for files by name. Returns HTML page.

```
GET /search?q=water+purification
```

| Parameter | Description |
|-----------|-------------|
| `q` | Search query (2–200 characters) |

Returns HTML with matching files from `/mnt/survive`.

---

## GET /serve/&lt;path&gt;

Serve a file from storage directly.

```bash
curl http://localhost:8080/serve/pdfs/military_manuals/FM21-76_Army_Survival_Manual.pdf \
  -o FM21-76.pdf
```

- Path is relative to `SURVIVE_STORAGE_PATH`
- Path traversal is blocked (403 if path escapes storage root)
- Returns 404 if file not found

---

## GET /category/&lt;id&gt;

Returns an HTML page listing all files in a content category.

Available category IDs: `medical`, `food`, `shelter`, `energy`, `skills`, `communication`, `security`, `maps`, `reference`, `videos`, and more — see the `CATEGORIES` list in `web/constants.py`.

---

## GET /files

Browse the file system interactively.

```
GET /files?path=pdfs/military_manuals
```

| Parameter | Description |
|-----------|-------------|
| `path` | Relative path within storage (optional, default: root) |

Returns HTML directory listing.

---

## GET /api/update/schedule

Nightly auto-update timer state. `available` is false until `generate_services.sh` has
installed the timer. `next_run`/`last_run` are systemd's human-readable timestamps.

```json
{"available": true, "enabled": true, "active": true, "next_run": "Sat 2026-10-11 02:30:00 PDT",
 "last_run": null, "time": "02:30", "rate_limit_kbps": 2048}
```

## POST /api/update/schedule

Admin only, JSON body `{"enabled": true|false}`. Runs the allowlisted
`systemctl enable|disable --now survive-content-update.timer` and returns the same
shape as the GET. 500 with a `manual` command when the sudoers rule is missing.

## Maps and pins

| Endpoint | Method | Notes |
|----------|--------|-------|
| `/maps` | GET | Map page. Sets a per-route CSP (`blob:` workers) and `Permissions-Policy: geolocation=(self)`. |
| `/api/map/assets` | GET | `{basemaps:[{name,file,url,size_mb}], overlays:[...], fonts_ok, sprites_ok, park_maps}` |
| `/api/map/pins` | GET | `{pins:[{id,name,lat,lon,icon,color,notes,hidden,created,updated}]}` |
| `/api/map/pins` | POST | JSON pin → 201 with the stored row. Open to the LAN; 60/min. `icon` must be one of `pin water fuel medical camp cache home food danger radio tools people`. |
| `/api/map/pins/<id>` | PUT / DELETE | JSON body (partial update allowed). 404 when missing. |
| `/api/map/pins/export?format=gpx\|geojson` | GET | File download of every pin. |
| `/api/map/pins/import` | POST | `{"text": "<gpx or geojson>"}` (4 MB max) → `{imported, pins}`. |

## Library manager

| Endpoint | Method | Notes |
|----------|--------|-------|
| `/content` | GET | Page. |
| `/api/content/catalog?lang=eng&q=&category=&start=0&count=50` | GET | Proxies `library.kiwix.org/catalog/v2/entries` (15-min cache). Each entry carries `status`: `installed`, `partial`, `downloading` or `available`. 503 when offline. |
| `/api/content/languages` | GET | `{languages:[{code,name,count}]}` |
| `/api/content/local` | GET | ZIM files on the drive with `registered` (known to Kiwix) and `partial` flags, plus `free_gb`. |
| `/api/content/jobs` | GET | Dashboard-started downloads (`zimdl_*` logs) and the rescan job, each with `running`, `exit_code`, `progress`, `log_tail`. |
| `/api/content/download` | POST | Admin, JSON `{url, name, size}`. Only `https://download.kiwix.org/...zim` (and the `lb.`/`mirror.` hosts). 507 when the file plus a 10 GB margin would not fit; 409 when two downloads already run. Starts `scripts/download_zim.sh` detached → 202. |
| `/api/content/rescan` | POST | Admin. Starts `scripts/rescan_library.sh` detached → 202. |

## Notes, shared files, comms

These are HTML pages with CSRF-protected forms rather than JSON APIs.

| Route | Method | Notes |
|-------|--------|-------|
| `/notes`, `/notes?q=` | GET | List / search. |
| `/notes/new`, `/notes/<slug>`, `/notes/<slug>?edit=1` | GET | Editor, rendered view, editor. |
| `/notes/save` | POST | Form `body` (+ `slug` to update). New notes get a slug from the first heading. 512 KB max. |
| `/notes/<slug>/delete` | POST | Admin. |
| `/shared` | GET | Listing of `$STORAGE/shared`. |
| `/shared/upload` | POST | Multipart `files` (multiple). 2 GB per request, keeps 10 GB free, filenames pass through `secure_filename`. |
| `/shared/delete` | POST | Admin, form `name`. |
| `/comms`, `/comms/morse`, `/comms/repeaters?q=&band=` | GET | Pages. Bands: `6m 2m 1.25m 70cm gmrs other`. |
| `/comms/repeaters/upload`, `/comms/repeaters/delete` | POST | Admin. CSV only (20 MB). |

## Service Ports

| Service | Port | URL |
|---------|------|-----|
| Dashboard | 8080 | http://survive.local:8080 |
| Kiwix (Wikipedia) | 8081 | http://survive.local:8081 |
| Kolibri (Khan Academy) | 8082 | http://survive.local:8082 |
| Calibre-Web (E-books) | 8083 | http://survive.local:8083 |
| Jellyfin (Videos) | 8096 | http://survive.local:8096 |
| Martin (Maps, optional) | 3000 | http://survive.local:3000 |
| Meshtastic Web | 8084 | http://survive.local:8084 |
| MeshCore Web | 8085 | http://survive.local:8085 |
| Ollama (AI) | 11434 | http://survive.local:11434 |

---

## Configuration

Timeouts and other API behaviour can be tuned via environment variables (or `config/survive.conf`):

| Variable | Default | Description |
|----------|---------|-------------|
| `SURVIVE_SERVICE_CHECK_TIMEOUT` | `1` | Seconds to wait when testing service ports |
| `SURVIVE_OLLAMA_LIST_TIMEOUT` | `2` | Seconds to wait for Ollama model list |
| `SURVIVE_AI_CHAT_TIMEOUT` | `60` | Seconds to wait for AI chat completion |
| `SURVIVE_STORAGE_PATH` | `/mnt/survive` | Root of content storage |
