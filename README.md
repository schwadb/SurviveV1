# SurviveV1 — Offline Survival Knowledge Repository

A self-hosted, offline-first knowledge base for post-apocalyptic or grid-down survival scenarios. Runs on a **Raspberry Pi 5 with AI Hat**, accessible via portable monitor and power bank. Up to **800 GB** of curated survival knowledge.

---

## What's Included

| Category | Sources |
|----------|---------|
| **Reference** | Full Wikipedia (EN), Wikibooks, Wikivoyage |
| **Medical** | Where There Is No Doctor, Merck Manual, first aid guides |
| **Skills** | iFixit repair guides, Stack Exchange (DIY, Cooking, Ham Radio) |
| **Education** | Khan Academy, Project Gutenberg (60k+ books), CK-12 |
| **Survival Videos** | YouTube playlists downloaded via yt-dlp |
| **Maps** | OpenStreetMap offline tiles (region-selectable) |
| **Books/PDFs** | Military manuals, homesteading, permaculture, engineering |
| **AI Assistant** | Local LLM (Ollama) with retrieval over the offline library (CPU; the Hailo-8L hat does not accelerate LLMs) |
| **Maps & Pins** | In-browser street maps (no tile server), saved pins with notes, GPX/GeoJSON import/export, satellite overlay, official national park map PDFs |
| **Library Manager** | Browse the Kiwix catalog in any language, download ZIMs from the dashboard, register sideloaded files |
| **Notes & Shared Files** | Shared Markdown notebook and a drop box for your own documents, both stored on the drive |
| **Comms** | Morse encoder/decoder, Meshtastic and MeshCore web clients, searchable imported repeater lists, emergency frequency reference |

---

## Quick Start

### One-click install (recommended)

Paste this single command into your Raspberry Pi terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/schwadb/SurviveV1/main/install/bootstrap.sh | bash
```

This will:
1. Check your system (architecture, OS, internet)
2. Clone the repository
3. Launch an interactive wizard to guide you through storage, hostname, and AI model setup
4. Install all services and start them automatically

### Manual install

```bash
# 1. Clone on your Raspberry Pi
git clone https://github.com/schwadb/SurviveV1.git ~/SurviveV1
cd ~/SurviveV1

# 2. Run the interactive wizard (recommended)
sudo bash install/wizard.sh

# — or run the installer directly (non-interactive) —
sudo bash setup/install.sh

# 3. Download content (runs in background, can take days)
bash download/download_all.sh --storage /mnt/survive

# 4. Start all services
bash scripts/start_services.sh

