# Live Earth — Windows (`vibranium`)

Dual-monitor desktop and lock-screen wallpaper updater for Windows 10/11 running under **64-bit Windows PowerShell 5.1 (`powershell.exe`, Desktop edition)**, which is required for WinRT lock-screen updates and Job Object child-process profiling.

## Files

- `update_earth.ps1` — Main updater supporting normal fetch, `-Login`, `-ReuseCurrent`, `-ProbeMonitors`, `-Force`, `-Profile` (`-p`), `-Verbose` (`-v`), and `-Debug` (`-d`). Automatically detects and compiles missing or stale `.dll` interop assemblies before loading them.
- `update_earth_hidden.vbs` — Hidden launcher used by Scheduled Tasks so background runs do not flash a console window.
- `LiveEarth.DesktopWallpaper.cs` / `build_desktopwallpaper_interop.ps1` — Source and build script for `LiveEarth.DesktopWallpaper.dll` (position-based two-monitor `IDesktopWallpaper` COM routing and in-process JPEG header geometry validation).
- `LiveEarth.Profile.cs` / `build_profile_interop.ps1` — Source and build script for `LiveEarth.Profile.dll` (Windows Job Object CPU, memory, page-fault, and I/O accounting for `-Profile`/`-d`).
- `logs/update.log` & `logs/status.json` *(generated at runtime, git-ignored)* — Rolling run log and latest run outcome telemetry.
- `LiveEarth.DesktopWallpaper.dll` & `LiveEarth.Profile.dll` *(generated on demand, git-ignored)* — Built automatically on first run or whenever their `.cs` or `build_*.ps1` files are newer.

## Dependencies & Installation

- **`curl.exe`** — Built into Windows (`C:\Windows\system32\curl.exe`); used for NOAA directory discovery and HTTPS frame downloads.
- **`magick.exe` (`ImageMagick.Q16-HDRI`)** — Installed via `winget` as an MSIX package and exposed through `%LOCALAPPDATA%\Microsoft\WindowsApps\magick.exe`.
  - Install:

        winget install --id ImageMagick.Q16-HDRI --exact

  - Upgrade:

        winget upgrade --id ImageMagick.Q16-HDRI --exact

- **`jpegtran.exe` (`libjpeg-turbo.libjpeg-turbo.VC`)** — Installed via `winget` (NSIS installer) to `C:\libjpeg-turbo64\bin\jpegtran.exe`. Keep `C:\libjpeg-turbo64` in its default location (moving it breaks the NSIS uninstaller) and ensure `C:\libjpeg-turbo64\bin` is on User `PATH`.
  - Install:

        winget install --id libjpeg-turbo.libjpeg-turbo.VC --exact

  - Upgrade:

        winget upgrade --id libjpeg-turbo.libjpeg-turbo.VC --exact --include-unknown

  - Note: If an in-place upgrade returns exit code `2` after uninstalling, follow up with `winget install --id libjpeg-turbo.libjpeg-turbo.VC --exact`.

## Initial Setup

1. Place this folder in `$HOME\.scripts\Live_Earth` (or point your alias/Scheduled Task directly to the `windows/` folder in the cloned repo).
2. Install ImageMagick and libjpeg-turbo via `winget` and add `C:\libjpeg-turbo64\bin` to User `PATH`:

       winget install --id ImageMagick.Q16-HDRI --exact
       winget install --id libjpeg-turbo.libjpeg-turbo.VC --exact

3. Open a **new** PowerShell window and verify all three tools resolve:

       Get-Command curl.exe, magick.exe, jpegtran.exe
       magick.exe -version | Select-Object -First 1
       jpegtran.exe -v 2>&1 | Select-Object -First 1

4. Run a profiled monitor probe to trigger on-demand compilation of both `.dll` assemblies and verify two-monitor routing without touching wallpapers:

       powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\update_earth.ps1 -d -ProbeMonitors

5. Run a forced diagnostic fetch to validate the full NOAA download, render, publish, and apply pipeline:

       powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\update_earth.ps1 -d -f

## Common Modes

- Normal fetch (skips download if current shared frame is already applied): `.\update_earth.ps1`
- Login refresh (waits for Explorer + both monitors, reuses shared images if needed): `.\update_earth.ps1 -Login`
- Reuse current shared images without downloading NOAA: `.\update_earth.ps1 -ReuseCurrent`
- Force full NOAA download and re-render: `.\update_earth.ps1 -Force`
- Profiled + verbose diagnostic run: `.\update_earth.ps1 -d`

## Notes

- Shared canonical outputs and cross-OS alias links live under `D:\Live Earth` (`.links\vibranium` and `.links\rawhide`).
- Always open a new shell after changing User `PATH` so `jpegtran.exe` is visible to both interactive runs and Scheduled Tasks.
- If `LiveEarth.Profile.dll` cannot be built or loaded, `-Profile`/`-d` falls back gracefully to PowerShell-host-only CPU/memory reporting.
