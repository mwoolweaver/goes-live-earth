param(
    [switch]$Login,
    [switch]$Force,
    [switch]$ReuseCurrent,
    [switch]$ProbeMonitors,
    [Alias('Profile', 'p')][switch]$EnableProfile,
    [Alias('v', 'Verbose')][switch]$VerboseMode,
    [Alias('d', 'Debug')][switch]$DiagnosticMode,
    [Alias('h')][switch]$Help,
    [switch]$InternalProfileWorker,
    [string]$InternalProfileControlDir
)

# Production script: -Profile/-p is a permanent diagnostic mode.
# -Debug/-d is a convenience switch that enables both -Profile and -Verbose.
# -Profile/-d uses precompiled Windows Job Object accounting when LiveEarth.Profile.dll is available.
# Diagnostics must remain observational and preserve normal execution semantics.
# Production optimizations: precompiled JPEG header geometry + one-process independent paired quality analysis.
$ErrorActionPreference = 'Stop'

if ($Help) {
    @'
Usage: update_earth.ps1 [-Login | -ReuseCurrent | -ProbeMonitors] [-Force] [-Profile] [-Verbose] [-Debug]

Modes:
  no mode           Fetch latest NOAA frame and apply wallpapers
  -Login            Login-time refresh; reuse if already applied
  -ReuseCurrent     Force reuse of current shared images; no NOAA download
  -ProbeMonitors    Print Windows monitor routing and exit

Options:
  -Force            Force full NOAA download/render even if frame is unchanged
  -Profile, -p      Time phases and report whole-process-tree resource telemetry
  -Verbose, -v      Show additional diagnostic details
  -Debug, -d        Enable both profiling and verbose diagnostics
  -Help, -h         Show this help
'@ | Write-Host
    exit 0
}

if (-not [Environment]::Is64BitProcess -or $PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Run update_earth.ps1 with 64-bit Windows PowerShell 5.1 (powershell.exe); WinRT lock-screen updates and Job Object child profiling require Desktop edition.'
}

$ModeCount = 0
foreach ($ModeSwitch in @($Login, $ReuseCurrent, $ProbeMonitors)) {
    if ($ModeSwitch.IsPresent) { $ModeCount++ }
}
if ($ModeCount -gt 1) {
    throw 'Use at most one mode option: -Login, -ReuseCurrent, or -ProbeMonitors.'
}

$Mode = if ($ProbeMonitors) { 'probe' } elseif ($ReuseCurrent) { 'reuse' } elseif ($Login) { 'login' } else { 'fetch' }
if ($Force -and $Mode -ne 'fetch') {
    throw '-Force can only be used in normal fetch mode.'
}

$VerboseEnabled = $VerboseMode.IsPresent -or $DiagnosticMode.IsPresent
$ProfileEnabled = $EnableProfile.IsPresent -or $DiagnosticMode.IsPresent
$ProfileRows = [System.Collections.Generic.List[object]]::new()
$ProfileTotalStopwatch = $null
$ProfileProcessStartUserSeconds = 0.0
$ProfileProcessStartSystemSeconds = 0.0
$ProfileNetworkBytes = 0L
$ProfileDidRender = $false

# Live Earth wallpaper - Windows 10 / dual monitor

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

$TargetDir     = 'D:\Live Earth'
$AliasDir      = Join-Path $TargetDir '.links\vibranium'
$OtherAliasDir = Join-Path $TargetDir '.links\rawhide'

$SourceCanonical = Join-Path $TargetDir 'source.jpg'
$LeftCanonical   = Join-Path $TargetDir 'left.png'
$RightCanonical  = Join-Path $TargetDir 'right.png'

$NoaaDirUrl = 'https://cdn.star.nesdis.noaa.gov/GOES19/ABI/FD/GEOCOLOR/'

# Windows monitor assignment is determined dynamically each run by sorting
# IDesktopWallpaper monitor RECT.Left coordinates from left to right.

# Lossless JPEG coefficient pre-crop used only as a per-run render accelerator.
# The extra right/bottom guard blocks are required to preserve libjpeg's edge
# context; canonical 8-bit sRGB RGB output was verified byte-for-byte identical
# to rendering directly from the full NOAA source. source.jpg itself remains the
# complete original NOAA frame and is still what gets published canonically.
$JpegTranExe              = 'jpegtran.exe'
$JpegPreCrop              = '7248x4096+0+128'
$ExpectedPreCropGeometry  = '7248x4096'
$PreCropRightCrop         = '7232x4068+0+10'
$PreCropLeftCrop          = '2400x1350+2416+1369'

$OutputSize            = '1920x1080'
$ExpectedSourceGeometry = '10848x10848'
$ExpectedOutputGeometry = $OutputSize
$NoaaSourceNamePattern  = "[0-9]{11}_GOES19-ABI-FD-GEOCOLOR-$ExpectedSourceGeometry[.]jpg"
$NoaaSourceNameRegex    = "^$NoaaSourceNamePattern$"
$MinSourceBytes         = 100000L

$ResizeFilter                   = 'Lanczos'
$OutputUnsharp                  = '0x0.75'
$ImageDepth                     = 8
$PngCompressionLevel            = 0
$PngCompressionFilter           = 0
$ImageMagickRenderThreadLimit    = 8
$ImageMagickQualityThreadLimit   = 4
$ImageMagickRenderSetIdentifyLimit = 2
$ImageMagickReuseIdentifyLimit   = 1
$OpenMpRenderProcBind            = 'close'
$OpenMpRenderPlaces              = 'cores'
$OpenMpRenderWaitPolicy          = 'passive'
$QualitySampleFormat             = 'ppm'

# NOAA/STAR missing-data fill artifact detector.
$BadFillColor                       = '#8CBEF9'
$QualitySampleSize                  = 256
$RejectBadPixelCount                = 100
$BadFillFuzzPercent                 = '1%'
$RejectBadComponentArea             = 64
$RejectBadComponentMinWidth         = 8
$RejectBadComponentMinHeight        = 8
$RejectBadComponentDensityPercent   = 75

# Persistent diagnostics. The launcher runs hidden, so these files are the only
# record of login and scheduled runs. Logging is best-effort and never changes
# the outcome of an update.
$StateDir                   = Join-Path $PSScriptRoot 'logs'
$LogPath                    = Join-Path $StateDir 'update.log'
$StatusPath                 = Join-Path $StateDir 'status.json'
$LogMaxBytes                = 1MB

# Login runs wait for the desktop to be usable (Explorer running and both
# monitors routable) instead of sleeping for a fixed time.
$DesktopReadyTimeoutSeconds = 90

# Shared source metadata only: this records which exact NOAA archive filename
# source.jpg/left.png/right.png were built from. Per-OS applied tracking stays
# exclusively in each OS's .last-applied file.
$SourceNameCanonical = Join-Path $TargetDir '.source-name'
$AppliedMarker        = Join-Path $AliasDir '.last-applied'
$OtherAppliedMarker   = Join-Path $OtherAliasDir '.last-applied'

# All per-run mutable state lives here.
$Run = [pscustomobject]@{
    Epoch                = $null
    TempFile             = $null
    PreCropCandidate     = $null
    LeftSampleCandidate  = $null
    RightSampleCandidate = $null
    LeftCandidate        = $null
    RightCandidate       = $null
    SourceNameCandidate  = $null
    RunDir               = $null
    CurrentSourceName    = $null
    LeftWallpaper        = $null
    RightWallpaper       = $null
    LeftAliasCreated     = $false
    RightAliasCreated    = $false
    ApplyStarted         = $false
    ResultKind           = 'fetch'
}

# -----------------------------------------------------------------------------
# Small helpers
# -----------------------------------------------------------------------------

