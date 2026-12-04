# Live Earth — Linux (`rawhide`)

Dual-monitor KDE Plasma 6 desktop, lock-screen, and Plasma Login Manager (PLM) wallpaper updater for Fedora Rawhide (`update_earth.sh`, Lightning McQueen V6).

## Files

- `update_earth.sh` -> `~/.local/bin/update_earth.sh` — Main Bash updater supporting normal fetch, `-Login`, `-ReuseCurrent`, `-ProbeMonitors`, `-Profile` (`-p` / `--profile`), and `-v` / `--verbose`. Routes left and right screens dynamically by sorting Plasma `screenGeometry(i).x` coordinates via `qdbus-qt6`, updates `kscreenlockerrc` via `kwriteconfig6`, and writes the active right-side alias filename (`right_<epoch>.png`) to `~/.local/state/live-earth/plm-refresh`.
- `systemd/user/update-earth.service` & `update-earth.timer` -> `~/.config/systemd/user/` — User oneshot service and timer firing every 10 minutes at `*:06,16,26,36,46,56:19` (`AccuracySec=1s`, `Persistent=false`).
- `autostart/live-earth-login.desktop` -> `~/.config/autostart/` — KDE-only login autostart (`X-KDE-autostart-after=panel`) running `sleep 5; /home/mike/.local/bin/update_earth.sh -Login`.
- `plm-live-earth-sync-current` -> `/usr/local/sbin/plm-live-earth-sync-current` — Root helper that validates `right_<epoch>.png` from `plm-refresh` and atomically installs it to `/var/lib/plasmalogin/live-earth.png` (`plasmalogin:plasmalogin`, `0644`, with SELinux context restored via `restorecon`).
- `systemd/system/plm-live-earth-refresh.path` & `.service` -> `/etc/systemd/system/` — System path unit watching `/home/mike/.local/state/live-earth/plm-refresh` and triggering the PLM sync oneshot service (`RequiresMountsFor=/mnt/Stuuff`).

## Dependencies & Installation

Install or verify required Fedora packages:

    sudo dnf install ImageMagick qt6-qttools kf6-kconfig curl util-linux

- **`bash`** — Bash 5+ (`EPOCHREALTIME`, `mapfile`, `BASH_REMATCH`).
- **`flock`** (`util-linux`) — Non-blocking lock file (`${XDG_RUNTIME_DIR:-/tmp}/update-earth.lock`).
- **`curl`** (`curl`) — NOAA directory listing and HTTPS downloads.
- **`magick`** (`ImageMagick`) — ImageMagick 7 unified binary for `identify -ping`, rendering, and connected-components artifact detection.
- **`qdbus-qt6`** (`qt6-qttools`) — Plasma JavaScript evaluation against `org.kde.plasmashell`.
- **`kwriteconfig6`** (`kf6-kconfig`) — Lock-screen wallpaper updates in `kscreenlockerrc`.

## Deployment

1. Ensure the shared partition is mounted at `/mnt/Stuuff` so `/mnt/Stuuff/Live Earth` maps to Windows `D:\Live Earth` with hardlink support.
2. Install the user script, systemd units, and KDE login autostart entry:

       install -Dm755 update_earth.sh ~/.local/bin/update_earth.sh
       install -Dm644 systemd/user/update-earth.service systemd/user/update-earth.timer -t ~/.config/systemd/user/
       install -Dm644 autostart/live-earth-login.desktop ~/.config/autostart/live-earth-login.desktop
       systemctl --user daemon-reload
       systemctl --user enable --now update-earth.timer

3. Install the system-level PLM watcher and sync helper:

       sudo install -Dm755 plm-live-earth-sync-current /usr/local/sbin/plm-live-earth-sync-current
       sudo install -Dm644 systemd/system/plm-live-earth-refresh.path systemd/system/plm-live-earth-refresh.service -t /etc/systemd/system/
       sudo systemctl daemon-reload
       sudo systemctl enable --now plm-live-earth-refresh.path

4. Configure `/etc/plasmalogin.conf` so PLM reads the synced PNG wallpaper:

       Image=file:///var/lib/plasmalogin/live-earth.png
       PreviewImage=file:///var/lib/plasmalogin/live-earth.png

5. Verify two-monitor Plasma routing without modifying wallpapers or shared state:

       ~/.local/bin/update_earth.sh -ProbeMonitors

6. Run a profiled, verbose fetch (or `-ReuseCurrent`) to validate the full pipeline and confirm `plm-live-earth-refresh.service` triggers automatically:

       ~/.local/bin/update_earth.sh -Profile -v
       journalctl -u plm-live-earth-refresh.service -n 8 --no-pager

## Common Modes

- Normal fetch (downloads latest NOAA frame, renders, publishes, and retargets `vibranium` aliases): `update_earth.sh`
- Login refresh (reuses shared canonicals if `rawhide` has not yet applied the current frame; exits cleanly if already applied): `update_earth.sh -Login`
- Force reuse of current shared images without downloading NOAA: `update_earth.sh -ReuseCurrent`
- Print position-based Plasma screen routing and exit: `update_earth.sh -ProbeMonitors`
- Time phases using Bash `EPOCHREALTIME`: `update_earth.sh -Profile` (or `-p` / `--profile`)

## Notes

- Shared canonical files and per-OS hardlink aliases live under `/mnt/Stuuff/Live Earth` (`.links/rawhide` and `.links/vibranium`).
- Per-user state (`plm-refresh`) lives under `~/.local/state/live-earth`.
- Check scheduled run logs with `journalctl --user -u update-earth.service` and PLM sync logs with `journalctl -u plm-live-earth-refresh.service`.
- Leftover `*.rollback.*` files indicate an interrupted transaction and are preserved intentionally; inspect and clear recovery state before running another fetch.
