# Windows Live Earth Wallpaper Bundle

## Files

- `update_earth.ps1` — Fetches the latest timestamped `10848x10848` GOES-19 full-disk GeoColor frame from the NOAA NESDIS CDN, performs a guarded lossless JPEG pre-crop (`7248x4096+0+128`), renders left close (`1920x1080`) and right wide (`1920x1080`) monitor views via ImageMagick, validates JPEG geometry and render quality, publishes canonical files under `D:\Live Earth`, updates microsecond cache-busting aliases for `vibranium` and retargets stored aliases for `rawhide`, and applies per-monitor desktop and lock-screen wallpapers via `DesktopWallpaper` COM interop.
- `LiveEarth.Profile.dll` — Precompiled native profiler assembly used with `-d` / `-Profile` to capture per-phase timing and child-process CPU, memory, and I/O metrics.
- `LiveEarth.DesktopWallpaper.dll` — Precompiled `DesktopWallpaper` COM interop and JPEG header geometry helper assembly used for two-screen routing and EOI (`0xFF 0xD9`) marker validation.
- `logs\update.log` & `logs\status.json` — Run logs and structured status telemetry written under `$HOME\.scripts\Live_Earth\logs`.

## Dependencies & Installation

- `curl.exe` — Built into Windows (`C:\Windows\system32\curl.exe`); used to query NOAA directory listings and download full-disk GeoColor JPEG frames.
- `magick.exe` (`ImageMagick.Q16-HDRI`) — Installed via `winget` as an MSIX package and exposed through the `WindowsApps` execution alias (`%LOCALAPPDATA%\Microsoft\WindowsApps\magick.exe`).
  - Install: `winget install --id ImageMagick.Q16-HDRI --exact`
  - Upgrade: `winget upgrade --id ImageMagick.Q16-HDRI --exact`
- `jpegtran.exe` (`libjpeg-turbo.libjpeg-turbo.VC`) — Installed via `winget` (NSIS installer) to `C:\libjpeg-turbo64\bin\jpegtran.exe`. Keep `C:\libjpeg-turbo64` in its default location (moving it breaks the NSIS uninstaller) and ensure `C:\libjpeg-turbo64\bin` is on User `PATH`.
  - Install: `winget install --id libjpeg-turbo.libjpeg-turbo.VC --exact`
  - Upgrade: `winget upgrade --id libjpeg-turbo.libjpeg-turbo.VC --exact --include-unknown`
  - Note: If an in-place upgrade returns exit code `2` after uninstalling, run `winget install --id libjpeg-turbo.libjpeg-turbo.VC --exact` afterward.

## Initial Setup

1. Place the bundle in `$HOME\.scripts\Live_Earth`.
2. Install external dependencies via `winget` and add `C:\libjpeg-turbo64\bin` to User `PATH`:

   winget install --id ImageMagick.Q16-HDRI --exact
   winget install --id libjpeg-turbo.libjpeg-turbo.VC --exact

3. Open a **new** PowerShell 7 window and verify all three tools resolve:

   Get-Command curl.exe, magick.exe, jpegtran.exe
   magick.exe -version | Select-Object -First 1
   jpegtran.exe -v 2>&1 | Select-Object -First 1

4. Run a forced diagnostic fetch to validate end-to-end execution:

   Update-Earth -d -f

## Notes

- Always open a new PowerShell session after modifying User `PATH` so `jpegtran.exe` is visible to both interactive shells and scheduled runs.
- Shared canonical outputs and alias links live under `D:\Live Earth` (`.links\vibranium` and `.links\rawhide`).