function Write-LogLine {
    param(
        [Parameter(Mandatory)][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )

    # Logging must never change the outcome of an update, so failures are swallowed.
    try {
        [IO.Directory]::CreateDirectory($StateDir) | Out-Null
        if ([IO.File]::Exists($LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt $LogMaxBytes) {
            $Previous = "$LogPath.1"
            Remove-IfExistsBestEffort -Path $Previous
            [IO.File]::Move($LogPath, $Previous)
        }
        $Stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $Line  = "$Stamp [$Level] (pid $PID) $Message" + [Environment]::NewLine
        [IO.File]::AppendAllText($LogPath, $Line, [Text.UTF8Encoding]::new($false))
    }
    catch {
        # Deliberately silent.
    }
}

function Write-Info {
    param([Parameter(Mandatory)][string]$Message)
    Write-LogLine -Level 'INFO' -Message $Message
    Write-Host "[+] $Message"
}

function Write-VerboseLine {
    param([Parameter(Mandatory)][string]$Message)
    # Verbose lines always go to the log; the console shows them only with -Verbose.
    Write-LogLine -Level 'VERBOSE' -Message $Message
    if ($VerboseEnabled) { Write-Host "[v] $Message" }
}

function Write-WarnLine {
    param([Parameter(Mandatory)][string]$Message)
    Write-LogLine -Level 'WARN' -Message $Message
    [Console]::Error.WriteLine("[!] $Message")
}

function Invoke-ProfiledPhase {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action
    )

    if (-not $ProfileEnabled) {
        return & $Action
    }

    $Stopwatch = [Diagnostics.Stopwatch]::StartNew()
    try {
        return & $Action
    }
    finally {
        $Stopwatch.Stop()
        [void]$ProfileRows.Add([pscustomobject]@{
            Phase   = $Name
            Seconds = $Stopwatch.Elapsed.TotalSeconds
        })
    }
}

function Format-MiB {
    param([Parameter(Mandatory)][long]$Bytes)
    return ('{0:N3} MiB' -f ($Bytes / 1MB))
}

function Format-Count {
    param([Parameter(Mandatory)][UInt64]$Value)
    return ('{0:N0}' -f $Value)
}

function Write-ProfileWorkerHandoff {
    param([Parameter(Mandatory)][double]$TotalSeconds)

    if (-not $InternalProfileWorker) { return }
    if ([string]::IsNullOrWhiteSpace($InternalProfileControlDir)) {
        throw 'Internal profile worker is missing its control directory.'
    }

    $HandoffPath = Join-Path $InternalProfileControlDir 'worker-profile.json'
    $TemporaryPath = "$HandoffPath.new.$PID"
    $Payload = [pscustomobject]@{
        TotalSeconds = $TotalSeconds
        NetworkBytes = [long]$ProfileNetworkBytes
        DidRender    = [bool]$ProfileDidRender
    }
    $Json = $Payload | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($TemporaryPath, $Json, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($TemporaryPath, $HandoffPath)
}

function Wait-ForProfileWorkerSnapshot {
    param([Parameter(Mandatory)][double]$TotalSeconds)

    if (-not $InternalProfileWorker) { return }

    Write-ProfileWorkerHandoff -TotalSeconds $TotalSeconds

    $ReadyPath = Join-Path $InternalProfileControlDir 'snapshot-ready'
    $AckPath = Join-Path $InternalProfileControlDir 'snapshot-ack'
    [IO.File]::WriteAllText($ReadyPath, 'ready', [Text.Encoding]::ASCII)

    # The controller snapshots Job Object accounting while this worker is parked,
    # so resource CPU matches the same end point as Production profile TOTAL.
    # Never hang indefinitely if the controller disappears.
    $Wait = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($AckPath)) {
        if ($Wait.Elapsed.TotalSeconds -gt 30) {
            Write-WarnLine 'Native profile controller did not acknowledge the resource snapshot; continuing without blocking.'
            break
        }
        [Threading.Thread]::Sleep(2)
    }
}

function Write-FallbackResourceSummary {
    param([Parameter(Mandatory)][double]$TotalSeconds)

    if (-not $ProfileEnabled) { return }

    # Fallback only.  This path is used if the precompiled native profiler DLL
    # is absent/unloadable.  Normal -Profile/-d uses Job Object accounting in
    # the controller and reports the complete process tree instead.
    $Process = [Diagnostics.Process]::GetCurrentProcess()
    $Process.Refresh()

    $UserSeconds = [Math]::Max(
        0.0,
        $Process.UserProcessorTime.TotalSeconds - $ProfileProcessStartUserSeconds
    )
    $SystemSeconds = [Math]::Max(
        0.0,
        $Process.PrivilegedProcessorTime.TotalSeconds - $ProfileProcessStartSystemSeconds
    )
    $TotalCpuSeconds = $UserSeconds + $SystemSeconds
    $AverageCpuPercent = if ($TotalSeconds -gt 0.0) {
        ($TotalCpuSeconds / $TotalSeconds) * 100.0
    }
    else {
        0.0
    }

    Write-Host ''
    Write-Host 'Resource profile'
    Write-Host '================'
    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f 'PowerShell host CPU - user:', $UserSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f 'PowerShell host CPU - kernel:', $SystemSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f 'PowerShell host CPU - total:', $TotalCpuSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,7:N1} %" -f 'PowerShell host CPU utilization:', $AverageCpuPercent)
    Write-Host ("[RESOURCE] {0,-35} {1,12}" -f 'PowerShell peak working set:', (Format-MiB -Bytes $Process.PeakWorkingSet64))

    if ($ProfileNetworkBytes -gt 0) {
        Write-Host ("[RESOURCE] {0,-35} {1,12} ({2} bytes)" -f `
            'NOAA bytes downloaded:', `
            (Format-MiB -Bytes $ProfileNetworkBytes), `
            $ProfileNetworkBytes)
    }

    Write-Host ("[RESOURCE] {0,-35} {1}" -f `
        'Detailed child rusage:', `
        'unavailable (LiveEarth.Profile.dll not active)')
}

function Write-ProfileSummary {
    param([Parameter(Mandatory)][double]$TotalSeconds)

    if (-not $ProfileEnabled) { return }

    $Accounted = 0.0
    foreach ($Row in $ProfileRows) {
        $Accounted += [double]$Row.Seconds
    }
    $Unaccounted = [Math]::Max(0.0, $TotalSeconds - $Accounted)

    if ($InternalProfileWorker) {
        # Freeze the worker here while the parent snapshots Job Object CPU/I/O.
        # This intentionally happens before summary formatting so the native
        # resource totals and Production profile TOTAL share the same endpoint.
        Wait-ForProfileWorkerSnapshot -TotalSeconds $TotalSeconds
    }

    Write-Host ''
    Write-Host 'Production profile'
    Write-Host '=================='
    foreach ($Row in $ProfileRows) {
        Write-Host ("[PROFILE] {0,-35} {1,8:N3} s" -f ($Row.Phase + ':'), $Row.Seconds)
    }
    Write-Host ('-' * 56)
    Write-Host ("[PROFILE] {0,-35} {1,8:N3} s" -f 'Accounted phases:', $Accounted)
    Write-Host ("[PROFILE] {0,-35} {1,8:N3} s" -f 'Unaccounted/orchestration:', $Unaccounted)
    Write-Host ("[PROFILE] {0,-35} {1,8:N3} s" -f 'TOTAL:', $TotalSeconds)

    if (-not $InternalProfileWorker) {
        Write-FallbackResourceSummary -TotalSeconds $TotalSeconds
    }
}

function ConvertTo-ProcessArgument {
    param([Parameter(Mandatory)][string]$Value)

    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }

    $Builder = New-Object Text.StringBuilder
    [void]$Builder.Append('"')
    $Backslashes = 0

    foreach ($Char in $Value.ToCharArray()) {
        if ($Char -eq '\') {
            $Backslashes++
            continue
        }
        if ($Char -eq '"') {
            [void]$Builder.Append(('\' * ($Backslashes * 2 + 1)))
            [void]$Builder.Append('"')
            $Backslashes = 0
            continue
        }
        if ($Backslashes -gt 0) {
            [void]$Builder.Append(('\' * $Backslashes))
            $Backslashes = 0
        }
        [void]$Builder.Append($Char)
    }

    if ($Backslashes -gt 0) {
        [void]$Builder.Append(('\' * ($Backslashes * 2)))
    }
    [void]$Builder.Append('"')
    return $Builder.ToString()
}

# Build missing or stale interop DLLs on demand by delegating to their sibling
# build_*.ps1 scripts. Normal runs with up-to-date DLLs pay only timestamp checks.
function Ensure-PrecompiledInteropAssembly {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$DllPath,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$BuildScriptPath
    )

    $GetBuildReason = {
        $DllExists         = Test-RegularNonReparseFile -Path $DllPath
        $SourceExists      = Test-RegularNonReparseFile -Path $SourcePath
        $BuildScriptExists = Test-RegularNonReparseFile -Path $BuildScriptPath

        if (-not $DllExists) {
            if (-not $SourceExists) {
                throw "$Label assembly is missing and source file was not found: $SourcePath"
            }
            return 'missing'
        }

        if ($SourceExists) {
            $DllUtc    = [IO.File]::GetLastWriteTimeUtc($DllPath)
            $SourceUtc = [IO.File]::GetLastWriteTimeUtc($SourcePath)
            $BuildUtc  = if ($BuildScriptExists) {
                [IO.File]::GetLastWriteTimeUtc($BuildScriptPath)
            }
            else {
                [DateTime]::MinValue
            }

            if ($SourceUtc -gt $DllUtc) {
                return 'source is newer than DLL'
            }
            if ($BuildUtc -gt $DllUtc) {
                return 'build script is newer than DLL'
            }
        }

        return $null
    }

    # Fast path: skip locking when the DLL already exists and is up to date.
    $BuildReason = & $GetBuildReason
    if (-not $BuildReason) { return $false }

    if (-not (Test-RegularNonReparseFile -Path $BuildScriptPath)) {
        throw "$Label assembly needs rebuild ($BuildReason), but build script was not found: $BuildScriptPath"
    }

    $BuildMutex = [System.Threading.Mutex]::new($false, 'Local\UpdateEarthInteropBuild')
    $BuildLockTaken = $false
    try {
        try {
            $BuildLockTaken = $BuildMutex.WaitOne([TimeSpan]::FromSeconds(60))
        }
        catch [System.Threading.AbandonedMutexException] {
            $BuildLockTaken = $true
        }

        if (-not $BuildLockTaken) {
            throw "Timed out waiting for interop build lock while rebuilding $Label assembly."
        }

        # Re-check under the lock in case another process already rebuilt it.
        $BuildReason = & $GetBuildReason
        if (-not $BuildReason) { return $false }

        Write-VerboseLine "Rebuilding $Label assembly ($BuildReason): $BuildScriptPath"

        $BuildArgs = @{}
        $BuildCommand = Get-Command -Name $BuildScriptPath -ErrorAction Stop
        if ($BuildCommand.Parameters.ContainsKey('Force')) {
            $BuildArgs['Force'] = $true
        }

        $global:LASTEXITCODE = 0
        $BuildOutput = @(& $BuildScriptPath @BuildArgs *>&1)

        foreach ($Entry in $BuildOutput) {
            if ($Entry -is [System.Management.Automation.ErrorRecord]) {
                throw $Entry
            }
            if ($Entry -is [System.Management.Automation.WarningRecord]) {
                Write-WarnLine "[$Label build] $($Entry.Message)"
                continue
            }
            $Line = ([string]$Entry).Trim()
            if ($Line.Length -gt 0) {
                Write-VerboseLine "[$Label build] $Line"
            }
        }

        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            throw "$Label build script '$BuildScriptPath' failed with exit code $LASTEXITCODE."
        }

        if (-not (Test-RegularNonReparseFile -Path $DllPath)) {
            throw "$Label build script completed without producing: $DllPath"
        }

        Write-VerboseLine "Rebuilt $Label assembly successfully: $DllPath"
        return $true
    }
    finally {
        if ($BuildLockTaken) {
            try { $BuildMutex.ReleaseMutex() | Out-Null } catch { }
        }
        $BuildMutex.Dispose()
    }
}

function Initialize-NativeProfileInterop {
    if ('LiveEarth.Profile.JobProfiler' -as [type]) { return $true }

    $AssemblyPath = Join-Path $PSScriptRoot 'LiveEarth.Profile.dll'
    $SourcePath   = Join-Path $PSScriptRoot 'LiveEarth.Profile.cs'
    $BuildScript  = Join-Path $PSScriptRoot 'build_profile_interop.ps1'

    try {
        [void](Ensure-PrecompiledInteropAssembly `
            -Label 'Native profile' `
            -DllPath $AssemblyPath `
            -SourcePath $SourcePath `
            -BuildScriptPath $BuildScript)
    }
    catch {
        Write-WarnLine "Could not build native profile assembly: $($_.Exception.Message)"
        if (-not (Test-RegularNonReparseFile -Path $AssemblyPath)) {
            Write-WarnLine 'Falling back to PowerShell-host-only resource telemetry.'
            return $false
        }
        Write-WarnLine 'Continuing with existing native profile assembly.'
    }

    if (-not (Test-RegularNonReparseFile -Path $AssemblyPath)) {
        Write-WarnLine "Native profile assembly is missing: $AssemblyPath"
        Write-WarnLine 'Falling back to PowerShell-host-only resource telemetry.'
        return $false
    }

    try {
        [void][Reflection.Assembly]::LoadFrom($AssemblyPath)
    }
    catch {
        Write-WarnLine "Could not load native profile assembly '$AssemblyPath': $($_.Exception.Message)"
        Write-WarnLine 'Falling back to PowerShell-host-only resource telemetry.'
        return $false
    }

    if (-not ('LiveEarth.Profile.JobProfiler' -as [type])) {
        Write-WarnLine "Native profile assembly loaded without expected type LiveEarth.Profile.JobProfiler: $AssemblyPath"
        Write-WarnLine 'Falling back to PowerShell-host-only resource telemetry.'
        return $false
    }

    Write-VerboseLine "Loaded precompiled native profiler assembly: $AssemblyPath"
    return $true
}

function Get-ProfileWorkerExecutable {
    $CurrentExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $CurrentName = [IO.Path]::GetFileName($CurrentExe)

    if ($CurrentName -ieq 'powershell_ise.exe') {
        $WorkerExe = Join-Path ([IO.Path]::GetDirectoryName($CurrentExe)) 'powershell.exe'
    }
    else {
        $WorkerExe = $CurrentExe
    }

    if (-not [IO.File]::Exists($WorkerExe)) {
        throw "Command-line PowerShell host executable not found: $WorkerExe"
    }
    return $WorkerExe
}

function Get-NativeProfileWorkerArguments {
    param([Parameter(Mandatory)][string]$ControlDir)

    $Arguments = New-Object System.Collections.Generic.List[string]
    foreach ($Argument in @(
        '-NoLogo',
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $PSCommandPath,
        '-InternalProfileWorker',
        '-InternalProfileControlDir', $ControlDir,
        '-EnableProfile'
    )) {
        [void]$Arguments.Add([string]$Argument)
    }

    if ($VerboseEnabled) { [void]$Arguments.Add('-VerboseMode') }
    if ($Force) { [void]$Arguments.Add('-Force') }

    switch ($Mode) {
        'login' { [void]$Arguments.Add('-Login') }
        'reuse' { [void]$Arguments.Add('-ReuseCurrent') }
        'probe' { [void]$Arguments.Add('-ProbeMonitors') }
    }

    return $Arguments.ToArray()
}

function Write-NativeChildResourceRows {
    param(
        [Parameter(Mandatory)]$ProcessStats,
        [Parameter(Mandatory)][string]$Label
    )

    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f ($Label + ' CPU:'), [double]$ProcessStats.TotalCpuSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,12}" -f ($Label + ' peak working set:'), (Format-MiB -Bytes ([long]$ProcessStats.PeakWorkingSetBytes)))
    Write-Host ("[RESOURCE] {0,-35} {1,12}" -f ($Label + ' page faults:'), (Format-Count -Value ([UInt64]$ProcessStats.PageFaultCount)))
    Write-Host ("[RESOURCE] {0,-35} {1} / {2} / {3}" -f `
        ($Label + ' I/O ops (r/w/o):'), `
        (Format-Count -Value ([UInt64]$ProcessStats.ReadOperationCount)), `
        (Format-Count -Value ([UInt64]$ProcessStats.WriteOperationCount)), `
        (Format-Count -Value ([UInt64]$ProcessStats.OtherOperationCount)))
    Write-Host ("[RESOURCE] {0,-35} {1} / {2} / {3}" -f `
        ($Label + ' I/O bytes (r/w/o):'), `
        (Format-Count -Value ([UInt64]$ProcessStats.ReadTransferBytes)), `
        (Format-Count -Value ([UInt64]$ProcessStats.WriteTransferBytes)), `
        (Format-Count -Value ([UInt64]$ProcessStats.OtherTransferBytes)))
}

function Write-NativeResourceSummary {
    param(
        [Parameter(Mandatory)]$JobStats,
        [Parameter(Mandatory)]$WorkerProfile
    )

    $TotalSeconds = [double]$WorkerProfile.TotalSeconds
    $TotalCpuSeconds = [double]$JobStats.TotalCpuSeconds
    $AverageCpuPercent = if ($TotalSeconds -gt 0.0) {
        ($TotalCpuSeconds / $TotalSeconds) * 100.0
    }
    else {
        0.0
    }

    $Processes = @($JobStats.Processes)
    $PowerShellProcess = @(
        $Processes |
        Where-Object { $_.ImageName -ieq 'powershell.exe' -or $_.ImageName -ieq 'pwsh.exe' } |
        Sort-Object PeakWorkingSetBytes -Descending
    ) | Select-Object -First 1

    $JpegTranProcess = @(
        $Processes |
        Where-Object { $_.ImageName -ieq 'jpegtran.exe' } |
        Sort-Object TotalCpuSeconds -Descending
    ) | Select-Object -First 1

    # Production uses short magick.exe validation/quality processes, plus the
    # combined render when fetching a new frame. Select the heaviest magick.exe
    # process and label it according to whether the render phase ran.
    $MagickProcess = @(
        $Processes |
        Where-Object { $_.ImageName -ieq 'magick.exe' } |
        Sort-Object TotalCpuSeconds -Descending
    ) | Select-Object -First 1

    Write-Host ''
    Write-Host 'Resource profile'
    Write-Host '================'
    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f 'Whole-update CPU - user:', [double]$JobStats.UserSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f 'Whole-update CPU - kernel:', [double]$JobStats.KernelSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,8:N3} s" -f 'Whole-update CPU - total:', $TotalCpuSeconds)
    Write-Host ("[RESOURCE] {0,-35} {1,7:N1} %" -f 'Average CPU utilization:', $AverageCpuPercent)

    if ($PowerShellProcess) {
        Write-Host ("[RESOURCE] {0,-35} {1,12}" -f `
            'PowerShell peak working set:', `
            (Format-MiB -Bytes ([long]$PowerShellProcess.PeakWorkingSetBytes)))
    }

    if ([long]$WorkerProfile.NetworkBytes -gt 0) {
        Write-Host ("[RESOURCE] {0,-35} {1,12} ({2} bytes)" -f `
            'NOAA bytes downloaded:', `
            (Format-MiB -Bytes ([long]$WorkerProfile.NetworkBytes)), `
            ([long]$WorkerProfile.NetworkBytes))
    }

    Write-Host ("[RESOURCE] {0,-35} {1,12}" -f `
        'Whole-update page faults:', `
        (Format-Count -Value ([UInt64]$JobStats.PageFaultCount)))
    Write-Host ("[RESOURCE] {0,-35} {1} / {2} / {3}" -f `
        'Whole-update I/O ops (r/w/o):', `
        (Format-Count -Value ([UInt64]$JobStats.ReadOperationCount)), `
        (Format-Count -Value ([UInt64]$JobStats.WriteOperationCount)), `
        (Format-Count -Value ([UInt64]$JobStats.OtherOperationCount)))
    Write-Host ("[RESOURCE] {0,-35} {1} / {2} / {3}" -f `
        'Whole-update I/O bytes (r/w/o):', `
        (Format-Count -Value ([UInt64]$JobStats.ReadTransferBytes)), `
        (Format-Count -Value ([UInt64]$JobStats.WriteTransferBytes)), `
        (Format-Count -Value ([UInt64]$JobStats.OtherTransferBytes)))

    if ($JpegTranProcess) {
        Write-NativeChildResourceRows -ProcessStats $JpegTranProcess -Label 'jpegtran'
    }
    if ($MagickProcess) {
        $MagickLabel = if ([bool]$WorkerProfile.DidRender) {
            'ImageMagick render'
        }
        else {
            'ImageMagick identify'
        }
        Write-NativeChildResourceRows -ProcessStats $MagickProcess -Label $MagickLabel
    }

    $PeakObservedChild = 0L
    foreach ($ProcessStats in @($JpegTranProcess, $MagickProcess)) {
        if ($null -ne $ProcessStats -and [long]$ProcessStats.PeakWorkingSetBytes -gt $PeakObservedChild) {
            $PeakObservedChild = [long]$ProcessStats.PeakWorkingSetBytes
        }
    }
    if ($PeakObservedChild -gt 0) {
        Write-Host ("[RESOURCE] {0,-35} {1,12}" -f `
            'Peak observed child working set:', `
            (Format-MiB -Bytes $PeakObservedChild))
    }

    if ([UInt64]$JobStats.PeakJobMemoryBytes -gt 0) {
        Write-Host ("[RESOURCE] {0,-35} {1,12}" -f `
            'Peak aggregate job memory:', `
            (Format-MiB -Bytes ([long]$JobStats.PeakJobMemoryBytes)))
    }

    # Windows exposes total page faults here, not Linux's major/minor split.
    # There is likewise no comparably cheap Win32 voluntary/involuntary context
    # switch pair, so those Rawhide-only rows are intentionally not fabricated.
}

