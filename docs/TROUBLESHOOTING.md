# SurviveV1 Troubleshooting Guide

## Start Here

```bash
bash scripts/doctor.sh
```

A read-only report: memory, disks, which code the dashboard is really running,
every tab's HTTP status, each service and its port, the indexes on the drive,
and which AI models fit this Pi. It ends with a numbered list of problems and
the command that fixes each. Most are repaired by `bash scripts/update.sh`.

Symptoms it explains directly:

| Symptom | Usual cause |
|---------|-------------|
| An AI model "could not be loaded", or only one model in the dropdown answers | The model needs more memory than the Pi has. Models marked "too large" in the dropdown can never run on this board; `bash scripts/update.sh` rebuilds the assistant on one that fits. |
| Status tab slow or never loads | Fixed in current code (the page no longer waits for a scan of the drive). Run `bash scripts/update.sh`. |
| Drugs tab shows a server error | The drug index file is damaged. Current code says so on the page; rebuild with `python3 scripts/build_drug_index.py`. |
| Wikipedia / Education / Videos tabs do not open | Those are separate services on ports 8081 / 8082 / 8096. The doctor shows which is down and why (often a service file pointing at a program in the wrong folder — `sudo bash scripts/generate_services.sh` rewrites them). |
| Red banner "storage drive is read-only", or errors ending `read-only file system` | See **Storage drive is read-only** below. This one breaks many things at once: AI model downloads, notes, pins, and Kolibri and Jellyfin, which must write to the drive to start. |
| Changes do not appear after `git pull` | The dashboard runs from a copy in `/opt/survive`. `bash scripts/update.sh` deploys and restarts it, and the doctor confirms the running build. |

## Log Locations

| Service | Log file |
|---------|----------|
| Dashboard | `/var/log/survive_dashboard.log` |
| Kiwix | `/var/log/survive_kiwix.log` |
| Ollama | `/var/log/survive_ollama.log` |
| Maps (Martin) | `/var/log/survive_maps.log` |
| Kolibri | `/var/log/survive_kolibri.log` |
| nginx | `/var/log/nginx/survive_access.log` |
| Download errors | `/mnt/survive/.logs/failed_downloads.log` |
| Manual start | `/tmp/survive_dashboard.log` |

Tail any log in real time: `tail -f /var/log/survive_dashboard.log`

---

## Dashboard Not Loading

**Symptom:** Browser shows "Connection refused" at http://survive.local:8080

```bash
# Check service status
bash scripts/status.sh

# Check if Flask is running
ps aux | grep server.py

# Start manually and watch for errors
source /opt/survive/venv/bin/activate
cd web && python3 server.py

# Check systemd status
sudo systemctl status survive-dashboard
sudo journalctl -u survive-dashboard -n 50
```

**Common causes:**
- Python venv not activated — install ran but venv missing: `python3 -m venv /opt/survive/venv && pip install -r requirements.txt`
- Port 8080 already in use: `ss -tlnp | grep 8080`
- Missing `config/.secret_key` — re-run: `python3 web/server.py` once to generate

---

## Wikipedia / Kiwix Not Showing Content

**Symptom:** "No results" or Kiwix page blank

```bash
# Check if ZIM files exist
ls /mnt/survive/zim/

# Check kiwix library file
cat /mnt/survive/.kiwix_library.xml | head -5

# Re-register ZIM files
while IFS= read -r -d '' f; do
    kiwix-manage /mnt/survive/.kiwix_library.xml add "$f" 2>/dev/null
done < <(find /mnt/survive/zim -name "*.zim" -print0)

# Restart kiwix
sudo systemctl restart kiwix
# or manually:
kiwix-serve --library /mnt/survive/.kiwix_library.xml --port 8081
```

**Common causes:**
- ZIM files not downloaded yet — run `bash download/kiwix_content.sh`
- Library XML is empty or malformed — delete and re-register
- Kiwix version mismatch — re-run `bash setup/install.sh` kiwix section

---

## AI Not Responding

**Symptom:** "AI Service Not Running" banner, or chat times out

```bash
# Check if Ollama is running
curl http://localhost:11434/api/tags

# Start Ollama
ollama serve &

# Check installed models
ollama list

# Pull a model if none exist (637 MB — fits on Pi)
ollama pull tinyllama

# Check logs
sudo journalctl -u ollama -n 30
tail -f /var/log/survive_ollama.log
```

