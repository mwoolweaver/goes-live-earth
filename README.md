# GOES-East Live Earth Wallpaper

Personal dual-boot Windows (`vibranium`) and Linux (`rawhide`) dual-monitor wallpaper pipeline backed up publicly as-is.

Both operating systems fetch timestamped `10848x10848` NOAA GOES-East (GOES-19) full-disk GeoColor frames, render a close Texas/Gulf view for the left `1920x1080` monitor and a wider Gulf/North America view for the right `1920x1080` monitor, and publish into one shared storage directory so neither OS duplicates downloads or breaks the other's wallpaper paths.

## Repository Structure

- `windows/` — PowerShell 5.1 updater, hidden VBScript launcher, C# interop sources (`DesktopWallpaper`/JPEG-header and Job Object profiler), on-demand build scripts, and Windows setup docs (`windows/README.md`). Compiled `.dll` files are excluded from Git and built automatically when missing or stale.
- `linux/` — Bash updater, systemd automation, and Linux setup docs (`linux/README.md`).

## Shared Pipeline & Dual-Boot Architecture

Both OS implementations follow the same on-disk contract and failure policy:

- **Source imagery:** Latest timestamped `10848x10848` JPEG from `https://cdn.star.nesdis.noaa.gov/GOES19/ABI/FD/GEOCOLOR/`.
- **Render pipeline:** Guarded lossless `jpegtran` coefficient pre-crop (`7248x4096+0+128`), followed by a single ImageMagick pass producing `1920x1080` Lanczos-resized PNGs (unsharp `0x0.75`) plus `256x256` PPM quality samples.
- **Artifact rejection:** Connected-components check rejects frames containing dense NOAA missing-data fill blocks (`#8CBEF9`) before anything is published.
- **Canonical state:** `source.jpg`, `left.png`, `right.png`, and `.source-name` are published atomically as a rollback-protected set in the shared `Live Earth` directory.
- **Per-OS cache-busting aliases:** Each OS tracks its own applied frame in `.links/<host>/.last-applied` and applies wallpapers through microsecond-epoch hardlinks (`left_<epoch>.png`, `right_<epoch>.png`). When one OS publishes a new frame, it retargets the offline OS's stored aliases transactionally so the next boot displays current imagery without re-downloading.
- **Failure policy:** Essential state transitions fail closed with rollback; post-success housekeeping is best-effort; leftover recovery/rollback state is preserved and blocks publication until inspected.

## OS-Specific Setup

- **Windows (`vibranium`):** See `windows/README.md`
- **Linux (`rawhide`):** See `linux/README.md`