function Enter-NativeProfileWorkerGate {
    if (-not $InternalProfileWorker) { return }
    if ([string]::IsNullOrWhiteSpace($InternalProfileControlDir)) {
        throw 'Internal profile worker requires -InternalProfileControlDir.'
    }
    if (-not [IO.Directory]::Exists($InternalProfileControlDir)) {
        throw "Internal profile control directory does not exist: $InternalProfileControlDir"
    }

    $ReadyPath = Join-Path $InternalProfileControlDir 'ready'
    $GoPath = Join-Path $InternalProfileControlDir 'go'
    [IO.File]::WriteAllText($ReadyPath, 'ready', [Text.Encoding]::ASCII)

    $Wait = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($GoPath)) {
        if ($Wait.Elapsed.TotalSeconds -gt 30) {
            throw 'Timed out waiting for native profile controller start signal.'
        }
        [Threading.Thread]::Sleep(2)
    }
}

function Invoke-NativeProfileController {
    $ControlDir = Join-Path ([IO.Path]::GetTempPath()) ("LiveEarth-Profile-{0}-{1}" -f $PID, [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($ControlDir) | Out-Null

    $Profiler = $null
    $Worker = $null
    $SnapshotStats = $null
    $WorkerProfile = $null

    try {
        $Profiler = [LiveEarth.Profile.JobProfiler]::new()
        $WorkerExe = Get-ProfileWorkerExecutable
        $WorkerArguments = Get-NativeProfileWorkerArguments -ControlDir $ControlDir

        $Psi = [Diagnostics.ProcessStartInfo]::new()
        $Psi.FileName = $WorkerExe
        $Psi.UseShellExecute = $false
        $Psi.CreateNoWindow = $false
        $Psi.Arguments = (($WorkerArguments | ForEach-Object {
            ConvertTo-ProcessArgument -Value ([string]$_)
        }) -join ' ')

        Write-VerboseLine "Native profile worker host: $WorkerExe"
        Write-VerboseLine "Native profile control directory: $ControlDir"

        $Worker = [Diagnostics.Process]::Start($Psi)
        if (-not $Worker) { throw 'Could not start native profile worker.' }

        # The worker is parked before its production stopwatch/mutex/dependencies.
        # Assigning it here guarantees all later native descendants inherit the job.
        $Profiler.AssignProcess($Worker.Handle)

        $ReadyPath = Join-Path $ControlDir 'ready'
        $GoPath = Join-Path $ControlDir 'go'
        $SnapshotReadyPath = Join-Path $ControlDir 'snapshot-ready'
        $SnapshotAckPath = Join-Path $ControlDir 'snapshot-ack'
        $HandoffPath = Join-Path $ControlDir 'worker-profile.json'

        $ReadyWait = [Diagnostics.Stopwatch]::StartNew()
        while (-not [IO.File]::Exists($ReadyPath)) {
            if ($Worker.HasExited) {
                throw "Native profile worker exited before signaling ready (exit=$($Worker.ExitCode))."
            }
            if ($ReadyWait.Elapsed.TotalSeconds -gt 30) {
                throw 'Timed out waiting for native profile worker readiness.'
            }
            [Threading.Thread]::Sleep(2)
        }

        $Profiler.MarkBaseline()
        [IO.File]::WriteAllText($GoPath, 'go', [Text.Encoding]::ASCII)

        # The worker stops at the exact Production profile endpoint and waits for
        # us to snapshot Job Object counters, excluding summary-formatting CPU.
        $SnapshotWait = [Diagnostics.Stopwatch]::StartNew()
        while (-not [IO.File]::Exists($SnapshotReadyPath)) {
            if ($Worker.HasExited) { break }
            if ($SnapshotWait.Elapsed.TotalSeconds -gt 300) {
                throw 'Timed out waiting for native profile resource snapshot.'
            }
            [Threading.Thread]::Sleep(5)
        }

        if ([IO.File]::Exists($SnapshotReadyPath)) {
            $SnapshotStats = $Profiler.GetStats()
            if ([IO.File]::Exists($HandoffPath)) {
                $WorkerProfile = Get-Content -LiteralPath $HandoffPath -Raw | ConvertFrom-Json
            }
            [IO.File]::WriteAllText($SnapshotAckPath, 'ack', [Text.Encoding]::ASCII)
        }

        $Worker.WaitForExit()
        $ExitCode = $Worker.ExitCode

        if ($null -eq $SnapshotStats) {
            # Emergency fallback for a worker that terminated before the normal
            # profile handshake.  This may include a little exit/formatting CPU.
            $SnapshotStats = $Profiler.GetStats()
        }
        if ($null -eq $WorkerProfile) {
            if ([IO.File]::Exists($HandoffPath)) {
                $WorkerProfile = Get-Content -LiteralPath $HandoffPath -Raw | ConvertFrom-Json
            }
            else {
                $WorkerProfile = [pscustomobject]@{
                    TotalSeconds = 0.0
                    NetworkBytes = 0L
                    DidRender    = $false
                }
            }
        }

        Write-NativeResourceSummary -JobStats $SnapshotStats -WorkerProfile $WorkerProfile
        return [int]$ExitCode
    }
    finally {
        if ($Worker) {
            if (-not $Worker.HasExited) {
                try { $Worker.Kill() } catch { }
            }
            $Worker.Dispose()
        }
        if ($Profiler) { $Profiler.Dispose() }
        if ([IO.Directory]::Exists($ControlDir)) {
            try { [IO.Directory]::Delete($ControlDir, $true) } catch { }
        }
    }
}

function Assert-Command {
    param([Parameter(Mandatory)][string]$Name)
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command not found in PATH: $Name"
    }
}

function Test-PathEntry {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $null = [IO.File]::GetAttributes($Path)
        return $true
    }
    catch [System.IO.FileNotFoundException] { return $false }
    catch [System.IO.DirectoryNotFoundException] { return $false }
}