**Common causes:**
- No models installed — run `bash ai/setup_ollama.sh`
- Ollama not running — `sudo systemctl start ollama`
- Model too large for RAM — use `tinyllama` (637 MB) or `phi3:mini` (2.3 GB) on Pi5 4GB

---

## Storage drive is read-only

**Symptom:** a red banner on the dashboard; errors ending `read-only file system`
(for example from `ollama pull`); notes and map pins will not save; Kolibri
(Education) and Jellyfin (Videos) will not start.

**What it means:** Linux switches a filesystem to read-only by itself when it
hits a disk error, to stop the damage spreading. Your content is usually
intact — reads still work — but nothing can be written until the drive is
checked. Find the cause *before* repairing: the fix for a one-off unclean
shutdown is different from the fix for a failing drive or weak power supply.

**1. Look (these change nothing):**

```bash
findmnt /mnt/survive
sudo dmesg | grep -iE 'ext4|i/o error|remount|usb.*(reset|disconnect)|voltage' | tail -30
vcgencmd get_throttled
```

- `findmnt`: OPTIONS containing `ro` **or `emergency_ro`** confirms it. Newer
  kernels show the error state as `rw,noatime,emergency_ro` — it still begins
  with `rw`, and `test -w` still says "writable", but every write is refused.
  Note SOURCE (e.g. `/dev/sda1`, or `/dev/sda` if the whole disk was
  formatted) and FSTYPE (e.g. `ext4`) — you need both below.
- `dmesg` shows why:
  - `EXT4-fs error ... Remounting filesystem read-only` and **no** `I/O error`
    lines: the filesystem is inconsistent, typically after power was cut.
    Go to step 2.
  - `I/O error, dev sda, sector N` — **stop and read "The drive reports I/O
    errors" below before repairing anything.**
  - `usb ... reset` / `disconnect`: the drive dropped off the bus. Fix the
    cause first — reseat or replace the cable, use a USB 3 (blue) port, give
    the drive its own power — then step 2.
- `vcgencmd get_throttled`: anything other than `0x0` means the Pi has been
  short of power, the classic reason a USB drive drops out. Use the official
  27 W (5 V / 5 A) supply. `0x0` rules power out.

### The drive reports I/O errors

`I/O error, dev sda, sector N op 0x0:(READ)` means the drive itself could not
return that sector. Look at the sector numbers:

- **The same few sectors, over and over:** those spots on the drive are
  unreadable. Either the drive is wearing out, or a power cut interrupted a
  write there. Files that cross those sectors are damaged; everything else
  still reads.
- **Different sectors every time, with USB resets:** more likely the cable,
  enclosure or power than the drive.