# 5. Open browser
http://localhost:8080
```

---

## System Requirements

- **Hardware:** Raspberry Pi 5 (4GB+ RAM recommended), AI Hat (Hailo-8L)
- **Storage:** USB 3.0 SSD or NVMe (256GB minimum, 800GB recommended)
- **Power:** Power bank (20,000+ mAh) or solar + battery
- **OS:** Raspberry Pi OS (64-bit Bookworm)
- **Optional:** Wi-Fi dongle for local network sharing

---

## Directory Layout

```
SurviveV1/
├── setup/          # Install scripts for all dependencies
├── download/       # Content scrapers (Kiwix, yt-dlp, wget)
├── web/            # Flask dashboard served at :8080
├── ai/             # Ollama + local LLM setup (CPU inference)
├── sync/           # rclone cloud sync (Google Drive, Dropbox, S3)
├── scripts/        # start/stop/status/update helpers
├── systemd/        # Systemd service unit files
├── config/         # nginx, kiwix, app config
├── docs/           # Extended documentation
└── data/           # Symlink → your storage mount
```

---

## Services

| Service | Port | Description |
|---------|------|-------------|
| Dashboard | 8080 | Main web UI |
| Kiwix | 8081 | Wikipedia, books, Stack Exchange |
| Kolibri | 8082 | Khan Academy, CK-12 education |
| Jellyfin | 8096 | Video player for downloaded videos |
| Calibre-Web | 8083 | Ebook reader (PDFs, EPUBs) |
| Ollama AI | 11434 | Local LLM API |
| Meshtastic Web | 8084 | LoRa mesh radio client (after `download/comms.sh`) |
| MeshCore Web | 8085 | MeshCore LoRa mesh client (after `download/comms.sh`); its Android/Windows apps land in the app depot |
| Nginx | 80 | Reverse proxy (optional) |

### Dashboard pages

| Page | What it does |
|------|--------------|
| `/maps` | Offline street map with saved pins (icon, colour, notes, hide), search, GPX/GeoJSON import and export, GPS locate over HTTPS, satellite overlay |
| `/content` | Library manager: Kiwix catalog by language and category, one-click ZIM downloads (admin), downloads list, "Rescan library" for sideloaded files |
| `/notes` | Shared Markdown notes (anyone can write, admin deletes); searchable from the main search box |
| `/shared` | Upload and download personal files (2 GB per upload, 10 GB always kept free) |
| `/comms` | Morse tool, Meshtastic web client link, repeater directory from your own CSV exports, calling/emergency frequencies |
| `/status` | Services, downloads, one-click update, and the nightly auto-update switch |

### Nightly auto-update

Set `SURVIVE_AUTO_UPDATE="true"` (time and bandwidth cap next to it) in `config/survive.conf`,
re-run `sudo bash scripts/generate_services.sh`, or flip the switch on the Status page. The
timer runs the gap-fill updater at low priority and does nothing when the Pi is offline.

### Grid-down access (no router needed)

```bash
sudo bash scripts/hotspot.sh enable
```

The Pi broadcasts its own Wi-Fi network (default SSID `SurviveV1`); connect
any phone or laptop and open **http://10.42.0.1:8080**. Disable with
`... disable`; a reboot also returns the Pi to normal Wi-Fi.

---

## Cloud Sync

```bash
# Initial rclone setup
bash sync/setup_rclone.sh

# Sync to Google Drive
bash sync/sync_to_cloud.sh gdrive

# Sync to Dropbox
bash sync/sync_to_cloud.sh dropbox

# Schedule nightly sync (when internet available)
bash sync/schedule_sync.sh
```

---

## Updating the Software

After pulling new code (or to repair a Pi that is misbehaving), run one command
from the SurviveV1 folder, as your normal user:

```bash
bash scripts/update.sh
```

It pulls the latest code, copies the dashboard to `/opt/survive` (where it
actually runs from), regenerates the service files — including an Ollama memory
ceiling sized for this Pi — restarts what needs restarting, rebuilds the AI
assistant on a model that fits this Pi's memory, and finishes with a health
report. It never upgrades system packages or touches downloaded content, so do
**not** re-run `setup/install.sh` for an update.

If something is not working, the health report on its own is:

```bash
bash scripts/doctor.sh           # read-only; lists each problem and its fix
bash scripts/doctor.sh --save    # also writes ~/survive_doctor.txt to share
```

---

## Updating Content

```bash
# Update specific category
bash download/kiwix_content.sh --update wikipedia

# Update all content (downloads new versions)
bash scripts/update_content.sh

# Check what's installed vs available
bash scripts/status.sh
```

---

## AI Assistant

With the Raspberry Pi AI Hat (Hailo-8L), you can run local LLMs to query your knowledge base:

```bash
# Chat with local AI (searches your content)
bash ai/query.sh "How do I purify water without chemicals?"

# Or via web UI at http://localhost:8080/ai
```

---

## Storage Budget (~800 GB)

| Content | Size |
|---------|------|
| Wikipedia EN (with images) | ~100 GB |
| Wikibooks + Wikivoyage | ~5 GB |
| Stack Exchange (all) | ~80 GB |
| Project Gutenberg | ~60 GB |
| Khan Academy (ZIM) | ~170 GB |
| Kolibri courses (CK-12, PhET) | ~8 GB |
| Survival/medical videos | ~150 GB |
| OpenStreetMap (world) | ~70 GB |
| PDFs + manuals | ~20 GB |
| LLM models (AI) | ~50 GB |
| Buffer | ~65 GB |
| **Total** | **~800 GB** |

---

## License

Content is subject to individual source licenses (Creative Commons, Public Domain, etc.). See `docs/licenses.md`.