function Test-RegularNonReparseFile {
    param([Parameter(Mandatory)][string]$Path)
    try { $Attributes = [IO.File]::GetAttributes($Path) }
    catch [System.IO.FileNotFoundException] { return $false }
    catch [System.IO.DirectoryNotFoundException] { return $false }
    if (($Attributes -band [IO.FileAttributes]::Directory) -ne 0) { return $false }
    if (($Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
    return $true
}

function Remove-IfExistsBestEffort {
    param([string]$Path)
    if (-not $Path) { return }

    try {
        if (Test-PathEntry -Path $Path) {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
    }
    catch {
        # Runtime cleanup is deliberately best-effort.
    }
}

# Failure policy shared with Rawhide:
# - essential state transitions are fatal
# - post-success housekeeping is best-effort/nonfatal
# - unexpected rollback/recovery state is preserved and causes refusal

# -----------------------------------------------------------------------------
# Native-process helpers
# -----------------------------------------------------------------------------

function Invoke-NoaaCurl {
    param([Parameter(Mandatory)][string[]]$Arguments)

    $BaseArguments = @(
        '-4', '-f', '-L', '-s', '-S',
        '--proto', '=https', '--proto-redir', '=https', '--max-redirs', '3',
        '--retry', '3',
        '--retry-all-errors',
        '--connect-timeout', '10',
        '--max-time', '120',
        '-A', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
    )

    $Output = @(& curl.exe @BaseArguments @Arguments)
    $ExitCode = $LASTEXITCODE
    if ($ExitCode -ne 0) {
        throw "curl.exe failed with exit code $ExitCode."
    }

    return $Output
}

function Invoke-MagickProcess {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$ThreadLimit = 0,
        [hashtable]$Environment = @{},
        [switch]$MergeError
    )

    $Changes = @{}

    if ($ThreadLimit -gt 0) {
        $Changes['MAGICK_THREAD_LIMIT'] = [string]$ThreadLimit
    }
    foreach ($Key in $Environment.Keys) {
        $Changes[$Key] = [string]$Environment[$Key]
    }

    $OldValues = @{}
    foreach ($Key in $Changes.Keys) {
        $OldValues[$Key] = [Environment]::GetEnvironmentVariable($Key, 'Process')
        [Environment]::SetEnvironmentVariable($Key, $Changes[$Key], 'Process')
    }

    try {
        if ($MergeError) {
            $Output = @(& magick.exe @Arguments 2>&1)
        }
        else {
            $Output = @(& magick.exe @Arguments)
        }
        $ExitCode = $LASTEXITCODE

        return [pscustomobject]@{
            ExitCode = $ExitCode
            Output   = $Output
        }
    }
    finally {
        foreach ($Key in $Changes.Keys) {
            [Environment]::SetEnvironmentVariable($Key, $OldValues[$Key], 'Process')
        }
    }
}

function Invoke-JpegTranPreCrop {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath
    )

    if ([IO.File]::Exists($DestinationPath)) {
        [IO.File]::Delete($DestinationPath)
    }

    # Keep this as a direct native invocation. jpegtran is normally silent on
    # success; any native error/warning under the script's Stop policy fails
    # closed before publication.
    & $JpegTranExe `
        -copy all `
        -crop $JpegPreCrop `
        -outfile $DestinationPath `
        $SourcePath

    $ExitCode = $LASTEXITCODE
    if ($ExitCode -ne 0) {
        throw "jpegtran failed with exit code $ExitCode."
    }
    if (-not [IO.File]::Exists($DestinationPath)) {
        throw "jpegtran reported success but did not create: $DestinationPath"
    }
}

# -----------------------------------------------------------------------------
# High-level workflow
# -----------------------------------------------------------------------------

function Initialize-Reuse {
    $Run.CurrentSourceName = Read-SourceNameMarker -Marker $SourceNameCanonical
    if (-not $Run.CurrentSourceName) {
        throw 'Shared NOAA source-name state is missing or invalid. Run a normal fetch once to establish filename-based state.'
    }

    $SharedValid = Invoke-ProfiledPhase -Name 'Reuse canonical validation' -Action {
        Test-SharedCanonicalsValid -ExpectedSourceName $Run.CurrentSourceName
    }
    if (-not $SharedValid) {
        throw 'Cannot reuse the shared images. Leaving the current desktop unchanged.'
    }

    $VibraniumPair    = Get-LatestCompleteAliasPairEpoch -Directory $AliasDir
    $RawhidePair      = Get-LatestCompleteAliasPairEpoch -Directory $OtherAliasDir
    $VibraniumApplied = Read-SourceNameMarker -Marker $AppliedMarker
    $RawhideApplied   = Read-SourceNameMarker -Marker $OtherAppliedMarker

    Write-VerboseLine "Reuse state validated against shared canonical source: $($Run.CurrentSourceName)"
    Write-VerboseLine "Vibranium alias directory: $AliasDir"
    Write-VerboseLine "Rawhide alias directory: $OtherAliasDir"

    Write-Host ("[+] {0,-32} {1}" -f 'Shared NOAA source filename:', $Run.CurrentSourceName)
    Write-Host ("[+] {0,-32} {1}" -f 'Vibranium complete pair (epoch):', $(if ($VibraniumPair) { $VibraniumPair } else { 'none/incomplete' }))
    Write-Host ("[+] {0,-32} {1}" -f 'Vibranium last-applied source:', $(if ($VibraniumApplied) { $VibraniumApplied } else { 'none/unconfirmed' }))
    Write-Host ("[+] {0,-32} {1}" -f 'Rawhide complete pair (epoch):', $(if ($RawhidePair) { $RawhidePair } else { 'none/incomplete' }))
    Write-Host ("[+] {0,-32} {1}" -f 'Rawhide last-applied source:', $(if ($RawhideApplied) { $RawhideApplied } else { 'none/unconfirmed' }))

    if ($Mode -eq 'login') {
        if ($VibraniumPair -and $VibraniumApplied -and
            ([string]::CompareOrdinal($VibraniumApplied, $Run.CurrentSourceName) -eq 0)) {
            Write-Info 'Vibranium already has the current shared NOAA frame confirmed as applied. No login refresh needed.'
            return $false
        }

        if (-not $VibraniumPair) {
            Write-Info 'Vibranium does not have a complete cache-busting alias pair.'
            Write-Info 'Reusing current shared images to self-heal without downloading NOAA.'
        }
        elseif (-not $VibraniumApplied) {
            Write-Info "Vibranium's last-applied NOAA source filename is not confirmed."
            Write-Info 'Reusing current shared images to self-heal without downloading NOAA.'
        }
        else {
            Write-Info "Shared NOAA source filename differs from Vibranium's last-applied source."
            Write-Info 'Reusing current shared images without downloading NOAA.'
        }
    }
    else {
        Write-Info 'Forced reuse-current mode. No NOAA download will be performed.'
    }

    Invoke-ProfiledPhase -Name 'Vibranium alias creation' -Action { New-VibraniumAliases } | Out-Null
    $Run.ResultKind = 'reuse'
    return $true
}

function Find-NoaaSource {
    Write-Info 'Discovering latest timestamped GOES-19 GeoColor frame...'
    Write-VerboseLine "NOAA directory: $NoaaDirUrl"
    Write-VerboseLine "NOAA archive filename regex: $NoaaSourceNamePattern"

    try {
        $DirectoryListing =@(Invoke-NoaaCurl -Arguments @('--compressed', $NoaaDirUrl))
    }
    catch {
        throw 'Could not read NOAA GeoColor directory. Keeping current wallpapers.'
    }

    # Parse the generated nginx index once and select the greatest timestamped
    # archive filename seen. Do not depend on server sort order.
    $ListingText = $DirectoryListing -join "`n"
    $HrefRegex = 'href="(' + $NoaaSourceNamePattern + ')"'
    $ArchiveMatches = [regex]::Matches($ListingText, $HrefRegex)

    [int64]$NewestKey = -1
    $NewestName = $null

    foreach ($ArchiveMatch in $ArchiveMatches) {
        $Name = [string]$ArchiveMatch.Groups[1].Value
        [int64]$Key = 0
        if (-not [int64]::TryParse(
            $Name.Substring(0, 11),
            [Globalization.NumberStyles]::Integer,
            [Globalization.CultureInfo]::InvariantCulture,
            [ref]$Key)) {
            continue
        }

        if ($null -eq $NewestName -or $Key -gt $NewestKey) {
            $NewestName = $Name
            $NewestKey = $Key
        }
    }

    $Run.CurrentSourceName = $NewestName
    if (-not (Test-IsValidSourceName -Value $Run.CurrentSourceName)) {
        throw "Could not determine a valid timestamped NOAA $ExpectedSourceGeometry GeoColor filename. Keeping current wallpapers."
    }

    $PreviousSourceName = Read-SourceNameMarker -Marker $SourceNameCanonical
    Write-VerboseLine "Previous shared NOAA frame: $(if ($PreviousSourceName) { $PreviousSourceName } else { 'none/unconfirmed' })"
    Write-VerboseLine "Discovered NOAA candidate: $($Run.CurrentSourceName)"

    if ($PreviousSourceName) {
        [int64]$PreviousKey = [int64]::Parse($PreviousSourceName.Substring(0, 11), [Globalization.CultureInfo]::InvariantCulture)
        [int64]$CurrentKey  = [int64]::Parse($Run.CurrentSourceName.Substring(0, 11), [Globalization.CultureInfo]::InvariantCulture)
        if ($CurrentKey -lt $PreviousKey) {
            throw "NOAA archive moved backwards from $PreviousSourceName to $($Run.CurrentSourceName). Keeping current wallpapers."
        }
    }

    Write-Info "Selected NOAA frame: $($Run.CurrentSourceName)"
}

function Save-SourceCandidate {
    if (-not $Run.TempFile) { throw 'Internal error: source candidate path was not reserved.' }
    if (-not $Run.SourceNameCandidate) { throw 'Internal error: source-name candidate path was not reserved.' }

    $SourceUrl = $NoaaDirUrl + $Run.CurrentSourceName
    Write-VerboseLine "Downloading NOAA frame: $SourceUrl"
    Write-VerboseLine "Reserved source candidate: $($Run.TempFile)"

    try {
        $SizeOutput = @(Invoke-ProfiledPhase -Name 'NOAA image download' -Action {
            Invoke-NoaaCurl -Arguments @(
                '--output', $Run.TempFile,
                '--write-out', '%{size_download}',
                $SourceUrl
            )
        })
    }
    catch {
        throw 'Timestamped NOAA frame download failed. Keeping current wallpapers.'
    }

    $SizeText = (($SizeOutput | ForEach-Object { [string]$_ }) -join '').Trim()
    [int64]$FileSize = 0
    if (-not [int64]::TryParse(
        $SizeText,
        [Globalization.NumberStyles]::Integer,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$FileSize)) {
        throw 'Download byte count is invalid. Keeping current wallpapers.'
    }

    if ($ProfileEnabled) {
        $script:ProfileNetworkBytes = $FileSize
    }

    Write-VerboseLine "Downloaded NOAA source size: $FileSize bytes (minimum accepted: > $MinSourceBytes)"
    if ($FileSize -le $MinSourceBytes) {
        throw 'Download is unexpectedly small. Keeping current wallpapers.'
    }

    # Geometry/header preflight only. Read the JPEG marker stream in-process so
    # we do not launch ImageMagick solely to recover width/height. The immediately
    # following jpegtran step still parses the coefficient stream before the
    # guarded render pre-crop can be accepted; ImageMagick then pixel-decodes and
    # validates the exact regions used for both production wallpapers.
    Invoke-ProfiledPhase -Name 'Source JPEG header validation' -Action {
        Assert-JpegHeaderGeometry `
            -Description 'NOAA source image' `
            -Path $Run.TempFile `
            -Expected $ExpectedSourceGeometry
    } | Out-Null
    Write-VerboseLine "NOAA source JPEG header geometry validated: $ExpectedSourceGeometry"

    [IO.File]::WriteAllText(
        $Run.SourceNameCandidate,
        "$($Run.CurrentSourceName)`r`n",
        [Text.Encoding]::ASCII
    )
    Write-VerboseLine "Staged source-name candidate: $($Run.SourceNameCandidate)"
}

function New-LosslessJpegPreCrop {
    if (-not $Run.TempFile) { throw 'Internal error: source candidate path was not reserved.' }
    if (-not $Run.PreCropCandidate) { throw 'Internal error: lossless JPEG pre-crop path was not reserved.' }

    Write-VerboseLine "Creating guarded lossless JPEG render pre-crop: $JpegPreCrop"
    Write-VerboseLine "Reserved pre-crop candidate: $($Run.PreCropCandidate)"

    try {
        Invoke-ProfiledPhase -Name 'Lossless JPEG pre-crop - jpegtran' -Action {
            Invoke-JpegTranPreCrop `
                -SourcePath $Run.TempFile `
                -DestinationPath $Run.PreCropCandidate
        } | Out-Null

        Invoke-ProfiledPhase -Name 'Pre-crop JPEG header validation' -Action {
            Assert-JpegHeaderGeometry `
                -Description 'Lossless JPEG render pre-crop' `
                -Path $Run.PreCropCandidate `
                -Expected $ExpectedPreCropGeometry
        } | Out-Null
    }
    catch {
        throw 'Could not create or validate the lossless JPEG render pre-crop. Keeping current wallpapers and lock screen.'
    }

    Write-VerboseLine "Lossless JPEG render pre-crop validated: $ExpectedPreCropGeometry"
}

function New-CandidateWallpapers {
    if ($BadFillColor -notmatch '^#[0-9A-Fa-f]{6}$') {
        throw 'BAD_FILL_COLOR must be a 6-digit RGB hex color, for example #8CBEF9.'
    }

    $SampleGeometry = "${QualitySampleSize}x${QualitySampleSize}"

    Write-Info 'Creating left close view...'
    Write-Info 'Creating right wide view...'
    Write-VerboseLine "Render policy: output=$OutputSize; filter=$ResizeFilter; unsharp=$OutputUnsharp; depth=$ImageDepth; PNG compression=$PngCompressionLevel; PNG filter=$PngCompressionFilter; render thread limit=$ImageMagickRenderThreadLimit; OMP_PROC_BIND=$OpenMpRenderProcBind; OMP_PLACES=$OpenMpRenderPlaces; OMP_WAIT_POLICY=$OpenMpRenderWaitPolicy; sample format=$QualitySampleFormat"
    Write-VerboseLine "Lossless JPEG pre-crop policy: crop=$JpegPreCrop; expected=$ExpectedPreCropGeometry; adjusted left=$PreCropLeftCrop; adjusted right=$PreCropRightCrop"
    Write-VerboseLine "Quality policy: sample=$SampleGeometry; format=$QualitySampleFormat; fill=$BadFillColor; fuzz=$BadFillFuzzPercent; total threshold=$RejectBadPixelCount; quality-analysis thread limit=$ImageMagickQualityThreadLimit; JPEG header geometry=precompiled interop; render-artifact-identify=$ImageMagickRenderSetIdentifyLimit; reuse-identify=$ImageMagickReuseIdentifyLimit"

    $RenderEnvironment = @{
        OMP_PROC_BIND   = $OpenMpRenderProcBind
        OMP_PLACES      = $OpenMpRenderPlaces
        OMP_WAIT_POLICY = $OpenMpRenderWaitPolicy
    }

    $RenderArguments = @(
        $Run.PreCropCandidate,
        '(', '-clone', '0',
            '-crop', $PreCropLeftCrop,
            '+repage',
            '-sample', "${SampleGeometry}!",
            '-depth', [string]$ImageDepth,
            '-write', $Run.LeftSampleCandidate,
            '+delete', ')',
        '(', '-clone', '0',
            '-crop', $PreCropRightCrop,
            '+repage',
            '-sample', "${SampleGeometry}!",
            '-depth', [string]$ImageDepth,
            '-write', $Run.RightSampleCandidate,
            '+delete', ')',
        '(', '-clone', '0',
            '-crop', $PreCropLeftCrop,
            '+repage',
            '-filter', $ResizeFilter,
            '-resize', $OutputSize,
            '-unsharp', $OutputUnsharp,
            '-depth', [string]$ImageDepth,
            '-define', "png:compression-level=$PngCompressionLevel",
            '-define', "png:compression-filter=$PngCompressionFilter",
            '-write', $Run.LeftCandidate,
            '+delete', ')',
        '(', '-clone', '0',
            '-crop', $PreCropRightCrop,
            '+repage',
            '-filter', $ResizeFilter,
            '-resize', $OutputSize,
            '-unsharp', $OutputUnsharp,
            '-depth', [string]$ImageDepth,
            '-define', "png:compression-level=$PngCompressionLevel",
            '-define', "png:compression-filter=$PngCompressionFilter",
            '-write', $Run.RightCandidate,
            '+delete', ')',
        'null:'
    )

    if ($ProfileEnabled) {
        $script:ProfileDidRender = $true
    }

    $RenderResult = Invoke-ProfiledPhase -Name 'Combined ImageMagick render' -Action {
        Invoke-MagickProcess `
            -Arguments $RenderArguments `
            -ThreadLimit $ImageMagickRenderThreadLimit `
            -Environment $RenderEnvironment
    }

    if ($RenderResult.ExitCode -ne 0) {
        throw 'Could not analyze and render NOAA wallpaper candidates. Keeping current wallpapers and lock screen.'
    }

    Invoke-ProfiledPhase -Name 'Render geometry validation' -Action {
        Assert-ImageGeometries `
            -Description 'Generated render artifacts' `
            -ThreadLimit $ImageMagickRenderSetIdentifyLimit `
            -Paths @(
                $Run.LeftSampleCandidate,
                $Run.RightSampleCandidate,
                $Run.LeftCandidate,
                $Run.RightCandidate
            ) `
            -Expected @(
                $SampleGeometry,
                $SampleGeometry,
                $ExpectedOutputGeometry,
                $ExpectedOutputGeometry
            )
    } | Out-Null
    Write-VerboseLine 'Generated sample/output geometry validated in one ImageMagick process.'

    $QualityPassed = Invoke-ProfiledPhase -Name 'Quality analysis - combined' -Action {
        Test-CropSamplePairQuality `
            -LeftSamplePath $Run.LeftSampleCandidate `
            -RightSamplePath $Run.RightSampleCandidate
    }

    if (-not $QualityPassed) {
        Write-WarnLine 'Rejecting this NOAA frame for both wallpapers.'
        Write-WarnLine 'Keeping current wallpapers and lock screen.'
        return $false
    }

    try {
        Invoke-ProfiledPhase -Name 'Render temporary cleanup' -Action {
            Remove-Item -LiteralPath @(
                $Run.LeftSampleCandidate,
                $Run.RightSampleCandidate,
                $Run.PreCropCandidate
            ) -Force -ErrorAction Stop
        } | Out-Null
    }
    catch {
        throw 'Failed to remove temporary quality samples. Keeping current wallpapers and lock screen.'
    }
    $Run.LeftSampleCandidate = $null
    $Run.RightSampleCandidate = $null
    $Run.PreCropCandidate = $null

    return $true
}

function Publish-Fetch {
    Invoke-ProfiledPhase -Name 'Canonical publication' -Action {
        Install-CanonicalSet `
            -Candidates @(
                $Run.TempFile,
                $Run.LeftCandidate,
                $Run.RightCandidate,
                $Run.SourceNameCandidate
            ) `
            -Destinations @(
                $SourceCanonical,
                $LeftCanonical,
                $RightCanonical,
                $SourceNameCanonical
            )
    } | Out-Null

    Write-VerboseLine 'Published canonical source/image/source-name set successfully.'

    $Run.TempFile = $null
    $Run.LeftCandidate = $null
    $Run.RightCandidate = $null
    $Run.SourceNameCandidate = $null

    if ($Run.RunDir) {
        try {
            [IO.Directory]::Delete($Run.RunDir, $false)
            Write-VerboseLine "Removed empty fetch staging directory: $($Run.RunDir)"
            $Run.RunDir = $null
        }
        catch {
            Write-WarnLine "Could not remove fetch staging directory; preserving it for inspection: $($Run.RunDir)"
        }
    }

    Invoke-ProfiledPhase -Name 'Vibranium alias creation' -Action {
        New-VibraniumAliases
    } | Out-Null

    # Rawhide is offline while Windows runs; preserve its stored alias paths.
    # Retarget the entire left/right alias set as one rollback transaction.
    Invoke-ProfiledPhase -Name 'Rawhide alias retarget' -Action {
        Set-HardLinkSet `
            -Directory $OtherAliasDir `
            -LeftFilter 'left_*.png' -LeftTargetPath $LeftCanonical `
            -RightFilter 'right_*.png' -RightTargetPath $RightCanonical
    } | Out-Null
    Write-VerboseLine 'Retargeted Rawhide stored alias set to the new shared canonicals.'
}