- **Every read fails, even sector 0, with `timing out command`, `Unit Not
  Ready` or `detected capacity change ... to 0`:** the drive has gone silent.
  That is a different problem with a different fix — see
  [The drive stops answering](#the-drive-stops-answering) below, and do not
  run `fsck` while it is in that state.

Do these in order. Nothing here writes to the failing drive.

```bash
# 1. Save what cannot be downloaded again (your own notes, files, map pins).
du -sh /mnt/survive/notes /mnt/survive/shared /mnt/survive/.map_pins.db /mnt/survive/comms/repeaters 2>/dev/null
df -h ~                                    # is there room on the SD card?
mkdir -p ~/survive_backup
cp -a /mnt/survive/notes /mnt/survive/shared /mnt/survive/.map_pins.db /mnt/survive/comms/repeaters ~/survive_backup/ 2>&1 | tail -5

# 2. Ask the drive about its own health.
lsblk -o NAME,SIZE,MODEL,TRAN,ROTA /dev/sda
sudo apt install -y smartmontools
sudo smartctl -a /dev/sda                  # "Unknown USB bridge"? add:  -d sat

# 3. See WHICH files sit on the bad sectors (read-only; can take minutes).
#    block = sector / 8 on a 4 KiB ext4 filesystem covering the whole disk.
sudo debugfs -R "icheck 183058336 20482002" /dev/sda      # your block numbers
sudo debugfs -R "ncheck 12345 67890" /dev/sda             # the inode numbers icheck printed
```

Reading `smartctl`: `Reallocated_Sector_Ct`, `Current_Pending_Sector` or
`Offline_Uncorrectable` above zero (hard drives), `Media and Data Integrity
Errors` above zero or `Percentage Used` near 100 (SSDs), or an overall result
other than PASSED, all mean **replace the drive**.

What to do next depends on that:

- **Drive is failing → replace it.** Everything except your backup can be
  downloaded again (`bash download/download_all.sh`), or copied across without
  re-downloading 800 GB using `ddrescue` from the old drive to the new one,
  which skips the unreadable sectors.
- **Drive looks healthy (a few sectors lost to a power cut):** step 2 below
  will rewrite them, and the damaged files (from the `ncheck` list) need
  re-downloading. If errors return, treat the drive as failing.

**2. Repair (ext4):** stop everything using the drive, unmount, check, remount.
Replace `/dev/sda1` with the SOURCE from step 1.

```bash
sudo systemctl stop survive-dashboard kiwix kolibri jellyfin calibre-web ollama martin-tiles survive-meshtastic survive-meshcore
sudo umount /mnt/survive
sudo fsck -f /dev/sda1          # answer y to the fixes it proposes
                                # ("Error reading block ... Ignore error? / Force rewrite?" -> y
                                #  rewrites an unreadable sector so the drive can replace it)
sudo mount /mnt/survive
touch /mnt/survive/.write_test && rm /mnt/survive/.write_test && echo "writable again"
bash scripts/update.sh --no-pull
```

- `umount` says *target is busy*: something still has a file open.
  `sudo fuser -vm /mnt/survive` lists what; stop it and retry.
- FSTYPE is `exfat`: use `sudo fsck.exfat -y /dev/sda1`. `ntfs`: `sudo ntfsfix /dev/sda1`.
- A reboot does not repair it. The installer mounts the drive with `nofail`,
  so a reboot is safe (the Pi still starts if the drive does not mount), but
  it neither fixes the filesystem nor power-cycles a USB enclosure. If you
  added the drive to `/etc/fstab` yourself **without** `nofail`, do not
  reboot: a failed check at boot stops a Pi with no screen in emergency mode,
  off the network.

**3. If it comes back:** it is hardware — power supply, cable, enclosure or the
drive. `sudo apt install smartmontools && sudo smartctl -a /dev/sda` reports the
drive's own health counters.

### The drive stops answering

The kernel log (`sudo dmesg | tail -40`) shows lines like these, and `lsblk`
may show the drive with a size of `0B`:

```
sd 0:0:0:0: [sda] tag#3 timing out command, waited 180s
sd 0:0:0:0: [sda] Unit Not Ready
sda: detected capacity change from 2000409264 to 0
I/O error, dev sda, sector 0 op 0x0:(READ)
```

The drive is not reporting a bad spot; it is not answering at all. With an
SSD in a USB dock or enclosure this is the dock, the cable or the power far
more often than the SSD. `e2fsck` then says *"Input/output error while trying
to open"* and suggests an alternate superblock — **ignore that**: the
filesystem is not damaged, the drive is absent.

```bash
# 1. Is the USB link itself healthy, and at what speed?
lsusb -t | grep -B1 "Mass Storage"         # 5000M = USB 3, 480M = USB 2
vcgencmd get_throttled                     # 0x0 = the Pi's power has been fine

# 2. Stop everything and unmount (it may take a few minutes).
sudo systemctl stop survive-dashboard kiwix kolibri jellyfin calibre-web ollama martin-tiles survive-meshtastic survive-meshcore
sudo timeout 90 umount /mnt/survive || sudo umount -l /mnt/survive
```

3. **Unplug the drive's USB cable from the Pi.** With the power off, press the
   SSD firmly into its dock or enclosure. Plug back into a **blue** port.
   - If the cable's USB-C plug goes into a small USB-A adapter, try it the
     other way up: many adapters carry USB 3 in one orientation only and
     silently fall back to USB 2 in the other.
4. Check that the drive is back, read from it without writing, and ask the
   SSD about itself:

```bash
lsblk -o NAME,SIZE,MODEL,TRAN              # the real size again, not 0B
sudo umount /mnt/survive 2>/dev/null       # the Pi remounts it by itself on plug-in
sudo head -c 4G /dev/sda > /dev/null && echo READ OK || echo READ FAILED
sudo smartctl -a /dev/sda                  # NVMe in a JMicron dock: add  -d sntjmicron
```

5. If it reads, check the filesystem and bring everything back:

```bash
sudo e2fsck -f -p /dev/sda                 # the SOURCE that `findmnt /mnt/survive` showed
sudo mount /mnt/survive
bash scripts/update.sh --no-pull
```

Reading the result: `smartctl` shows `PASSED` with no media errors, and the
drive works again after re-seating — suspect the dock. Open push-in docks are
made for occasional copying, not for running all day; a closed enclosure with
a screw or latch holding the SSD, and its own USB 3 cable, is the lasting fix.
A high `Unsafe Shutdowns` count in `smartctl` is the SSD recording each time
it lost power without warning. If the drive still goes silent in a different
enclosure on a different cable, it is the SSD.

---

## Storage Drive Not Mounting

**Symptom:** "Storage not mounted" warning, content missing

```bash
# Verify drive is visible
lsblk
fdisk -l

# Mount manually
sudo mount /dev/sda1 /mnt/survive

# Check filesystem
sudo fsck /dev/sda1

# Verify fstab entry for auto-mount
cat /etc/fstab | grep survive

# Add fstab entry (replace UUID with your drive's UUID from blkid)
UUID=$(sudo blkid -s UUID -o value /dev/sda1)
echo "UUID=$UUID  /mnt/survive  ext4  defaults,noatime  0  2" | sudo tee -a /etc/fstab

# Test fstab
sudo mount -a
```

---

## No Disk Space

**Symptom:** Downloads fail, services won't start, errors about disk full

```bash
# Check overall usage
df -h /mnt/survive

# Find largest directories
du -sh /mnt/survive/* | sort -rh | head -20

# Clean incomplete download temp files
find /mnt/survive -name "*.aria2" -delete
find /mnt/survive -name "*.part" -delete

# Remove failed/incomplete video fragments
find /mnt/survive/videos -name "*.ytdl" -delete
```

---

## Videos Not Playing in Jellyfin

**Symptom:** Jellyfin shows files but won't play

```bash
# Check Jellyfin status
sudo systemctl status jellyfin

# Check video directory is visible
ls /mnt/survive/videos/

# Re-scan library in Jellyfin web UI:
# Dashboard → Libraries → [your library] → Scan All Libraries

# Check for hardware transcoding errors
sudo journalctl -u jellyfin -n 50 | grep -i "error\|transcode"
```

---

## Maps Not Loading

**Symptom:** Maps tile server returns 404 or blank tiles

```bash
# Check Martin config
cat /mnt/survive/maps/martin_config.yaml

# Verify .mbtiles files exist
ls /mnt/survive/maps/mbtiles/

# Re-generate config
bash download/maps.sh --region your-region

# Start Martin manually
martin --config /mnt/survive/maps/martin_config.yaml --listen-addresses 0.0.0.0:3000

# Check logs
tail -f /var/log/survive_maps.log
```

---

## Services Start Slowly After Boot

**Symptom:** Dashboard loads but services show "STOPPED" for first 2-3 minutes

This is normal — Kolibri (Khan Academy) takes up to 2 minutes to initialize. Kiwix and Ollama take 30–60 seconds.

```bash
# Check systemd boot order
systemctl list-dependencies survive-dashboard.service

# View startup timing
systemd-analyze blame | head -20
```

---

## Network / mDNS (survive.local) Not Resolving

**Symptom:** `http://survive.local` doesn't work from other devices

```bash
# Check avahi is running
sudo systemctl status avahi-daemon

# Restart avahi
sudo systemctl restart avahi-daemon

# Test mDNS resolution
avahi-resolve -n survive.local

# Alternative: use IP address directly
hostname -I  # shows Pi's IP
# Then use http://192.168.x.x:8080
```

---

## Download Failures — Retrying Failed Downloads

After a download run, check the failure log:

```bash
cat /mnt/survive/.logs/failed_downloads.log
```

Failed URLs are logged with timestamps. To retry specific content:

```bash
# Retry a specific category
bash download/books_pdfs.sh --storage /mnt/survive

# Retry all (skips already-downloaded files)
bash download/download_all.sh --resume
```

---

## Reinstalling / Starting Fresh

```bash
# Stop all services
bash scripts/stop_services.sh

# Re-run installer (safe to re-run)
sudo bash setup/install.sh

# Re-generate systemd service files with your storage path
sudo bash scripts/generate_services.sh

# Verify config
cat config/survive.conf
```

---

## Hotspot Mode (Grid-Down Wi-Fi)

`sudo bash scripts/hotspot.sh enable` makes the Pi broadcast its own Wi-Fi
network (settings in `survive.conf`: `SURVIVE_HOTSPOT_SSID` / `_PASS`).
The dashboard is then at **http://10.42.0.1:8080** (NetworkManager shared
mode always gives the Pi 10.42.0.1) — `survive.local` also works on the
hotspot subnet via mDNS.

