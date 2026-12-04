param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

if (-not [Environment]::Is64BitProcess -or $PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Build LiveEarth.DesktopWallpaper.dll from 64-bit Windows PowerShell 5.1 (powershell.exe).'
}

$SourcePath = Join-Path $PSScriptRoot 'LiveEarth.DesktopWallpaper.cs'
$OutputPath = Join-Path $PSScriptRoot 'LiveEarth.DesktopWallpaper.dll'

if (-not [IO.File]::Exists($SourcePath)) {
    throw "DesktopWallpaper interop source file not found: $SourcePath"
}

if ([IO.File]::Exists($OutputPath) -and -not $Force) {
    throw "Interop assembly already exists: $OutputPath`nRe-run with -Force to rebuild it."
}

$UniqueSuffix  = "$PID.$([Guid]::NewGuid().ToString('N'))"
$StagingDir    = Join-Path $PSScriptRoot ".build.LiveEarth.DesktopWallpaper.$UniqueSuffix"
$TemporaryPath = Join-Path $StagingDir 'LiveEarth.DesktopWallpaper.dll'
$BackupPath    = "$OutputPath.bak.$UniqueSuffix"

try {
    [IO.Directory]::CreateDirectory($StagingDir) | Out-Null

    Write-Host "[+] Compiling LiveEarth DesktopWallpaper + JPEG-header interop assembly from $SourcePath..."
    $Stopwatch = [Diagnostics.Stopwatch]::StartNew()

    Add-Type `
        -Path $SourcePath `
        -OutputAssembly $TemporaryPath `
        -OutputType Library `
        -ErrorAction Stop

    $Stopwatch.Stop()

    if (-not [IO.File]::Exists($TemporaryPath)) {
        throw "Compilation completed without creating the expected DLL: $TemporaryPath"
    }

    $AssemblyName = [Reflection.AssemblyName]::GetAssemblyName($TemporaryPath)
    if ([string]::IsNullOrWhiteSpace($AssemblyName.FullName)) {
        throw 'Compiled DLL does not contain a valid .NET assembly identity.'
    }

    if ([IO.File]::Exists($OutputPath)) {
        # .NET Framework's File.Replace() does not reliably accept a null
        # backup path. Use a unique sibling backup so the replacement remains
        # an atomic same-volume operation, then remove the backup after the
        # new assembly has been installed successfully.
        [IO.File]::Replace($TemporaryPath, $OutputPath, $BackupPath)
        if ([IO.File]::Exists($BackupPath)) {
            [IO.File]::Delete($BackupPath)
        }
    }
    else {
        [IO.File]::Move($TemporaryPath, $OutputPath)
    }

    $File = [IO.FileInfo]::new($OutputPath)
    $Hash = (Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash

    Write-Host "[+] Source:    $SourcePath"
    Write-Host "[+] Installed: $OutputPath"
    Write-Host "[+] Assembly:  $($AssemblyName.FullName)"
    Write-Host ("[+] Size:      {0} bytes" -f $File.Length)
    Write-Host "[+] SHA-256:   $Hash"
    Write-Host ("[+] Build:     {0:N4} s" -f $Stopwatch.Elapsed.TotalSeconds)
    Write-Host '[+] Expected types: LiveEarthV41.DesktopWallpaperApi, LiveEarthV41.JpegHeaderApi'
    Write-Host '[+] Done. update_earth.ps1 can now load the precompiled DesktopWallpaper + JPEG-header interop.'
}
finally {
    if ([IO.Directory]::Exists($StagingDir)) {
        try { [IO.Directory]::Delete($StagingDir, $true) } catch { }
    }
    if ([IO.File]::Exists($BackupPath)) {
        try { [IO.File]::Delete($BackupPath) } catch { }
    }
}