function Initialize-FetchCandidates {
    $Run.RunDir = New-PrivateRunDirectory

    $Run.TempFile             = Join-Path $Run.RunDir 'source.candidate.jpg'
    $Run.PreCropCandidate     = Join-Path $Run.RunDir 'source.render-crop.jpg'
    $Run.LeftSampleCandidate  = Join-Path $Run.RunDir "left-sample.candidate.$QualitySampleFormat"
    $Run.RightSampleCandidate = Join-Path $Run.RunDir "right-sample.candidate.$QualitySampleFormat"
    $Run.LeftCandidate        = Join-Path $Run.RunDir 'left.candidate.png'
    $Run.RightCandidate       = Join-Path $Run.RunDir 'right.candidate.png'
    $Run.SourceNameCandidate  = Join-Path $Run.RunDir 'source-name.candidate'

    Write-VerboseLine "Reserved private fetch staging directory: $($Run.RunDir)"
    Write-VerboseLine 'Reserved fetch candidates:'
    Write-VerboseLine "  source: $($Run.TempFile)"
    Write-VerboseLine "  lossless render pre-crop: $($Run.PreCropCandidate)"
    Write-VerboseLine "  left sample: $($Run.LeftSampleCandidate)"
    Write-VerboseLine "  right sample: $($Run.RightSampleCandidate)"
    Write-VerboseLine "  left output: $($Run.LeftCandidate)"
    Write-VerboseLine "  right output: $($Run.RightCandidate)"
    Write-VerboseLine "  source-name: $($Run.SourceNameCandidate)"
}

function Initialize-Fetch {
    Invoke-ProfiledPhase -Name 'NOAA directory discovery' -Action { Find-NoaaSource } | Out-Null

    $PreviousSourceName = Read-SourceNameMarker -Marker $SourceNameCanonical
    if (-not $Force -and $PreviousSourceName -and
        ([string]::CompareOrdinal($Run.CurrentSourceName, $PreviousSourceName) -eq 0)) {

        Write-Info "NOAA's latest frame matches the current shared frame ($($Run.CurrentSourceName))."

        $SharedValid = Invoke-ProfiledPhase -Name 'Same-frame canonical validation' -Action {
            Test-SharedCanonicalsValid -ExpectedSourceName $Run.CurrentSourceName
        }

        if ($SharedValid) {
            $VibraniumPair    = Get-LatestCompleteAliasPairEpoch -Directory $AliasDir
            $VibraniumApplied = Read-SourceNameMarker -Marker $AppliedMarker

            if ($VibraniumPair -and $VibraniumApplied -and
                ([string]::CompareOrdinal($VibraniumApplied, $Run.CurrentSourceName) -eq 0)) {
                Write-Info 'Vibranium already has this NOAA frame confirmed as applied. Skipping download and render.'
                return $false
            }

            Write-Info 'Shared canonicals are already current, but Vibranium needs to apply them. Reusing without downloading NOAA.'
            Invoke-ProfiledPhase -Name 'Vibranium alias creation' -Action { New-VibraniumAliases } | Out-Null
            $Run.ResultKind = 'reuse'
            return $true
        }

        Write-WarnLine 'Shared canonicals for the current NOAA frame failed validation; falling through to full fetch to self-heal.'
    }

    Invoke-ProfiledPhase -Name 'Fetch staging reservation' -Action { Initialize-FetchCandidates } | Out-Null
    Save-SourceCandidate
    New-LosslessJpegPreCrop
    if (-not (New-CandidateWallpapers)) { return $false }
    Publish-Fetch
    $Run.ResultKind = 'fetch'
    return $true
}

function Set-CurrentImages {
    # Resolve immediately before applying in case display geometry changed while
    # NOAA was downloading or the crops were rendering.
    $Routing = Invoke-ProfiledPhase -Name 'Monitor routing recheck' -Action { Resolve-MonitorRouting }
    $Run.ApplyStarted = $true

    Write-Info 'Applying monitor-specific wallpapers...'
    $LeftImage  = (Resolve-Path -LiteralPath $Run.LeftWallpaper).Path
    $RightImage = (Resolve-Path -LiteralPath $Run.RightWallpaper).Path
    Invoke-ProfiledPhase -Name 'Windows wallpaper apply' -Action {
        [LiveEarthV41.DesktopWallpaperApi]::Apply(
            $Routing.Left.DevicePath,
            $LeftImage,
            $Routing.Right.DevicePath,
            $RightImage
        )
    } | Out-Null
    Write-VerboseLine 'Windows wallpaper apply completed for both routed monitors.'

    Write-Info 'Updating Windows lock-screen wallpaper...'
    Invoke-ProfiledPhase -Name 'Windows lock-screen update' -Action {
        Set-LockScreenImage -Image $Run.RightWallpaper
    } | Out-Null
    Write-VerboseLine "Windows lock-screen image committed: $($Run.RightWallpaper)"
}

function Remove-OldVibraniumAliases {
    $StaleAliases = [System.Collections.Generic.List[string]]::new()

    foreach ($Stem in @('left', 'right')) {
        $Current = if ($Stem -eq 'left') { $Run.LeftWallpaper } else { $Run.RightWallpaper }

        try {
            $Files = @(Get-ChildItem -LiteralPath $AliasDir -Force -File -Filter "${Stem}_*.png" -ErrorAction Stop)
        }
        catch {
            Write-WarnLine "Could not enumerate old Vibranium aliases; continuing: $($_.Exception.Message)"
            return
        }

        foreach ($File in $Files) {
            if (($File.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($File.Name -notmatch ("^" + [regex]::Escape($Stem) + "_[0-9]+[.]png$")) { continue }
            if ([string]::CompareOrdinal($File.FullName, $Current) -ne 0) {
                [void]$StaleAliases.Add($File.FullName)
            }
        }
    }

    if ($StaleAliases.Count -gt 0) {
        try {
            Remove-Item -LiteralPath $StaleAliases.ToArray() -Force -ErrorAction Stop
        }
        catch {
            Write-WarnLine 'Could not remove one or more old Vibranium aliases; continuing.'
        }
    }
}

function Write-StatusFile {
    param(
        [Parameter(Mandatory)][string]$Outcome,
        [string]$Message = ''
    )

    # status.json is a small at-a-glance record of the most recent real run.
    # LastSuccessAt is the last time this OS confirmed its wallpaper is current
    # (either freshly applied or already up to date). It is best-effort.
    try {
        [IO.Directory]::CreateDirectory($StateDir) | Out-Null

        $LastSuccessAt = $null
        if ([IO.File]::Exists($StatusPath)) {
            try {
                $Previous = Get-Content -LiteralPath $StatusPath -Raw | ConvertFrom-Json
                $LastSuccessAt = $Previous.LastSuccessAt
            }
            catch {
                $LastSuccessAt = $null
            }
        }
        if ($Outcome -eq 'applied' -or $Outcome -eq 'unchanged') {
            $LastSuccessAt = (Get-Date).ToString('o')
        }

        $Status = [pscustomobject]@{
            UpdatedAt     = (Get-Date).ToString('o')
            LastSuccessAt = $LastSuccessAt
            Mode          = $Mode
            Outcome       = $Outcome
            NoaaFrame     = $Run.CurrentSourceName
            Message       = $Message
            Pid           = $PID
        }

        $Temporary = "$StatusPath.tmp.$PID"
        [IO.File]::WriteAllText($Temporary, ($Status | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $Temporary -Destination $StatusPath -Force -ErrorAction Stop
    }
    catch {
        Write-LogLine -Level 'WARN' -Message "Could not write status file: $($_.Exception.Message)"
    }
}

function Write-SuccessSummary {
    param([string]$OtherApplied)

    if (-not $OtherApplied) { $OtherApplied = 'none/unconfirmed' }

    Write-Host ''
    if ($Run.ResultKind -eq 'fetch') {
        Write-Info 'Success! (timestamped NOAA frame accepted and published)'
    }
    else {
        Write-Info 'Success! (reused current shared images; no NOAA download)'
    }

    Write-Host ("{0,-19} {1} ({2})" -f 'Left monitor:', $Run.LeftWallpaper, $OutputSize)
    Write-Host ("{0,-19} {1} ({2})" -f 'Right monitor:', $Run.RightWallpaper, $OutputSize)
    Write-Host ("{0,-19} {1}" -f 'Lock screen:', $Run.RightWallpaper)
    Write-Host ("{0,-19} {1}" -f 'NOAA source:', $SourceCanonical)
    Write-Host ("{0,-19} {1}" -f 'NOAA frame:', $Run.CurrentSourceName)
    Write-Host ("{0,-19} {1}" -f 'Rawhide frame:', $OtherApplied)
    Write-LogLine -Level 'INFO' -Message "Result=$($Run.ResultKind) NOAA frame=$($Run.CurrentSourceName)"
}

function Complete-Success {
    Invoke-ProfiledPhase -Name 'Old alias cleanup' -Action { Remove-OldVibraniumAliases } | Out-Null

    # Commit this OS's applied-source identity only after desktop and lock-screen
    # application succeed. The marker is the exact NOAA archive filename; local
    # alias epochs remain cache-busting only.
    Invoke-ProfiledPhase -Name 'Applied marker commit' -Action {
        Write-AppliedSourceName -Marker $AppliedMarker -SourceName $Run.CurrentSourceName
    } | Out-Null
    Write-VerboseLine "Vibranium applied-source marker committed: $AppliedMarker -> $($Run.CurrentSourceName)"

    $OtherApplied = Read-SourceNameMarker -Marker $OtherAppliedMarker
    Write-SuccessSummary -OtherApplied $OtherApplied
}

# -----------------------------------------------------------------------------
# Generic / shared helpers
# -----------------------------------------------------------------------------

function New-PrivateRunDirectory {
    for ($Attempt = 0; $Attempt -lt 32; $Attempt++) {
        $RandomPart = [IO.Path]::GetRandomFileName().Replace('.', '')
        $Path = Join-Path $TargetDir ".run_$($Run.Epoch).$RandomPart"

        try {
            $Item = New-Item -ItemType Directory -Path $Path -ErrorAction Stop
            return $Item.FullName
        }
        catch [System.IO.IOException] {
            if (Test-PathEntry -Path $Path) { continue }
            throw
        }
    }

    throw 'Could not reserve a unique private fetch staging directory.'
}

function Assert-JpegHeaderGeometry {
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Expected
    )

    try {
        $Actual = [LiveEarthV41.JpegHeaderApi]::GetGeometry($Path)
    }
    catch {
        $Message = $_.Exception.GetBaseException().Message
        throw "$Description has an invalid JPEG header: $Message"
    }

    if ([string]::CompareOrdinal($Actual, $Expected) -ne 0) {
        throw "$Description includes '$Path' with geometry $Actual; expected $Expected."
    }
}

function Assert-ImageGeometries {
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][int]$ThreadLimit,
        [Parameter(Mandatory)][string[]]$Paths,
        [Parameter(Mandatory)][string[]]$Expected,
        [switch]$Ping
    )

    if ($Paths.Count -eq 0 -or $Paths.Count -ne $Expected.Count) {
        throw "Internal error: invalid geometry assertion set for $Description."
    }

    $Arguments = @('identify')
    if ($Ping) {
        $Arguments += '-ping'
    }
    $Arguments += @('-format', '%wx%h\n') + $Paths
    $Result = Invoke-MagickProcess -Arguments $Arguments -ThreadLimit $ThreadLimit
    if ($Result.ExitCode -ne 0) {
        throw "$Description are invalid."
    }

    $Text = (($Result.Output | ForEach-Object { [string]$_ }) -join "`n")
    $GeometryLines = @(
        $Text -split '\r?\n' |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_.Length -gt 0 }
    )

    if ($GeometryLines.Count -ne $Paths.Count) {
        throw "$Description geometry validation returned $($GeometryLines.Count) result(s); expected $($Paths.Count)."
    }

    for ($i = 0; $i -lt $Paths.Count; $i++) {
        if ([string]::CompareOrdinal($GeometryLines[$i], $Expected[$i]) -ne 0) {
            throw "$Description includes '$($Paths[$i])' with geometry $($GeometryLines[$i]); expected $($Expected[$i])."
        }
    }
}