**Locked yourself out?** (enabled the AP over Wi-Fi SSH and lost the link):
plug in Ethernet, or simply **power-cycle the Pi** — the hotspot connection
is created with `autoconnect no`, so a reboot returns to normal Wi-Fi. This
is deliberate (a dead-man switch for headless boxes). To make the hotspot
persistent across reboots instead:

```bash
sudo nmcli connection modify survive-hotspot connection.autoconnect yes
```

**Why 2.4 GHz?** The AP uses band `bg` on purpose: it works in every
regulatory domain (5 GHz AP channels fail silently when the Wi-Fi country is
unset), every phone supports it, and it penetrates walls better — the right
trade-off in a disaster.

**AP won't start?** Set your Wi-Fi country first:
`sudo raspi-config nonint do_wifi_country US` (or your country code).

**Phone shows "IP configuration error" / "Failed to obtain IP address"?**
The phone associated but the Pi's firewall (ufw) dropped its DHCP request.
`hotspot.sh enable` now opens DHCP/DNS/dashboard on `wlan0` automatically,
but if you enabled the AP with an older copy of the script, open them by
hand:

```bash
sudo ufw allow in on wlan0 to any port 67 proto udp   # DHCP
sudo ufw allow in on wlan0 to any port 53             # DNS
sudo ufw allow in on wlan0 to any port 8080 proto tcp # dashboard
sudo ufw reload
```