function Get-RecoveryEntries {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$SuffixPattern
    )

    $Parent = Split-Path -Parent $Destination
    $Leaf = Split-Path -Leaf $Destination
    if (-not [IO.Directory]::Exists($Parent)) { return @() }

    return @(
        Get-ChildItem -LiteralPath $Parent -Force -ErrorAction Stop |
            Where-Object { $_.Name -like ($Leaf + $SuffixPattern) }
    )
}

function Restore-CanonicalFromRollback {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$Rollback,
        [Parameter(Mandatory)][string]$MoveFailureMessage
    )

    if (Test-PathEntry -Path $Destination) {
        Write-WarnLine "Refusing to overwrite unexpected canonical path during restore: $Destination"
        return $false
    }
    if (-not (Test-RegularNonReparseFile -Path $Rollback)) {
        Write-WarnLine "Expected canonical rollback file is missing or invalid: $Rollback"
        return $false
    }

    try {
        Move-Item -LiteralPath $Rollback -Destination $Destination -ErrorAction Stop
        return $true
    }
    catch {
        Write-WarnLine "${MoveFailureMessage}: $Destination"
        return $false
    }
}

function Install-CanonicalSet {
    param(
        [Parameter(Mandatory)][string[]]$Candidates,
        [Parameter(Mandatory)][string[]]$Destinations
    )

    if ($Candidates.Count -ne 4 -or $Destinations.Count -ne 4) {
        throw 'Internal error: canonical publication requires exactly four candidates and four destinations.'
    }

    $Items = @()
    for ($i = 0; $i -lt $Candidates.Count; $i++) {
        $Items += [pscustomobject]@{
            Candidate   = $Candidates[$i]
            Destination = $Destinations[$i]
            Rollback    = "$($Destinations[$i]).rollback.$PID"
            Prepared    = $false
            Published   = $false
        }
    }

    # Rollback files are recovery state. Refuse any leftover rollback for these
    # destinations, regardless of which earlier process/PID created it.
    foreach ($Item in $Items) {
        $Recovery = @(Get-RecoveryEntries -Destination $Item.Destination -SuffixPattern '.rollback.*')
        if ($Recovery.Count -gt 0) {
            Write-WarnLine "Canonical rollback/recovery path already exists: $($Recovery[0].FullName)"
            throw 'Refusing canonical publication while recovery state exists.'
        }
    }

    # Move the previous canonical set aside first. If preparation fails, restore
    # everything already moved before returning failure.
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $Item = $Items[$i]
        if (-not (Test-PathEntry -Path $Item.Destination)) { continue }

        try {
            Move-Item -LiteralPath $Item.Destination -Destination $Item.Rollback -ErrorAction Stop
            $Item.Prepared = $true
        }
        catch {
            $RestoreFailed = $false
            for ($j = $i - 1; $j -ge 0; $j--) {
                if (-not $Items[$j].Prepared) { continue }
                if (-not (Restore-CanonicalFromRollback `
                    -Destination $Items[$j].Destination `
                    -Rollback $Items[$j].Rollback `
                    -MoveFailureMessage 'Failed to restore canonical file after preparation failure')) {
                    $RestoreFailed = $true
                }
            }
            if ($RestoreFailed) {
                Write-WarnLine 'Canonical rollback was incomplete; preserved recovery state requires attention.'
            }
            throw
        }
    }

    # Publish source.jpg, left.png, right.png, and .source-name as one rollback set.
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $Item = $Items[$i]
        try {
            Move-Item -LiteralPath $Item.Candidate -Destination $Item.Destination -ErrorAction Stop
            $Item.Published = $true
        }
        catch {
            $TransitionError = $_
            $RestoreFailed = $false

            foreach ($PublishedItem in $Items) {
                if (-not $PublishedItem.Published) { continue }
                if (-not (Test-PathEntry -Path $PublishedItem.Destination)) { continue }

                try {
                    Remove-Item -LiteralPath $PublishedItem.Destination -Force -ErrorAction Stop
                }
                catch {
                    Write-WarnLine "Failed to remove partially published canonical file: $($PublishedItem.Destination)"
                    $RestoreFailed = $true
                }
            }

            for ($j = $Items.Count - 1; $j -ge 0; $j--) {
                if (-not $Items[$j].Prepared) { continue }
                if (-not (Restore-CanonicalFromRollback `
                    -Destination $Items[$j].Destination `
                    -Rollback $Items[$j].Rollback `
                    -MoveFailureMessage 'Failed to restore canonical file')) {
                    $RestoreFailed = $true
                }
            }

            if ($RestoreFailed) {
                Write-WarnLine 'Canonical rollback was incomplete; preserved recovery state requires attention.'
                throw 'Canonical rollback was incomplete; preserved recovery state requires attention.'
            }

            throw $TransitionError
        }
    }

    # Publication succeeded. Removing old rollback entries is housekeeping.
    foreach ($Item in $Items) {
        if (-not (Test-PathEntry -Path $Item.Rollback)) { continue }
        try {
            Remove-Item -LiteralPath $Item.Rollback -Force -ErrorAction Stop
        }
        catch {
            Write-WarnLine "Could not remove completed canonical rollback file; continuing: $($Item.Rollback)"
        }
    }

    Write-VerboseLine "Canonical publication transaction committed $($Items.Count) destination(s)."
}

function Restore-HardLinkFromRollback {
    param(
        [Parameter(Mandatory)][string]$Link,
        [Parameter(Mandatory)][string]$Rollback
    )

    if (Test-PathEntry -Path $Link) {
        Write-WarnLine "Refusing to overwrite unexpected path during hardlink-set restore: $Link"
        return $false
    }
    if (-not (Test-RegularNonReparseFile -Path $Rollback)) {
        Write-WarnLine "Hardlink-set rollback was incomplete; expected recovery file is missing or invalid: $Rollback"
        return $false
    }

    try {
        Move-Item -LiteralPath $Rollback -Destination $Link -ErrorAction Stop
        return $true
    }
    catch {
        Write-WarnLine "Failed to restore original hardlink: $Link"
        return $false
    }
}

function Set-HardLinkSet {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$LeftFilter,
        [Parameter(Mandatory)][string]$LeftTargetPath,
        [Parameter(Mandatory)][string]$RightFilter,
        [Parameter(Mandatory)][string]$RightTargetPath
    )

    foreach ($Target in @($LeftTargetPath, $RightTargetPath)) {
        if (-not [IO.File]::Exists($Target)) {
            throw "Hardlink target does not exist: $Target"
        }
    }

    if (-not (Test-PathEntry -Path $Directory)) { return }
    $DirectoryItem = Get-Item -LiteralPath $Directory -Force -ErrorAction Stop
    if (-not $DirectoryItem.PSIsContainer) {
        throw "Alias state path is not a directory: $Directory"
    }

    # Detect recovery state before enumerating live aliases. This catches
    # rollback files from any earlier PID, including aliases that are now absent.
    foreach ($Pattern in @($LeftFilter, $RightFilter)) {
        $RecoveryPattern = $Pattern + '.retarget.*.rollback'
        $Recovery = @(
            Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop |
                Where-Object { $_.Name -like $RecoveryPattern }
        )
        if ($Recovery.Count -gt 0) {
            Write-WarnLine "Retarget rollback/recovery path already exists: $($Recovery[0].FullName)"
            throw 'Refusing hardlink retarget while recovery state exists.'
        }
    }

    $Items = [System.Collections.Generic.List[object]]::new()
    foreach ($Spec in @(
        @{ Filter = $LeftFilter;  Target = $LeftTargetPath },
        @{ Filter = $RightFilter; Target = $RightTargetPath }
    )) {
        foreach ($Link in @(Get-ChildItem -LiteralPath $Directory -Force -File -Filter $Spec.Filter -ErrorAction Stop)) {
            if (($Link.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }

            $Rollback = "$($Link.FullName).retarget.$PID.rollback"
            [void]$Items.Add([pscustomobject]@{
                Path     = $Link.FullName
                Target   = $Spec.Target
                Rollback = $Rollback
                Prepared = $false
                Created  = $false
            })
        }
    }

    Write-VerboseLine "Hardlink retarget transaction discovered $($Items.Count) stored alias(es) in: $Directory"

    # Stage every old alias aside first.
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $Item = $Items[$i]
        try {
            Move-Item -LiteralPath $Item.Path -Destination $Item.Rollback -ErrorAction Stop
            $Item.Prepared = $true
        }
        catch {
            $RollbackFailed = $false
            for ($j = $i - 1; $j -ge 0; $j--) {
                if (-not $Items[$j].Prepared) { continue }
                if (-not (Restore-HardLinkFromRollback -Link $Items[$j].Path -Rollback $Items[$j].Rollback)) {
                    $RollbackFailed = $true
                }
            }
            if ($RollbackFailed) {
                Write-WarnLine 'Hardlink-set rollback was incomplete; preserved recovery state requires attention.'
            }
            throw
        }
    }

    # With every old alias staged, create the complete replacement set.
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $Item = $Items[$i]
        try {
            New-Item -ItemType HardLink -Path $Item.Path -Target $Item.Target -ErrorAction Stop | Out-Null
            $Item.Created = $true
        }
        catch {
            $TransitionError = $_
            $RollbackFailed = $false

            foreach ($CreatedItem in $Items) {
                if (-not $CreatedItem.Created) { continue }
                if (-not (Test-PathEntry -Path $CreatedItem.Path)) { continue }

                try {
                    Remove-Item -LiteralPath $CreatedItem.Path -Force -ErrorAction Stop
                }
                catch {
                    Write-WarnLine "Failed to remove newly retargeted hardlink during rollback: $($CreatedItem.Path)"
                    $RollbackFailed = $true
                }
            }

            foreach ($PreparedItem in $Items) {
                if (-not $PreparedItem.Prepared) { continue }
                if (-not (Restore-HardLinkFromRollback -Link $PreparedItem.Path -Rollback $PreparedItem.Rollback)) {
                    $RollbackFailed = $true
                }
            }

            if ($RollbackFailed) {
                Write-WarnLine 'Hardlink-set rollback was incomplete; preserved recovery state requires attention.'
                throw 'Hardlink-set rollback was incomplete; preserved recovery state requires attention.'
            }

            throw $TransitionError
        }
    }

    # The whole alias set is now committed. Rollback-file removal is housekeeping.
    foreach ($Item in $Items) {
        if (-not (Test-PathEntry -Path $Item.Rollback)) { continue }
        try {
            Remove-Item -LiteralPath $Item.Rollback -Force -ErrorAction Stop
        }
        catch {
            Write-WarnLine "Could not remove completed retarget rollback file; continuing: $($Item.Rollback)"
        }
    }

    Write-VerboseLine "Hardlink retarget transaction committed $($Items.Count) alias(es)."
}

function Get-LatestCompleteAliasPairEpoch {
    param([Parameter(Mandatory)][string]$Directory)

    if (-not (Test-PathEntry -Path $Directory)) { return $null }

    $DirectoryItem = Get-Item -LiteralPath $Directory -Force -ErrorAction Stop
    if (-not $DirectoryItem.PSIsContainer) {
        throw "Alias state path is not a directory: $Directory"
    }

    $Latest = $null

    try {
        foreach ($LeftPath in @($DirectoryItem.EnumerateFiles('left_*.png', [IO.SearchOption]::TopDirectoryOnly))) {
            if (($LeftPath.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($LeftPath.Name -notmatch '^left_([0-9]+)[.]png$') { continue }

            $EpochText = $Matches[1]
            $RightPath = Join-Path $Directory "right_${EpochText}.png"
            if (-not (Test-RegularNonReparseFile -Path $RightPath)) { continue }

            [int64]$Epoch = [int64]::Parse($EpochText, [Globalization.CultureInfo]::InvariantCulture)
            if ($null -eq $Latest -or $Epoch -gt $Latest) {
                $Latest = $Epoch
            }
        }
    }
    catch {
        throw "Failed to enumerate alias state directory '$Directory': $($_.Exception.Message)"
    }

    if ($null -eq $Latest) { return $null }
    return [string]$Latest
}

function Test-IsValidSourceName {
    param([AllowNull()][string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return $false }
    return [regex]::IsMatch($Value, $NoaaSourceNameRegex)
}

function Read-SourceNameMarker {
    param([Parameter(Mandatory)][string]$Marker)

    if (-not (Test-PathEntry -Path $Marker)) { return $null }
    if (-not (Test-RegularNonReparseFile -Path $Marker)) { return $null }

    $Value = [IO.File]::ReadAllText($Marker, [Text.Encoding]::ASCII)

    if ($Value.EndsWith("`r`n")) {
        $Value = $Value.Substring(0, $Value.Length - 2)
    }
    elseif ($Value.EndsWith("`n")) {
        $Value = $Value.Substring(0, $Value.Length - 1)
    }

    if ($Value.Contains("`r") -or $Value.Contains("`n")) { return $null }
    if (-not (Test-IsValidSourceName -Value $Value)) { return $null }
    return $Value
}

function Write-AtomicLine {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$Value
    )

    $Temporary = $null
    $Stream = $null

    for ($Attempt = 0; $Attempt -lt 32; $Attempt++) {
        $RandomPart = [IO.Path]::GetRandomFileName().Replace('.', '')
        $Candidate = "$Destination.tmp.$RandomPart"

        try {
            $Stream = [IO.File]::Open(
                $Candidate,
                [IO.FileMode]::CreateNew,
                [IO.FileAccess]::Write,
                [IO.FileShare]::None
            )
            $Temporary = $Candidate
            break
        }
        catch [System.IO.IOException] {
            if (Test-PathEntry -Path $Candidate) { continue }
            throw
        }
    }

    if (-not $Temporary -or -not $Stream) {
        throw "Could not reserve a temporary marker path for $Destination"
    }

    try {
        $Writer = [IO.StreamWriter]::new($Stream, [Text.Encoding]::ASCII)
        try {
            $Writer.NewLine = "`r`n"
            $Writer.WriteLine($Value)
        }
        finally {
            $Writer.Dispose()
        }
        $Stream = $null

        Move-Item -LiteralPath $Temporary -Destination $Destination -Force -ErrorAction Stop
    }
    catch {
        Remove-IfExistsBestEffort -Path $Temporary
        throw
    }
    finally {
        if ($Stream) { $Stream.Dispose() }
    }
}

function Write-AppliedSourceName {
    param(
        [Parameter(Mandatory)][string]$Marker,
        [Parameter(Mandatory)][string]$SourceName
    )

    if (-not (Test-IsValidSourceName -Value $SourceName)) {
        throw 'Refusing to write invalid applied NOAA source filename.'
    }

    try {
        Write-AtomicLine -Destination $Marker -Value $SourceName
    }
    catch {
        throw "Failed to update applied NOAA source marker: $Marker."
    }
}

function Test-SharedCanonicalsValid {
    param([Parameter(Mandatory)][string]$ExpectedSourceName)

    if (-not (Test-IsValidSourceName -Value $ExpectedSourceName)) { return $false }

    $StoredSourceName = Read-SourceNameMarker -Marker $SourceNameCanonical
    if ([string]::CompareOrdinal($StoredSourceName, $ExpectedSourceName) -ne 0) {
        Write-WarnLine 'Shared canonical NOAA source-name marker is missing, invalid, or inconsistent.'
        return $false
    }

    foreach ($Required in @(
        @{ Path = $SourceCanonical; Description = 'Required shared canonical source' },
        @{ Path = $LeftCanonical;   Description = 'Required shared canonical image' },
        @{ Path = $RightCanonical;  Description = 'Required shared canonical image' }
    )) {
        if (-not (Test-RegularNonReparseFile -Path $Required.Path)) {
            Write-WarnLine "$($Required.Description) is missing or invalid: $($Required.Path)"
            return $false
        }
    }

    try {
        Assert-JpegHeaderGeometry `
            -Description 'Shared canonical source' `
            -Path $SourceCanonical `
            -Expected $ExpectedSourceGeometry

        Assert-ImageGeometries `
            -Description 'Shared canonical wallpapers' `
            -ThreadLimit $ImageMagickReuseIdentifyLimit `
            -Paths @($LeftCanonical, $RightCanonical) `
            -Expected @($ExpectedOutputGeometry, $ExpectedOutputGeometry)
    }
    catch {
        Write-WarnLine $_.Exception.Message
        return $false
    }

    return $true
}

function New-VibraniumAliases {
    if (Test-PathEntry -Path $Run.LeftWallpaper) {
        throw "Refusing to overwrite existing Vibranium alias path: $($Run.LeftWallpaper)"
    }
    if (Test-PathEntry -Path $Run.RightWallpaper) {
        throw "Refusing to overwrite existing Vibranium alias path: $($Run.RightWallpaper)"
    }

    New-Item -ItemType HardLink -Path $Run.LeftWallpaper -Target $LeftCanonical -ErrorAction Stop | Out-Null
    $Run.LeftAliasCreated = $true

    New-Item -ItemType HardLink -Path $Run.RightWallpaper -Target $RightCanonical -ErrorAction Stop | Out-Null
    $Run.RightAliasCreated = $true

    Write-VerboseLine "Created Vibranium cache-busting alias pair for epoch $($Run.Epoch)."
}

# -----------------------------------------------------------------------------
# Image quality / rendering
# -----------------------------------------------------------------------------

function New-EmptyArtifactMetrics {
    return [pscustomobject]@{
        TotalBad          = [int64]0
        SuspiciousArea    = [int64]0
        SuspiciousWidth   = 0
        SuspiciousHeight  = 0
        SuspiciousDensity = 0
    }
}

function Get-SampledArtifactMetricsPair {
    param(
        [Parameter(Mandatory)][string]$LeftSamplePath,
        [Parameter(Mandatory)][string]$RightSamplePath
    )

    # Analyze both samples in one ImageMagick process, but keep them as two
    # independent connected-components operations. This removes one Windows
    # process startup without doubling the connected-components canvas.
    $LeftMarker  = '__LIVE_EARTH_LEFT__'
    $RightMarker = '__LIVE_EARTH_RIGHT__'

    $Arguments = @(
        '(',
            $LeftSamplePath,
            '-alpha', 'off',
            '-fuzz', $BadFillFuzzPercent,
            '-fill', 'black', '+opaque', $BadFillColor,
            '-fill', 'white', '-opaque', $BadFillColor,
            '-print', ($LeftMarker + '\n'),
            '-define', 'connected-components:verbose=true',
            '-define', 'connected-components:exclude-header=true',
            '-connected-components', '8',
            'null:',
        ')',
        '(',
            $RightSamplePath,
            '-alpha', 'off',
            '-fuzz', $BadFillFuzzPercent,
            '-fill', 'black', '+opaque', $BadFillColor,
            '-fill', 'white', '-opaque', $BadFillColor,
            '-print', ($RightMarker + '\n'),
            '-define', 'connected-components:verbose=true',
            '-define', 'connected-components:exclude-header=true',
            '-connected-components', '8',
            'null:',
        ')',
        'null:'
    )

    $Result = Invoke-MagickProcess `
        -Arguments $Arguments `
        -ThreadLimit $ImageMagickQualityThreadLimit `
        -MergeError

    if ($Result.ExitCode -ne 0) {
        throw 'Could not analyze sampled NOAA artifact regions.'
    }

    $LeftMetrics = New-EmptyArtifactMetrics
    $RightMetrics = New-EmptyArtifactMetrics
    $CurrentMetrics = $null
    [int]$LeftObjectCount = 0
    [int]$RightObjectCount = 0
    $FormatError = $false

    $RecordRegex = '^\s*\d+:\s+(\d+)x(\d+)\+(\d+)\+(\d+)\s+[0-9.]+,[0-9.]+\s+(\d+)\s+(\S+)\s*$'
    $WhiteRegex = '^(?:srgb\(255,255,255\)|gray\(255\)|#FFFFFF)$'
    $BlackRegex = '^(?:srgb\(0,0,0\)|gray\(0\)|#000000)$'

    foreach ($Line in $Result.Output) {
        $Text = ([string]$Line).TrimEnd()

        if ([string]::CompareOrdinal($Text.Trim(), $LeftMarker) -eq 0) {
            $CurrentMetrics = $LeftMetrics
            continue
        }
        if ([string]::CompareOrdinal($Text.Trim(), $RightMarker) -eq 0) {
            $CurrentMetrics = $RightMetrics
            continue
        }
        if ($Text -notmatch '^\s*\d+:') { continue }

        if ($null -eq $CurrentMetrics) {
            $FormatError = $true
            continue
        }

        if ([object]::ReferenceEquals($CurrentMetrics, $LeftMetrics)) {
            $LeftObjectCount++
        }
        else {
            $RightObjectCount++
        }

        if ($Text -notmatch $RecordRegex) {
            $FormatError = $true
            continue
        }

        $Width  = [int]$Matches[1]
        $Height = [int]$Matches[2]
        $Area   = [int64]$Matches[5]
        $Color  = [string]$Matches[6]

        if ($Color -match $WhiteRegex) {
            $CurrentMetrics.TotalBad += $Area

            [int64]$BboxArea = [int64]$Width * [int64]$Height
            $Density = if ($BboxArea -gt 0) {
                [int][Math]::Floor((($Area * 100.0) + ($BboxArea / 2.0)) / $BboxArea)
            }
            else {
                0
            }

            if ($Area -ge $RejectBadComponentArea -and
                $Width -ge $RejectBadComponentMinWidth -and
                $Height -ge $RejectBadComponentMinHeight -and
                $Density -ge $RejectBadComponentDensityPercent -and
                $Area -gt $CurrentMetrics.SuspiciousArea) {
                $CurrentMetrics.SuspiciousArea = $Area
                $CurrentMetrics.SuspiciousWidth = $Width
                $CurrentMetrics.SuspiciousHeight = $Height
                $CurrentMetrics.SuspiciousDensity = $Density
            }
        }
        elseif ($Color -notmatch $BlackRegex) {
            $FormatError = $true
        }
    }

    if ($LeftObjectCount -eq 0 -or $RightObjectCount -eq 0 -or $FormatError) {
        throw 'compute_sample_artifact_metrics: unrecognized connected-components record format'
    }

    return [pscustomobject]@{
        Left  = $LeftMetrics
        Right = $RightMetrics
    }
}

function Test-CropSampleMetrics {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)]$Metrics
    )

    Write-VerboseLine "Quality sample [$Label]: matching pixels=$($Metrics.TotalBad); suspicious component=$($Metrics.SuspiciousArea)px; bbox=$($Metrics.SuspiciousWidth)x$($Metrics.SuspiciousHeight); density=$($Metrics.SuspiciousDensity)%"

    if ($Metrics.TotalBad -ge $RejectBadPixelCount -and
        $Metrics.SuspiciousArea -ge $RejectBadComponentArea) {
        Write-WarnLine "NOAA source failed visual quality check for the $Label crop."
        Write-WarnLine "Detected a dense, block-like $BadFillColor-like region in the ${QualitySampleSize}x${QualitySampleSize} sample."
        Write-WarnLine "Total matching pixels: $($Metrics.TotalBad); suspicious component: $($Metrics.SuspiciousArea) px; bounding box: $($Metrics.SuspiciousWidth)x$($Metrics.SuspiciousHeight); density: $($Metrics.SuspiciousDensity)%."
        Write-WarnLine "Reject thresholds: total >= $RejectBadPixelCount, component >= $RejectBadComponentArea, width >= $RejectBadComponentMinWidth, height >= $RejectBadComponentMinHeight, density >= $RejectBadComponentDensityPercent%."
        return $false
    }

    return $true
}

function Test-CropSamplePairQuality {
    param(
        [Parameter(Mandatory)][string]$LeftSamplePath,
        [Parameter(Mandatory)][string]$RightSamplePath
    )

    try {
        $Pair = Get-SampledArtifactMetricsPair `
            -LeftSamplePath $LeftSamplePath `
            -RightSamplePath $RightSamplePath
    }
    catch {
        throw 'Source quality check could not analyze the NOAA left/right crop samples. Keeping current wallpapers and lock screen.'
    }

    # Preserve the old semantics: evaluate and report both sides even if one
    # already fails, then reject the frame for both wallpapers if either fails.
    $LeftPassed = Test-CropSampleMetrics `
        -Label 'left close view' `
        -Metrics $Pair.Left

    $RightPassed = Test-CropSampleMetrics `
        -Label 'right wide view' `
        -Metrics $Pair.Right

    return ($LeftPassed -and $RightPassed)
}

# -----------------------------------------------------------------------------
# Windows display integration / probe helpers
# -----------------------------------------------------------------------------

$script:WinRtBridgeInitialized = $false
$script:WinRtGenericAsTaskMethod = $null
$script:WinRtActionAsTaskMethod = $null

function Initialize-DesktopWallpaperInterop {
    $DesktopWallpaperType = 'LiveEarthV41.DesktopWallpaperApi' -as [type]
    $JpegHeaderType = 'LiveEarthV41.JpegHeaderApi' -as [type]

    if ($DesktopWallpaperType -and $JpegHeaderType) { return }
    if ($DesktopWallpaperType -or $JpegHeaderType) {
        throw 'An incompatible or partial LiveEarthV41 interop assembly is already loaded. Start a fresh PowerShell process and retry.'
    }

    $InteropAssembly = Join-Path $PSScriptRoot 'LiveEarth.DesktopWallpaper.dll'
    $InteropSource   = Join-Path $PSScriptRoot 'LiveEarth.DesktopWallpaper.cs'
    $BuildScript     = Join-Path $PSScriptRoot 'build_desktopwallpaper_interop.ps1'

    [void](Ensure-PrecompiledInteropAssembly `
        -Label 'DesktopWallpaper interop' `
        -DllPath $InteropAssembly `
        -SourcePath $InteropSource `
        -BuildScriptPath $BuildScript)

    if (-not (Test-RegularNonReparseFile -Path $InteropAssembly)) {
        throw "DesktopWallpaper interop assembly is missing or invalid: $InteropAssembly"
    }

    try {
        Add-Type -LiteralPath $InteropAssembly -ErrorAction Stop
    }
    catch {
        $Message = $_.Exception.GetBaseException().Message
        throw "Could not load DesktopWallpaper interop assembly '$InteropAssembly': $Message"
    }

    if (-not ('LiveEarthV41.DesktopWallpaperApi' -as [type])) {
        throw "DesktopWallpaper interop assembly loaded without the expected LiveEarthV41.DesktopWallpaperApi type: $InteropAssembly"
    }
    if (-not ('LiveEarthV41.JpegHeaderApi' -as [type])) {
        throw "DesktopWallpaper interop assembly loaded without the expected LiveEarthV41.JpegHeaderApi type: $InteropAssembly. Rebuild it with build_desktopwallpaper_interop.ps1 -Force."
    }

    Write-VerboseLine "Loaded precompiled DesktopWallpaper interop assembly: $InteropAssembly"
}