Then on the phone: forget the network and reconnect. Confirm the DHCP
server is actually running with
`sudo journalctl -u NetworkManager | grep -i dhcp` — you want a line like
`DHCP, IP range 10.42.0.10 -- 10.42.0.254`.

---

## YouTube "Sign in to confirm you're not a bot"

yt-dlp downloads fail with this message when YouTube decides the request looks
automated. It is a YouTube policy change, not a fault in the download scripts —
and it comes and goes.

Fixes, cheapest first:

```bash
# 1. Update yt-dlp — the project ships fixes for these blocks constantly
sudo yt-dlp -U    # or: sudo curl -L https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp -o /usr/local/bin/yt-dlp && sudo chmod +x /usr/local/bin/yt-dlp
```

```bash
# 2. Supply cookies from a logged-in YouTube session.
#    On the Pi's desktop browser, install a "Get cookies.txt" extension, export
#    while logged in to youtube.com, then set in config/survive.conf:
SURVIVE_YTDLP_COOKIES="/home/<user>/yt_cookies.txt"
```

```bash
# 3. Or read cookies straight from a local browser profile:
SURVIVE_YTDLP_BROWSER="chromium"
```

**The "n challenge" (formats missing even with cookies):** YouTube also
obfuscates stream URLs with JavaScript that yt-dlp must execute. Requirements
(all three, in the SAME environment):

```bash
sudo apt install -y nodejs
sudo pip install --break-system-packages -U yt-dlp yt-dlp-ejs
```

Important: the standalone yt-dlp binary CANNOT load the yt-dlp-ejs solver —
yt-dlp must be the pip-installed package. If `which yt-dlp` shows a binary
that predates the pip install, delete it so the pip copy takes over.

If "n challenge solving failed" persists with all of the above current,
YouTube is ahead of the tooling — a known, recurring state. Retry monthly:

```bash
sudo pip install --break-system-packages -U yt-dlp yt-dlp-ejs
```

Note that using a personal account for bulk downloads can get that account rate
limited; a throwaway account is the safer choice. Blocked videos are skipped
rather than aborting the run, so partial video libraries are expected.

---

## Getting Help

- Check service status: `bash scripts/status.sh`
- View all logs: `tail -f /var/log/survive_*.log`
- GitHub Issues: https://github.com/schwadb/SurviveV1/issues