function Resolve-MonitorRouting {
    $Monitors = [LiveEarthV41.DesktopWallpaperApi]::GetMonitors()

    if ($Monitors.Count -ne 2) {
        throw "Expected exactly 2 desktop monitors; found $($Monitors.Count)."
    }

    $First = $Monitors[0]
    $Second = $Monitors[1]
    if ($First.Left -eq $Second.Left) {
        throw "Both monitors have the same left coordinate ($($First.Left)); refusing to guess physical left/right routing."
    }

    if ($First.Left -lt $Second.Left) {
        $Left = $First
        $Right = $Second
    }
    else {
        $Left = $Second
        $Right = $First
    }

    return [pscustomobject]@{ Left = $Left; Right = $Right }
}

function Write-MonitorRouting {
    param([Parameter(Mandatory)]$Routing)

    $Left = $Routing.Left
    $Right = $Routing.Right
    $LeftWidth = $Left.Right - $Left.Left
    $LeftHeight = $Left.Bottom - $Left.Top
    $RightWidth = $Right.Right - $Right.Left
    $RightHeight = $Right.Bottom - $Right.Top

    Write-Info 'Position-based routing confirmed from Windows virtual-desktop coordinates:'
    Write-Host "    Left  -> desktop monitor $($Left.Index) -> ($($Left.Left),$($Left.Top))-($($Left.Right),$($Left.Bottom)) -> ${LeftWidth}x${LeftHeight}"
    Write-Host "    Right -> desktop monitor $($Right.Index) -> ($($Right.Left),$($Right.Top))-($($Right.Right),$($Right.Bottom)) -> ${RightWidth}x${RightHeight}"
}

function Initialize-WinRtBridge {
    if ($script:WinRtBridgeInitialized) { return }

    Add-Type -AssemblyName System.Runtime.WindowsRuntime

    foreach ($Method in [System.WindowsRuntimeSystemExtensions].GetMethods()) {
        if ($Method.Name -ne 'AsTask' -or $Method.GetParameters().Count -ne 1) { continue }

        $ParameterTypeName = $Method.GetParameters()[0].ParameterType.Name
        if ($Method.IsGenericMethodDefinition -and $ParameterTypeName -eq 'IAsyncOperation`1') {
            $script:WinRtGenericAsTaskMethod = $Method
        }
        elseif (-not $Method.IsGenericMethodDefinition -and $ParameterTypeName -eq 'IAsyncAction') {
            $script:WinRtActionAsTaskMethod = $Method
        }

        if ($script:WinRtGenericAsTaskMethod -and $script:WinRtActionAsTaskMethod) { break }
    }

    if (-not $script:WinRtGenericAsTaskMethod) {
        throw 'Could not locate WinRT AsTask<T>(IAsyncOperation<T>).'
    }
    if (-not $script:WinRtActionAsTaskMethod) {
        throw 'Could not locate WinRT AsTask(IAsyncAction).'
    }

    $script:WinRtBridgeInitialized = $true
}

function Wait-WinRt {
    param(
        [Parameter(Mandatory)]$Operation,
        [Type]$ResultType,
        [Parameter(Mandatory)][string]$Description
    )

    try {
        Initialize-WinRtBridge

        if ($ResultType) {
            $Task = $script:WinRtGenericAsTaskMethod.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
            $Task.Wait(-1) | Out-Null
            return $Task.Result
        }

        $Task = $script:WinRtActionAsTaskMethod.Invoke($null, @($Operation))
        $Task.Wait(-1) | Out-Null
    }
    catch {
        $Message = $_.Exception.GetBaseException().Message
        throw "$Description failed: $Message"
    }
}

function Set-LockScreenImage {
    param([Parameter(Mandatory)][string]$Image)

    if (-not [Environment]::Is64BitProcess) {
        throw 'Lock-screen updating requires 64-bit PowerShell on this system.'
    }

    $ImageFile = [IO.FileInfo]::new($Image)
    if (-not $ImageFile.Exists) {
        throw "Lock-screen image does not exist: $Image"
    }

    [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime] | Out-Null
    [Windows.System.UserProfile.LockScreen, Windows.System.UserProfile, ContentType = WindowsRuntime] | Out-Null

    $ResolvedImage = $ImageFile.FullName
    $StorageFile = Wait-WinRt `
        -Operation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($ResolvedImage)) `
        -ResultType ([Windows.Storage.StorageFile]) `
        -Description "Opening lock-screen image '$ResolvedImage'"

    Wait-WinRt `
        -Operation ([Windows.System.UserProfile.LockScreen]::SetImageFileAsync($StorageFile)) `
        -Description "Setting lock-screen image '$ResolvedImage'"
}

# -----------------------------------------------------------------------------
# Runtime cleanup
# -----------------------------------------------------------------------------

function Clear-RunState {
    foreach ($Path in @(
        $Run.TempFile,
        $Run.PreCropCandidate,
        $Run.LeftSampleCandidate,
        $Run.RightSampleCandidate,
        $Run.LeftCandidate,
        $Run.RightCandidate,
        $Run.SourceNameCandidate
    )) {
        Remove-IfExistsBestEffort -Path $Path
    }

    # Remove only an empty staging directory. Unexpected contents are preserved.
    if ($Run.RunDir) {
        try {
            if ([IO.Directory]::Exists($Run.RunDir)) {
                [IO.Directory]::Delete($Run.RunDir, $false)
            }
        }
        catch {
            # Best-effort cleanup; preserve non-empty/unexpected state.
        }
    }

    if (-not $Run.ApplyStarted) {
        if ($Run.RightAliasCreated) { Remove-IfExistsBestEffort -Path $Run.RightWallpaper }
        if ($Run.LeftAliasCreated)  { Remove-IfExistsBestEffort -Path $Run.LeftWallpaper }
    }
}

# -----------------------------------------------------------------------------
# Mode / startup
# -----------------------------------------------------------------------------

function Initialize-PerRunState {
    foreach ($Directory in @($TargetDir, $AliasDir, $OtherAliasDir)) {
        [IO.Directory]::CreateDirectory($Directory) | Out-Null
    }
    Write-VerboseLine "State directories ready: target=$TargetDir; vibranium aliases=$AliasDir; rawhide aliases=$OtherAliasDir"

    # Microsecond UTC epoch, matching Rawhide's EPOCHREALTIME-derived alias style.
    $UnixEpochTicks = 621355968000000000L
    $NowTicks = [DateTimeOffset]::UtcNow.UtcDateTime.Ticks
    $Run.Epoch = [string][int64][Math]::Floor(($NowTicks - $UnixEpochTicks) / 10.0)

    $Run.LeftWallpaper  = Join-Path $AliasDir "left_$($Run.Epoch).png"
    $Run.RightWallpaper = Join-Path $AliasDir "right_$($Run.Epoch).png"

    Write-VerboseLine "Microsecond alias epoch: $($Run.Epoch)"
    Write-VerboseLine "Vibranium aliases: left=$($Run.LeftWallpaper); right=$($Run.RightWallpaper)"
}

function Wait-ForDesktopReady {
    # Login runs can start before Explorer has built the desktop or before both
    # monitors are visible to Windows. Poll for readiness rather than sleeping a
    # fixed time, and fail with the last reason if the desktop never settles.
    $Waited = [Diagnostics.Stopwatch]::StartNew()
    $Attempt = 0
    $LastReason = 'unknown'

    while ($true) {
        $Attempt++
        if (-not (Get-Process -Name 'explorer' -ErrorAction SilentlyContinue)) {
            $LastReason = 'explorer.exe is not running yet'
        }
        else {
            try {
                $Routing = Resolve-MonitorRouting
                Write-VerboseLine "Desktop ready after $Attempt attempt(s) in $([int]$Waited.Elapsed.TotalSeconds) s."
                return $Routing
            }
            catch {
                $LastReason = $_.Exception.Message
            }
        }

        if ($Waited.Elapsed.TotalSeconds -ge $DesktopReadyTimeoutSeconds) {
            throw "Desktop was not ready after $DesktopReadyTimeoutSeconds seconds: $LastReason"
        }
        Write-VerboseLine "Desktop not ready yet (attempt $Attempt): $LastReason"
        Start-Sleep -Seconds 2
    }
}

function Invoke-LiveEarthUpdate {
    Write-VerboseLine "Mode: $Mode"

    Invoke-ProfiledPhase -Name 'DesktopWallpaper interop init' -Action {
        Initialize-DesktopWallpaperInterop
    } | Out-Null
    $Routing = Invoke-ProfiledPhase -Name 'Monitor routing preflight' -Action {
        if ($Mode -eq 'login') { Wait-ForDesktopReady } else { Resolve-MonitorRouting }
    }

    if ($Mode -eq 'probe') {
        Write-MonitorRouting -Routing $Routing
        Write-Info 'Probe complete. No wallpaper, lock screen, shared file, or marker was changed.'
        $script:RunOutcome = 'probe'
        return
    }

    # Fail before touching shared Live Earth state if the current two-screen layout
    # cannot be routed safely. Set-CurrentImages validates it again later.
    Write-VerboseLine 'Windows two-screen routing preflight passed.'

    Invoke-ProfiledPhase -Name 'Dependency validation' -Action {
        Assert-Command 'magick.exe'
        Assert-Command $JpegTranExe
        Assert-Command 'curl.exe'
    } | Out-Null
    Write-VerboseLine "Runtime dependencies validated for mode: $Mode"

    Invoke-ProfiledPhase -Name 'Per-run state initialization' -Action { Initialize-PerRunState } | Out-Null

    $Continue = if ($Mode -eq 'fetch') {
        Initialize-Fetch
    }
    else {
        Initialize-Reuse
    }

    if (-not $Continue) {
        $script:RunOutcome = 'unchanged'
        return
    }

    Set-CurrentImages
    Complete-Success
    $script:RunOutcome = 'applied'
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

# Normal production runs are unchanged.  Only -Profile/-p/-Debug/-d enters the
# native Job Object controller.  If the precompiled helper is unavailable, keep
# the old in-process profiling path as a graceful fallback.
if ($ProfileEnabled -and -not $InternalProfileWorker) {
    if (Initialize-NativeProfileInterop) {
        $NativeProfileExitCode = Invoke-NativeProfileController
        exit $NativeProfileExitCode
    }
}

# A native-profile worker is assigned to its Job Object before this gate opens.
# Nothing included in Production profile or the update transaction occurs before
# the controller establishes its accounting baseline and signals GO.
if ($InternalProfileWorker) {
    Enter-NativeProfileWorkerGate
}

if ($ProfileEnabled) {
    $ProfileProcess = [Diagnostics.Process]::GetCurrentProcess()
    $ProfileProcess.Refresh()
    $ProfileProcessStartUserSeconds = $ProfileProcess.UserProcessorTime.TotalSeconds
    $ProfileProcessStartSystemSeconds = $ProfileProcess.PrivilegedProcessorTime.TotalSeconds
    $ProfileTotalStopwatch = [Diagnostics.Stopwatch]::StartNew()
}

$Mutex = [System.Threading.Mutex]::new($false, 'Local\UpdateEarthWallpaper')
$LockTaken = $false
$RunFailed = $false
$RunOutcome = 'none'
$FailureMessage = ''

try {
    $LockTaken = [bool](Invoke-ProfiledPhase -Name 'Update lock acquisition' -Action {
        try {
            return $Mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            # An abandoned mutex is already granted to this thread. Treat it like
            # flock's automatically recovered stale owner and continue safely.
            return $true
        }
    })

    if (-not $LockTaken) {
        Write-Info 'Another Live Earth update is already running. Exiting.'
    }
    else {
        Write-VerboseLine 'Acquired update lock: Local\UpdateEarthWallpaper'
        Invoke-LiveEarthUpdate
    }
}
catch {
    $RunFailed = $true
    $FailureMessage = $_.Exception.Message
    Write-LogLine -Level 'ERROR' -Message $FailureMessage
    Write-Error $_
}
finally {
    Invoke-ProfiledPhase -Name 'Runtime cleanup' -Action { Clear-RunState } | Out-Null

    if ($LockTaken) {
        try { $Mutex.ReleaseMutex() | Out-Null } catch { }
    }
    $Mutex.Dispose()

    # Record real outcomes only. Probe runs and busy exits must not replace the
    # status of a run in progress or the last real result.
    if ($RunFailed) {
        Write-StatusFile -Outcome 'failed' -Message $FailureMessage
    }
    elseif ($RunOutcome -eq 'applied' -or $RunOutcome -eq 'unchanged') {
        Write-StatusFile -Outcome $RunOutcome
    }

    if ($ProfileEnabled) {
        $ProfileTotalStopwatch.Stop()
        Write-ProfileSummary -TotalSeconds $ProfileTotalStopwatch.Elapsed.TotalSeconds
    }
}

if ($RunFailed) { exit 1 }