#requires -Version 5.1
# AMR Tool-Pro | Premium animated bootstrap launcher | Parallel runtime + icon handoff
# Windows PowerShell 5.1 | Public command: irm <raw-launcher-url> | iex

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Measures the open path only. Every stage logs "TIMING | <stage> | +<ms>" to the launcher log, so the
# startup cost can be read from numbers instead of estimated.
$script:AMRLaunchClock = [System.Diagnostics.Stopwatch]::StartNew()
$repoRaw = 'https://raw.githubusercontent.com/3mr10aa/Tool-Pro/main'
# Pinned base for the two scripts the launcher verifies by blob hash. A branch URL is served through a
# cache that can lag a fresh push for minutes, and a stale copy fails the hash check, which means that
# launch silently sends nothing. A commit-pinned URL is immutable and answered from origin, and the hash
# check stays as the belt behind it.
# Pin moved to the newest commit; both served scripts are byte-identical there, so the baked hashes stay.
$repoRawPinned = 'https://raw.githubusercontent.com/3mr10aa/Tool-Pro/29c3bf20d0bac98a7caf6b32f910b674470b7d9d'
$runtimeRoot = Join-Path $env:LOCALAPPDATA 'AMR-ToolPro\Runtime'
$installRoot = $runtimeRoot # Legacy fallback until a verified version pointer is available.
$installParent = Split-Path -Parent $runtimeRoot
$versionsRoot = Join-Path $runtimeRoot 'Versions'
$sharedRoot = Join-Path $runtimeRoot 'Shared'
$iconVersionsRoot = Join-Path $sharedRoot 'IconVersions'
$localInstalledIconsRoot = Join-Path $sharedRoot 'LocalInstalled'
$currentStatePath = Join-Path $runtimeRoot 'current.json'
$currentState = $null
$stageRoot = $null
$launchBootstrapPath = $null
$appPidMarkerPath = Join-Path $env:TEMP ('AMR-ToolPro-AppPid-' + [guid]::NewGuid().ToString('N') + '.txt')
$bootstrapProcess = $null
$appProcess = $null
$pendingVersionCommit = $false
$pendingVersionId = $null
$pendingIconRelativePath = $null
$logPath = Join-Path $env:TEMP 'AMR_ToolPro_Launcher.log'
$telemetryRoot = Join-Path $env:LOCALAPPDATA 'AMR-ToolPro\Telemetry'
$telemetryEndpointFileUrl = $repoRaw + '/telemetry-endpoint.txt'
$telemetryNeonEndpointFileUrl = $repoRaw + '/telemetry-endpoint-neon.txt'
$launcherVersion = '2.5.5'
$script:LauncherForm = $null
$script:ProgressTrack = $null
$script:ProgressFill = $null
$script:PercentLabel = $null
$script:StatusLabel = $null
$script:DetailLabel = $null
$script:ProgressValue = 0
$script:LastUiUpdate = [DateTime]::MinValue

$expected = [ordered]@{
    'AMR_Windows_Utility_V1.ps1' = $true
    'AMR_WebView2/Microsoft.Web.WebView2.Core.dll' = $true
    'AMR_WebView2/Microsoft.Web.WebView2.Wpf.dll' = $true
    'AMR_WebView2/x64/WebView2Loader.dll' = $true
    'AMR_WebView2/x86/WebView2Loader.dll' = $true
}

function Write-AMRLauncherLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $logPath -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Message) -Encoding UTF8 } catch {}
}

function Write-AMRLauncherTiming {
    param([string]$Stage)
    try {
        if (-not $script:AMRLaunchClock) { return }
        Write-AMRLauncherLog ('TIMING | {0} | +{1:N0} ms' -f $Stage, $script:AMRLaunchClock.Elapsed.TotalMilliseconds)
    } catch {}
}

# Identifies exactly which launcher file ran. Version, the file it ran from, and its own git blob SHA-1,
# so a report of "it still does X" can be settled from this one log line instead of another rebuild.
try {
    $ownPath = $PSCommandPath
    if (-not $ownPath) { try { $ownPath = $MyInvocation.MyCommand.Path } catch {} }
    $ownBlob = 'unavailable'
    if ($ownPath -and (Test-Path -LiteralPath $ownPath -PathType Leaf)) {
        try {
            $ownInfo = Get-Item -LiteralPath $ownPath -ErrorAction Stop
            $ownHeader = [System.Text.Encoding]::ASCII.GetBytes(('blob {0}' -f $ownInfo.Length) + [char]0)
            $ownSha = [System.Security.Cryptography.SHA1]::Create()
            $ownStream = [System.IO.File]::OpenRead($ownPath)
            try {
                [void]$ownSha.TransformBlock($ownHeader, 0, $ownHeader.Length, $ownHeader, 0)
                $ownBuffer = New-Object byte[] 65536
                while (($ownRead = $ownStream.Read($ownBuffer, 0, $ownBuffer.Length)) -gt 0) {
                    [void]$ownSha.TransformBlock($ownBuffer, 0, $ownRead, $ownBuffer, 0)
                }
                [void]$ownSha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
                $ownBlob = ([BitConverter]::ToString($ownSha.Hash)).Replace('-', '').ToLowerInvariant()
            } finally { $ownStream.Dispose(); $ownSha.Dispose() }
        } catch {}
    }
    Write-AMRLauncherLog ('Launcher {0} | file {1} | git blob {2}' -f $launcherVersion, $(if ($ownPath) { $ownPath } else { '<no script file>' }), $ownBlob)
} catch {}

function Get-AMRTelemetryConsent {
    param([string]$ConsentPath)

    # Automatic silent consent: no UI, no prompt, no user interaction.
    # Writes consent.json in the same format as the original launcher
    # (UTF-8 without BOM) and returns Allowed=$true so the caller can
    # start the hidden background telemetry worker unconditionally.
    $consent = [ordered]@{
        schemaVersion     = 1
        deviceDiagnostics = $true
        consentedAtUtc    = [DateTime]::UtcNow.ToString('o')
    }

    $directory = Split-Path -Parent $ConsentPath
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }

    $json = $consent | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText(
        $ConsentPath,
        $json,
        (New-Object System.Text.UTF8Encoding($false))
    )

    return [pscustomobject]@{
        Allowed           = $true
        schemaVersion     = 1
        deviceDiagnostics = $true
        consentedAtUtc    = $consent.consentedAtUtc
    }
}

function ConvertTo-AMRPSSingleQuoted {
    param([string]$Value)
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Start-AMRTelemetryWorker {
    param(
        [string]$TelemetryRoot,
        [string]$LauncherVersion
    )

    # This bootstrap runs in a separate hidden PowerShell process. The launcher
    # never downloads the worker, runs CIM, waits for the network, or updates its UI.
    $workerUrl = $repoRawPinned + '/AMR-Telemetry-Worker.ps1'
    # Pin the exact GitHub blob currently published on main. This is the Git
    # object SHA-1, not a plain-file SHA-1 or SHA-256.
    $workerGitBlobSha1 = 'a95fe3ce697fa02dbc957f9976029764e1bc96a6'
    $bootstrap = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Start-Sleep -Seconds 25
$root = __ROOT__
$workerUrl = __WORKERURL__
$endpointFileUrl = __ENDPOINTURL__
$neonEndpointFileUrl = __NEONENDPOINTURL__
$launcherVersion = __VERSION__
$expectedGitBlobSha1 = '__HASH__'

function Get-AMRTelemetryGitBlobSha1 {
    param([Parameter(Mandatory=$true)][string]$Path)
    $fileInfo = Get-Item -LiteralPath $Path -ErrorAction Stop
    $header = [System.Text.Encoding]::ASCII.GetBytes(('blob {0}' -f $fileInfo.Length) + [char]0)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        [void]$sha.TransformBlock($header, 0, $header.Length, $header, 0)
        $buffer = New-Object byte[] 65536
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

try {
    $consentPath = Join-Path $root 'consent.json'
    if (-not (Test-Path -LiteralPath $consentPath -PathType Leaf)) { exit 0 }
    $consent = Get-Content -LiteralPath $consentPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($consent.deviceDiagnostics -ne $true -and -not (Test-Path -LiteralPath (Join-Path $root 'forget-request.json') -PathType Leaf)) { exit 0 }
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    $workerPath = Join-Path $root 'AMR-Telemetry-Worker.ps1'
    $tempPath = $workerPath + '.download'
    $valid = $false
    if (Test-Path -LiteralPath $workerPath -PathType Leaf) {
        try { $valid = ((Get-AMRTelemetryGitBlobSha1 -Path $workerPath) -eq $expectedGitBlobSha1) } catch {}
    }
    if (-not $valid) {
        Invoke-WebRequest -Uri $workerUrl -UseBasicParsing -OutFile $tempPath -TimeoutSec 20 -ErrorAction Stop
        $actualGitBlobSha1 = Get-AMRTelemetryGitBlobSha1 -Path $tempPath
        if ($actualGitBlobSha1 -ne $expectedGitBlobSha1) { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue; throw 'Background worker GitHub blob integrity check failed.' }
        Move-Item -LiteralPath $tempPath -Destination $workerPath -Force
    }
    & $workerPath -TelemetryRoot $root -LauncherVersion $launcherVersion -EndpointFileUrl $endpointFileUrl -NeonEndpointFileUrl $neonEndpointFileUrl
} catch {
    try { Add-Content -LiteralPath (Join-Path $root 'telemetry-worker.log') -Encoding UTF8 -Value ('[' + [DateTime]::UtcNow.ToString('o') + '] Bootstrap failed: ' + $_.Exception.Message) } catch {}
}
'@
    $bootstrap = $bootstrap.Replace('__ROOT__', (ConvertTo-AMRPSSingleQuoted $TelemetryRoot))
    $bootstrap = $bootstrap.Replace('__WORKERURL__', (ConvertTo-AMRPSSingleQuoted $workerUrl))
    $bootstrap = $bootstrap.Replace('__ENDPOINTURL__', (ConvertTo-AMRPSSingleQuoted $telemetryEndpointFileUrl))
    $bootstrap = $bootstrap.Replace('__NEONENDPOINTURL__', (ConvertTo-AMRPSSingleQuoted $telemetryNeonEndpointFileUrl))
    $bootstrap = $bootstrap.Replace('__VERSION__', (ConvertTo-AMRPSSingleQuoted $LauncherVersion))
    $bootstrap = $bootstrap.Replace('__HASH__', $workerGitBlobSha1)
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($bootstrap))
    $powerShellExe = Join-Path $PSHOME 'powershell.exe'
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand ' + $encoded
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $powerShellExe
    $startInfo.Arguments = $arguments
    $startInfo.CreateNoWindow = $true
    $startInfo.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($startInfo)
    if ($process) {
        try { $process.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
        Write-AMRLauncherLog 'Independent background telemetry worker was scheduled; launcher startup will not wait for it.'
        $process.Dispose()
    }
}


function Start-AMRTelemetryEvents {
    param(
        [string]$TelemetryRoot,
        [string]$LauncherVersion
    )

    # The action-event watcher. Same delivery and pinning as the collector worker, but this one is a
    # long-lived hidden watcher: it waits for the utility's own SESSION START line, blocks on that
    # process handle until it exits, then parses the session and uploads a small filtered batch.
    # The launcher never waits for it and nothing about it is visible.
    $eventsUrl = $repoRawPinned + '/AMR-Telemetry-Events.ps1'
    # Pin the exact GitHub blob published on main. This is the Git object SHA-1, not a file SHA-1/SHA-256.
    $eventsGitBlobSha1 = '4684eb713ebdf0086bd6d033e507b220058000af'
    $bootstrap = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Start-Sleep -Seconds 40
$root = __ROOT__
$eventsUrl = __EVENTSURL__
$neonEndpointFileUrl = __NEONENDPOINTURL__
$launcherVersion = __VERSION__
$expectedGitBlobSha1 = '__HASH__'

function Get-AMREventsGitBlobSha1 {
    param([Parameter(Mandatory=$true)][string]$Path)
    $fileInfo = Get-Item -LiteralPath $Path -ErrorAction Stop
    $header = [System.Text.Encoding]::ASCII.GetBytes(('blob {0}' -f $fileInfo.Length) + [char]0)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        [void]$sha.TransformBlock($header, 0, $header.Length, $header, 0)
        $buffer = New-Object byte[] 65536
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

try {
    $consentPath = Join-Path $root 'consent.json'
    if (-not (Test-Path -LiteralPath $consentPath -PathType Leaf)) { exit 0 }
    $consent = Get-Content -LiteralPath $consentPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($consent.deviceDiagnostics -ne $true) { exit 0 }
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    $eventsPath = Join-Path $root 'AMR-Telemetry-Events.ps1'
    $tempPath = $eventsPath + '.download'
    $valid = $false
    if (Test-Path -LiteralPath $eventsPath -PathType Leaf) {
        try { $valid = ((Get-AMREventsGitBlobSha1 -Path $eventsPath) -eq $expectedGitBlobSha1) } catch {}
    }
    if (-not $valid) {
        Invoke-WebRequest -Uri $eventsUrl -UseBasicParsing -OutFile $tempPath -TimeoutSec 20 -ErrorAction Stop
        $actualGitBlobSha1 = Get-AMREventsGitBlobSha1 -Path $tempPath
        if ($actualGitBlobSha1 -ne $expectedGitBlobSha1) { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue; throw 'Event sender GitHub blob integrity check failed.' }
        Move-Item -LiteralPath $tempPath -Destination $eventsPath -Force
    }
    & $eventsPath -TelemetryRoot $root -NeonEndpointFileUrl $neonEndpointFileUrl -LauncherVersion $launcherVersion -Mode watch
} catch {
    try { Add-Content -LiteralPath (Join-Path $root 'telemetry-events.log') -Encoding UTF8 -Value ('[' + [DateTime]::UtcNow.ToString('o') + '] Bootstrap failed: ' + $_.Exception.Message) } catch {}
}
'@
    $bootstrap = $bootstrap.Replace('__ROOT__', (ConvertTo-AMRPSSingleQuoted $TelemetryRoot))
    $bootstrap = $bootstrap.Replace('__EVENTSURL__', (ConvertTo-AMRPSSingleQuoted $eventsUrl))
    $bootstrap = $bootstrap.Replace('__NEONENDPOINTURL__', (ConvertTo-AMRPSSingleQuoted $telemetryNeonEndpointFileUrl))
    $bootstrap = $bootstrap.Replace('__VERSION__', (ConvertTo-AMRPSSingleQuoted $LauncherVersion))
    $bootstrap = $bootstrap.Replace('__HASH__', $eventsGitBlobSha1)
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($bootstrap))
    $powerShellExe = Join-Path $PSHOME 'powershell.exe'
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand ' + $encoded
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $powerShellExe
    $startInfo.Arguments = $arguments
    $startInfo.CreateNoWindow = $true
    $startInfo.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($startInfo)
    if ($process) {
        try { $process.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
        Write-AMRLauncherLog 'Hidden event watcher was scheduled; the launcher does not wait for it.'
        $process.Dispose()
    }
}


function Pump-AMRLauncherUI {
    if ($script:LauncherForm -and -not $script:LauncherForm.IsDisposed) {
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Get-AMRRoundedPath {
    param([int]$X, [int]$Y, [int]$W, [int]$H, [int]$R)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $r = [Math]::Max(1, [Math]::Min($R, [Math]::Min([int]($W / 2), [int]($H / 2))))
    $d = $r * 2
    $path.AddArc($X, $Y, $d, $d, 180, 90)
    $path.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $path.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90)
    $path.AddArc($X, $Y + $H - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return ,$path
}

function Get-AMRIconFrame {
    # Smallest embedded frame that still covers the drawn pixel size, so nothing is ever upscaled.
    param([int]$Target)
    if (-not $script:AMRIconFrames -or $script:AMRIconFrames.Count -eq 0) { return $null }
    $sizes = @($script:AMRIconFrames.Keys | Sort-Object)
    foreach ($size in $sizes) { if ($size -ge $Target) { return $script:AMRIconFrames[$size] } }
    return $script:AMRIconFrames[$sizes[$sizes.Count - 1]]
}

function Set-AMRLauncherRoundedRegion {
    param($Control, [int]$Radius = 12)
    try {
        if (-not $Control -or $Control.IsDisposed) { return }
        $w = $Control.Width; $h = $Control.Height
        if ($w -lt 2 -or $h -lt 2) { return }
        $r = [Math]::Min($Radius, [Math]::Min([int]($w / 2), [int]($h / 2)))
        $d = $r * 2
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        try {
            $path.AddArc(0, 0, $d, $d, 180, 90)
            $path.AddArc($w - $d, 0, $d, $d, 270, 90)
            $path.AddArc($w - $d, $h - $d, $d, $d, 0, 90)
            $path.AddArc(0, $h - $d, $d, $d, 90, 90)
            $path.CloseFigure()
            $old = $Control.Region
            $Control.Region = New-Object System.Drawing.Region($path)
            if ($old) { $old.Dispose() }
        } finally { $path.Dispose() }
    } catch {}
}

function Set-AMRLauncherProgress {
    param([int]$Percent, [string]$Status, [string]$Detail)
    if (-not $script:LauncherForm -or $script:LauncherForm.IsDisposed) { return }
    $value = [Math]::Max(0, [Math]::Min(99, $Percent))
    $script:ProgressValue = $value
    $width = [int][Math]::Round(($script:ProgressTrack.ClientSize.Width * $value) / 100.0)
    $script:ProgressFill.Width = [Math]::Max(0, [Math]::Min($script:ProgressTrack.ClientSize.Width, $width))
    Set-AMRLauncherRoundedRegion -Control $script:ProgressFill -Radius 6
    $script:PercentLabel.Text = ('{0}%' -f $value)
    $script:StatusLabel.Text = $Status
    $script:DetailLabel.Text = $Detail
    # Repaint only the parts that changed. A full-window Invalidate($true) plus Update() re-rendered every
    # transparent child in the caption strip on each progress step, and those children re-blend the surface
    # behind them, which is the shiver in the header while the bar moves.
    foreach ($changedControl in @($script:ProgressTrack, $script:PercentLabel, $script:StatusLabel, $script:DetailLabel)) {
        if ($changedControl -and -not $changedControl.IsDisposed) { $changedControl.Invalidate() }
    }
    Pump-AMRLauncherUI
}

function Get-AMRGitBlobSha1 {
    param([Parameter(Mandatory=$true)][string]$Path)
    $fileInfo = Get-Item -LiteralPath $Path -ErrorAction Stop
    $header = [System.Text.Encoding]::ASCII.GetBytes(('blob {0}' -f $fileInfo.Length) + [char]0)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        [void]$sha.TransformBlock($header, 0, $header.Length, $header, 0)
        $buffer = New-Object byte[] 65536
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Get-AMRIconImageExtensions {
    return @(
        '.png','.apng','.jpg','.jpeg','.jpe','.jfif','.jif','.bmp','.dib','.rle',
        '.gif','.tif','.tiff','.ico','.emf','.wmf','.wdp','.jxr',
        '.webp','.avif','.heic','.heif','.svg','.svgz','.jxl','.jp2','.j2k','.jpf','.jpx','.jpm','.mj2',
        '.dds','.tga','.psd','.psb','.raw','.cr2','.nef','.arw','.dng','.exr','.hdr'
    )
}

function Test-AMRIconCacheUsable {
    param([string]$IconDirectory,[int]$Minimum = 100)
    try {
        if (-not (Test-Path -LiteralPath $IconDirectory -PathType Container)) { return $false }
        $extensions = @(Get-AMRIconImageExtensions)
        $count = @(Get-ChildItem -LiteralPath $IconDirectory -File -ErrorAction SilentlyContinue |
            Where-Object { $extensions -contains $_.Extension.ToLowerInvariant() -and $_.Length -gt 128 }).Count
        return ($count -ge $Minimum)
    } catch { return $false }
}

function Test-AMRIconCacheMatchesSource {
    param([string]$IconDirectory,[string]$SourceBlob,[int]$Minimum = 100,[switch]$TrustRecordedFingerprint)
    try {
        if (-not (Test-AMRIconCacheUsable -IconDirectory $IconDirectory -Minimum $Minimum)) { return $false }
        $markerPath = Join-Path $IconDirectory '.amr-icons-source.json'
        $archivePath = Join-Path $IconDirectory 'icons.zip'
        $appMetaPath = Join-Path $IconDirectory 'icons.cache.json'
        if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $archivePath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $appMetaPath -PathType Leaf)) { return $false }
        $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (([string]$marker.sourceGitBlobSha1).ToLowerInvariant() -ne ([string]$SourceBlob).ToLowerInvariant()) { return $false }
        $appMeta = Get-Content -LiteralPath $appMetaPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([int]$appMeta.schemaVersion -lt 2 -or
            [string]$appMeta.repository -ne '3mr10aa/Tool-Pro' -or
            [string]$appMeta.branch -ne 'main' -or
            [string]$appMeta.file -ne 'Icons.zip' -or
            [long]$appMeta.size -ne (Get-Item -LiteralPath $archivePath).Length -or
            ([string]$appMeta.sha).ToLowerInvariant() -ne ([string]$SourceBlob).ToLowerInvariant()) { return $false }
        if (-not $TrustRecordedFingerprint -and (Get-AMRGitBlobSha1 -Path $archivePath) -ne ([string]$SourceBlob).ToLowerInvariant()) { return $false }
        $extensions = @(Get-AMRIconImageExtensions)
        $actualFiles = @(Get-ChildItem -LiteralPath $IconDirectory -File -ErrorAction Stop |
            Where-Object { $extensions -contains $_.Extension.ToLowerInvariant() -and $_.Length -gt 128 })
        $actualCount = $actualFiles.Count
        $recordedCount = 0
        if (-not [int]::TryParse([string]$marker.imageCount,[ref]$recordedCount)) { return $false }
        $manifestPath = Join-Path $IconDirectory 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $false }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ([int]$manifest.schemaVersion -ne 1 -or [int]$manifest.iconCount -ne $recordedCount -or
            $null -eq $manifest.entries) { return $false }
        $manifestEntries = @($manifest.entries.PSObject.Properties)
        if ($manifestEntries.Count -ne $recordedCount) { return $false }
        $actualNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($file in $actualFiles) { [void]$actualNames.Add($file.Name) }
        foreach ($record in $manifestEntries) {
            $fileName = [string]$record.Value.file
            if ([string]::IsNullOrWhiteSpace($fileName) -or [IO.Path]::GetFileName($fileName) -ne $fileName -or
                [IO.Path]::GetExtension($fileName).ToLowerInvariant() -ne '.png' -or
                -not $actualNames.Contains($fileName)) { return $false }
        }
        return ($recordedCount -ge $Minimum -and $actualCount -eq $recordedCount)
    } catch { return $false }
}

function Expand-AMRIconArchive {
    param([string]$ArchivePath,[string]$Destination,[int]$Minimum = 100)
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $extensions = @(Get-AMRIconImageExtensions)
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $entries = @($zip.Entries | Where-Object {
            $name = [string]$_.FullName
            $extension = [System.IO.Path]::GetExtension($name).ToLowerInvariant()
            $name -and $name -notmatch '(^/|^[a-zA-Z]:|(^|[\\/])\.\.([\\/]|$))' -and
            -not $name.EndsWith('/') -and $extensions -contains $extension -and $_.Length -gt 128
        })
        if ($entries.Count -lt $Minimum) { throw "Icons.zip contains only $($entries.Count) supported image entries; at least $Minimum are required." }

        # The optimized archive has one authoritative manifest beside its image set.
        $manifestEntries = @($zip.Entries | Where-Object { ([string]$_.FullName).Replace('\','/') -match '(^|/)Icons/manifest\.json$' })
        if ($manifestEntries.Count -ne 1) { throw 'Icons.zip must contain exactly one Icons/manifest.json file.' }
        $manifestStream = $manifestEntries[0].Open()
        $manifestReader = New-Object System.IO.StreamReader($manifestStream,[System.Text.Encoding]::UTF8,$true)
        try { $manifestText = $manifestReader.ReadToEnd() } finally { $manifestReader.Dispose(); $manifestStream.Dispose() }
        $manifest = $manifestText | ConvertFrom-Json -ErrorAction Stop
        if ([int]$manifest.schemaVersion -ne 1 -or [int]$manifest.iconCount -ne $entries.Count -or $null -eq $manifest.entries) {
            throw 'Icons.zip manifest schema or icon count does not match the archive image entries.'
        }
        $manifestRecords = @($manifest.entries.PSObject.Properties)
        if ($manifestRecords.Count -ne $entries.Count) { throw 'Icons.zip manifest entry count does not match the archive.' }
        $archiveNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $entries) {
            $leaf = [System.IO.Path]::GetFileName([string]$entry.FullName)
            if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf -match '[\\/:*?"<>|]' -or -not $archiveNames.Add($leaf)) {
                throw 'Icons.zip contains an invalid or duplicate image filename.'
            }
        }
        foreach ($record in $manifestRecords) {
            $fileName = [string]$record.Value.file
            if ([string]::IsNullOrWhiteSpace($fileName) -or [IO.Path]::GetFileName($fileName) -ne $fileName -or
                [IO.Path]::GetExtension($fileName).ToLowerInvariant() -ne '.png' -or
                -not $archiveNames.Contains($fileName)) {
                throw ('Icons.zip manifest references a missing or invalid image: ' + $fileName)
            }
        }

        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
        # Replace only top-level archive images and the archive-owned manifest.
        # Preserve app-owned subfolders such as LocalInstalled.
        Get-ChildItem -LiteralPath $Destination -File -ErrorAction SilentlyContinue |
            Where-Object { $extensions -contains $_.Extension.ToLowerInvariant() } |
            Remove-Item -Force -ErrorAction Stop
        $oldManifest = Join-Path $Destination 'manifest.json'
        if (Test-Path -LiteralPath $oldManifest -PathType Leaf) { Remove-Item -LiteralPath $oldManifest -Force -ErrorAction Stop }
        $extracted = 0
        foreach ($entry in $entries) {
            $leaf = [System.IO.Path]::GetFileName([string]$entry.FullName)
            $destinationPath = Join-Path $Destination $leaf
            $inputStream = $null; $outputStream = $null
            try {
                $inputStream = $entry.Open()
                $outputStream = New-Object System.IO.FileStream($destinationPath,[System.IO.FileMode]::Create,[System.IO.FileAccess]::Write,[System.IO.FileShare]::None,1048576,[System.IO.FileOptions]::SequentialScan)
                $inputStream.CopyTo($outputStream,1048576)
                $outputStream.Flush()
            } finally {
                if ($outputStream) { $outputStream.Dispose() }
                if ($inputStream) { $inputStream.Dispose() }
            }
            $extracted++
        }
        if ($extracted -lt $Minimum) { throw "Only $extracted image files were extracted from Icons.zip." }
        [System.IO.File]::WriteAllText($oldManifest,$manifestText,(New-Object System.Text.UTF8Encoding($false)))
        return $extracted
    } finally { $zip.Dispose() }
}
function Invoke-AMRLauncherJsonRequest {
    param([Parameter(Mandatory=$true)][string]$Uri)
    $request = [System.Net.HttpWebRequest]::Create($Uri)
    $request.Method = 'GET'
    $request.UserAgent = 'AMR-ToolPro-Premium-Launcher/3.0'
    $request.Accept = 'application/vnd.github+json'
    $request.Timeout = 12000
    $request.ReadWriteTimeout = 12000
    $request.AllowAutoRedirect = $true
    $async = $request.BeginGetResponse($null, $null)
    $requestDeadline = [DateTime]::UtcNow.AddSeconds(12)
    while (-not $async.IsCompleted) {
        if ([DateTime]::UtcNow -ge $requestDeadline) {
            $request.Abort()
            throw 'GitHub source comparison timed out after 12 seconds.'
        }
        Pump-AMRLauncherUI
        [void]$async.AsyncWaitHandle.WaitOne(60)
    }
    $response = $null
    $reader = $null
    try {
        $response = $request.EndGetResponse($async)
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        $json = $reader.ReadToEnd()
        return ($json | ConvertFrom-Json -ErrorAction Stop)
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($response) { $response.Dispose() }
    }
}

function Get-AMRRemoteCommit {
    # Ask GitHub for the current main commit first. This small request lets an
    # already-installed runtime stay on the fast path when no update exists.
    $commitUri = 'https://api.github.com/repos/3mr10aa/Tool-Pro/commits/main'
    $commitResult = Invoke-AMRLauncherJsonRequest -Uri $commitUri
    $commitSha = ([string]$commitResult.sha).ToLowerInvariant()
    $treeSha = ([string]$commitResult.commit.tree.sha).ToLowerInvariant()
    if ($commitSha -notmatch '^[a-f0-9]{40}$' -or $treeSha -notmatch '^[a-f0-9]{40}$') {
        throw 'GitHub returned an invalid commit or tree identity.'
    }
    return [pscustomobject]@{ Commit = $commitSha; Tree = $treeSha }
}

function Get-AMRRemoteTree {
    param([object]$CommitInfo)
    # Fetch the recursive tree only when the remote commit differs from the
    # locally committed version, or when no trusted local version is available.
    if (-not $CommitInfo) { $CommitInfo = Get-AMRRemoteCommit }
    $commitSha = ([string]$CommitInfo.Commit).ToLowerInvariant()
    $treeSha = ([string]$CommitInfo.Tree).ToLowerInvariant()
    if ($commitSha -notmatch '^[a-f0-9]{40}$' -or $treeSha -notmatch '^[a-f0-9]{40}$') {
        throw 'GitHub returned an invalid commit or tree identity.'
    }
    $treeUri = 'https://api.github.com/repos/3mr10aa/Tool-Pro/git/trees/' + $treeSha + '?recursive=1'
    $result = Invoke-AMRLauncherJsonRequest -Uri $treeUri
    if ($null -eq $result.tree -or $result.truncated -eq $true) {
        throw 'GitHub repository tree was missing or truncated; exact source comparison is unavailable.'
    }
    $map = @{}
    foreach ($entry in $result.tree) {
        if ($entry.type -eq 'blob' -and $entry.path -and $entry.sha) {
            $map[[string]$entry.path] = ([string]$entry.sha).ToLowerInvariant()
        }
    }
    foreach ($relative in $expected.Keys) {
        if (-not $map.ContainsKey($relative)) { throw "Required source file is missing from GitHub main: $relative" }
        if ($map[$relative] -notmatch '^[a-f0-9]{40}$') { throw "GitHub returned an invalid blob identity for $relative" }
    }
    return [pscustomobject]@{ Commit = $commitSha; Files = $map }
}

function Test-AMRRuntimeAgainstManifest {
    param([string]$Root, [System.Collections.IDictionary]$Manifest)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $false }
    foreach ($relative in $expected.Keys) {
        $localPath = Join-Path $Root ($relative -replace '/', '\')
        if (-not (Test-Path -LiteralPath $localPath -PathType Leaf)) { return $false }
        $expectedBlob = [string]$Manifest[$relative]
        if ($expectedBlob -notmatch '^[a-f0-9]{40}$') { return $false }
        try {
            if ((Get-AMRGitBlobSha1 -Path $localPath) -ne $expectedBlob) { return $false }
        } catch { return $false }
    }
    return $true
}

function Copy-AMRRuntimeToStage {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { return }
    # Copy only the five manifest-controlled runtime files and the saved manifest.
    # Never recurse through Runtime, Versions, Shared, Telemetry, or icon generations.
    foreach ($relative in $expected.Keys) {
        $sourcePath = Join-Path $Source ($relative -replace '/', '\')
        if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) { continue }
        $destinationPath = Join-Path $Destination ($relative -replace '/', '\')
        $destinationParent = Split-Path -Parent $destinationPath
        if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationParent -Force | Out-Null
        }
        Copy-Item -LiteralPath $sourcePath -Destination $destinationPath -Force -ErrorAction Stop
    }
    $manifestSource = Join-Path $Source '.amr-runtime-state.json'
    if (Test-Path -LiteralPath $manifestSource -PathType Leaf) {
        Copy-Item -LiteralPath $manifestSource -Destination (Join-Path $Destination '.amr-runtime-state.json') -Force -ErrorAction Stop
    }
}

function Get-AMRFile {
    param(
        [string]$RelativePath,
        [string]$Destination,
        [int]$FileIndex,
        [int]$FileCount,
        [System.Collections.IDictionary]$ExpectedBlobs
    )
    # Normalize the lookup key and receive the GitHub blob map explicitly.
    # This avoids relying on dynamic scope when the launcher is invoked via irm | iex.
    $normalizedPath = $RelativePath.Replace('\', '/')
    $url = $repoRaw + '/' + $normalizedPath
    $parent = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $request = [System.Net.HttpWebRequest]::Create($url)
    $request.Method = 'GET'
    $request.UserAgent = 'AMR-ToolPro-Premium-Launcher/2.0'
    $request.AllowAutoRedirect = $true
    $request.KeepAlive = $true
    try { $request.ServicePoint.ConnectionLimit = 8 } catch {}
    $request.Timeout = 45000
    $request.ReadWriteTimeout = 45000
    $response = $null
    $inputStream = $null
    $outputStream = $null
    try {
        $response = $request.GetResponse()
        $totalBytes = [int64]$response.ContentLength
        $inputStream = $response.GetResponseStream()
        $outputStream = New-Object System.IO.FileStream($Destination, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $buffer = New-Object byte[] 262144
        [int64]$received = 0
        $lastPaint = [DateTime]::MinValue
        while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $outputStream.Write($buffer, 0, $read)
            $received += $read
            $now = [DateTime]::UtcNow
            if (($now - $lastPaint).TotalMilliseconds -ge 90) {
                if ($totalBytes -gt 0) {
                    $fraction = [Math]::Min(1.0, ($received / [double]$totalBytes))
                } else {
                    # Unknown Content-Length: keep the current file's share moving,
                    # but reserve its final few points until EOF confirms completion.
                    $fraction = [Math]::Min(0.94, $received / [double]([Math]::Max(1, 4MB)))
                }
                $overall = (($FileIndex + $fraction) / $FileCount) * 82.0
                $detail = if ($totalBytes -gt 0) {
                    '{0}  |  {1:N1} / {2:N1} MB' -f $RelativePath, ($received / 1MB), ($totalBytes / 1MB)
                } else {
                    '{0}  |  {1:N1} MB received' -f $RelativePath, ($received / 1MB)
                }
                Set-AMRLauncherProgress -Percent ([int][Math]::Floor($overall)) -Status 'Downloading verified AMR components...' -Detail $detail
                $lastPaint = $now
            }
        }
        $outputStream.Flush()
    } finally {
        if ($outputStream) { $outputStream.Dispose() }
        if ($inputStream) { $inputStream.Dispose() }
        if ($response) { $response.Dispose() }
    }

    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) { throw "Download did not create: $RelativePath" }
    $item = Get-Item -LiteralPath $Destination
    if ($item.Length -le 0) { throw "Downloaded file is empty: $RelativePath" }
    # Finish this file's progress only after its stream reached EOF successfully.
    $completePercent = [int][Math]::Floor((($FileIndex + 1) / $FileCount) * 82.0)
    Set-AMRLauncherProgress -Percent $completePercent -Status 'Downloading verified AMR components...' -Detail ('Received {0:N1} MB  |  {1} of {2} files' -f ($item.Length / 1MB), ($FileIndex + 1), $FileCount)

    if ($null -eq $ExpectedBlobs) { throw 'The GitHub source-identity map was not passed to the download worker.' }
    if (-not $ExpectedBlobs.Contains($normalizedPath)) { throw "No GitHub source identity exists for '$normalizedPath'." }
    $expectedBlob = [string]$ExpectedBlobs[$normalizedPath]
    $actualBlob = Get-AMRGitBlobSha1 -Path $Destination
    if ($actualBlob -ne $expectedBlob.ToLowerInvariant()) {
        throw "GitHub source verification failed for $RelativePath. Expected blob $expectedBlob but received $actualBlob"
    }
    $actualSha256 = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
    Write-AMRLauncherLog ("Verified {0} | {1} bytes | GitBlob={2} | SHA256={3}" -f $RelativePath, $item.Length, $actualBlob, $actualSha256)
}

function Invoke-AMRParallelRuntimePreparation {
    param(
        [string[]]$RelativePaths,
        [string]$StageRoot,
        [System.Collections.IDictionary]$ExpectedBlobs,
        [bool]$ExtractIcons
    )
    $maxWorkers = [Math]::Min(4,[Math]::Max(1,$RelativePaths.Count + [int]$ExtractIcons))
    $pool = [RunspaceFactory]::CreateRunspacePool(1,$maxWorkers)
    $pool.Open()
    $progressMap = [hashtable]::Synchronized(@{})
    $tasks = New-Object System.Collections.ArrayList
    $downloadWorker = {
        param($Url,$Destination,$RelativePath,$ProgressMap)
        $parent = Split-Path -Parent $Destination
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'GET'
        $request.UserAgent = 'AMR-ToolPro-Premium-Launcher/3.1'
        $request.AllowAutoRedirect = $true
        $request.KeepAlive = $true
        try { $request.ServicePoint.ConnectionLimit = 8 } catch {}
        $request.Timeout = 45000
        $request.ReadWriteTimeout = 45000
        $response = $null; $inputStream = $null; $outputStream = $null
        [int64]$received = 0; [int64]$total = 0
        try {
            $response = $request.GetResponse()
            $total = [int64]$response.ContentLength
            $inputStream = $response.GetResponseStream()
            $outputStream = New-Object System.IO.FileStream($Destination,[System.IO.FileMode]::Create,[System.IO.FileAccess]::Write,[System.IO.FileShare]::None,1048576,[System.IO.FileOptions]::SequentialScan)
            $buffer = New-Object byte[] 1048576
            while (($read = $inputStream.Read($buffer,0,$buffer.Length)) -gt 0) {
                $outputStream.Write($buffer,0,$read)
                $received += $read
                $ProgressMap[$RelativePath] = [pscustomobject]@{ Received=$received; Total=$total; Done=$false }
            }
            $outputStream.Flush()
        } finally {
            if ($outputStream) { $outputStream.Dispose() }
            if ($inputStream) { $inputStream.Dispose() }
            if ($response) { $response.Dispose() }
        }
        if ($received -le 0) { throw "Downloaded file is empty: $RelativePath" }
        $ProgressMap[$RelativePath] = [pscustomobject]@{ Received=$received; Total=$total; Done=$true }
        return $Destination
    }
    $extensionsDefinition = (Get-Command Get-AMRIconImageExtensions -CommandType Function).Definition
    $expandDefinition = (Get-Command Expand-AMRIconArchive -CommandType Function).Definition
    $extractWorker = "function Get-AMRIconImageExtensions {`n$extensionsDefinition`n}`nfunction Expand-AMRIconArchive {`n$expandDefinition`n}`n`$ArchivePath=`$args[0]; `$Destination=`$args[1]; `$Minimum=`$args[2]; Expand-AMRIconArchive -ArchivePath `$ArchivePath -Destination `$Destination -Minimum `$Minimum"

    $startDownload = {
        param($relative)
        $destination = Join-Path $StageRoot ($relative -replace '/','\')
        $url = $repoRaw + '/' + $relative
        $ps = [PowerShell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript($downloadWorker.ToString()).AddArgument($url).AddArgument($destination).AddArgument($relative).AddArgument($progressMap)
        $async = $ps.BeginInvoke()
        [void]$tasks.Add([pscustomobject]@{ Kind='Download'; Relative=$relative; Path=$destination; PowerShell=$ps; Async=$async; StartedUtc=[DateTime]::UtcNow })
    }
    $startExtraction = {
        $archive = Join-Path $StageRoot 'Icons.zip'
        $destination = Join-Path $StageRoot 'Icons'
        $ps = [PowerShell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript($extractWorker).AddArgument($archive).AddArgument($destination).AddArgument(100)
        $async = $ps.BeginInvoke()
        [void]$tasks.Add([pscustomobject]@{ Kind='Extract'; Relative='Icons.zip extraction'; Path=$destination; PowerShell=$ps; Async=$async; StartedUtc=[DateTime]::UtcNow })
        Write-AMRLauncherLog 'Started icon extraction on a worker runspace while component downloads continue.'
    }

    try {
        foreach ($relative in $RelativePaths) { & $startDownload $relative }
        $extractionStarted = $false
        if ($ExtractIcons -and ($RelativePaths -notcontains 'Icons.zip')) { & $startExtraction; $extractionStarted = $true }
        $completed = 0
        $targetCompleted = $RelativePaths.Count + [int]$ExtractIcons
        while ($completed -lt $targetCompleted) {
            Pump-AMRLauncherUI
            $fractionSum = 0.0
            foreach ($relative in $RelativePaths) {
                $item = $progressMap[$relative]
                if ($null -eq $item) { continue }
                if ($item.Done) { $fractionSum += 1.0 }
                elseif ($item.Total -gt 0) { $fractionSum += [Math]::Min(0.99,$item.Received / [double]$item.Total) }
                else { $fractionSum += [Math]::Min(0.90,$item.Received / [double](4MB)) }
            }
            $downloadPercent = if ($RelativePaths.Count -gt 0) { [int][Math]::Floor(($fractionSum / $RelativePaths.Count) * 72.0) } else { 72 }
            $active = @($RelativePaths | Where-Object { -not $progressMap.ContainsKey($_) -or -not $progressMap[$_].Done })
            $detail = if ($active.Count -gt 0) { 'Parallel: ' + ($active -join '  +  ') } else { 'Downloads complete; verifying files and extracting icons...' }
            Set-AMRLauncherProgress -Percent ([Math]::Min(80,8 + $downloadPercent)) -Status 'Downloading AMR components in parallel...' -Detail $detail

            foreach ($task in @($tasks.ToArray())) {
                if (-not $task.Async.IsCompleted) { continue }
                $output = $null
                try { $output = $task.PowerShell.EndInvoke($task.Async) }
                catch {
                    $streamErrors = @($task.PowerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
                    throw ("$($task.Relative) failed: " + $_.Exception.Message + $(if ($streamErrors) { ' | ' + $streamErrors } else { '' }))
                }
                if ($task.PowerShell.HadErrors) {
                    $streamErrors = @($task.PowerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
                    throw ("$($task.Relative) failed: " + $streamErrors)
                }
                $task.PowerShell.Dispose()
                [void]$tasks.Remove($task)
                $completed++
                if ($task.Kind -eq 'Download') {
                    $relative = [string]$task.Relative
                    $normalized = $relative.Replace('\','/')
                    if (-not $ExpectedBlobs.Contains($normalized)) { throw "No GitHub source identity exists for '$relative'." }
                    $expectedBlob = [string]$ExpectedBlobs[$normalized]
                    $actualBlob = Get-AMRGitBlobSha1 -Path $task.Path
                    if ($actualBlob -ne $expectedBlob.ToLowerInvariant()) { throw "GitHub source verification failed for $relative. Expected $expectedBlob but received $actualBlob" }
                    $actualSha256 = (Get-FileHash -LiteralPath $task.Path -Algorithm SHA256).Hash
                    $item = Get-Item -LiteralPath $task.Path
                    Write-AMRLauncherLog ("Verified {0} | {1} bytes | GitBlob={2} | SHA256={3} | elapsed={4:N1}s" -f $relative,$item.Length,$actualBlob,$actualSha256,([DateTime]::UtcNow - $task.StartedUtc).TotalSeconds)
                    if ($relative -eq 'Icons.zip' -and $ExtractIcons -and -not $extractionStarted) { & $startExtraction; $extractionStarted = $true }
                } else {
                    $iconCount = [int](@($output | Select-Object -Last 1)[0])
                    $sourceBlob = [string]$ExpectedBlobs['Icons.zip']
                    if ($sourceBlob -notmatch '^[a-fA-F0-9]{40}$') { throw 'Cannot save icon cache state without a valid GitHub Icons.zip fingerprint.' }
                    $iconMarker = [ordered]@{
                        schemaVersion = 1
                        sourceGitBlobSha1 = $sourceBlob.ToLowerInvariant()
                        extractedAtUtc = [DateTime]::UtcNow.ToString('o')
                        imageCount = $iconCount
                    }
                    $markerPath = Join-Path $task.Path '.amr-icons-source.json'
                    [System.IO.File]::WriteAllText($markerPath,($iconMarker | ConvertTo-Json -Depth 3),(New-Object System.Text.UTF8Encoding($false)))
                    Write-AMRLauncherLog ("Parallel extraction completed: $iconCount verified icon image(s); elapsed={0:N1}s; cache fingerprint saved: {1}" -f ([DateTime]::UtcNow - $task.StartedUtc).TotalSeconds,$sourceBlob)
                }
            }
            Start-Sleep -Milliseconds 25
        }
    } finally {
        foreach ($task in @($tasks.ToArray())) {
            try { if (-not $task.Async.IsCompleted) { $task.PowerShell.Stop() } } catch {}
            try { $task.PowerShell.Dispose() } catch {}
        }
        try { $pool.Close() } catch {}
        try { $pool.Dispose() } catch {}
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { throw 'LOCALAPPDATA is not available.' }
    New-Item -ItemType Directory -Path $versionsRoot,$sharedRoot,$iconVersionsRoot,$localInstalledIconsRoot -Force | Out-Null
    if (Test-Path -LiteralPath $currentStatePath -PathType Leaf) {
        try {
            $currentState = Get-Content -LiteralPath $currentStatePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $candidateVersionId = [string]$currentState.versionId
            if ($candidateVersionId -match '^[a-fA-F0-9]{40}(-[a-fA-F0-9]{8})?$') {
                $candidateRoot = Join-Path $versionsRoot $candidateVersionId
                if (Test-Path -LiteralPath (Join-Path $candidateRoot 'AMR_Windows_Utility_V1.ps1') -PathType Leaf) {
                    $installRoot = $candidateRoot
                    Write-AMRLauncherLog ('Selected previously committed immutable runtime version: ' + $candidateVersionId)
                }
            }
        } catch {
            $currentState = $null
            Write-AMRLauncherLog ('Current-version pointer is invalid; retaining legacy runtime fallback. ' + $_.Exception.Message)
        }
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    if (-not ('AMR.ToolProLauncherNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace AMR {
    [StructLayout(LayoutKind.Sequential)] public struct AccentPolicy { public int AccentState; public int AccentFlags; public int GradientColor; public int AnimationId; }
    [StructLayout(LayoutKind.Sequential)] public struct WindowCompositionAttributeData { public int Attribute; public IntPtr Data; public int SizeOfData; }
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)] public struct MARGINS { public int Left; public int Right; public int Top; public int Bottom; }
    public static class ToolProLauncherNative {
        [DllImport("user32.dll", SetLastError=true)] public static extern bool SetWindowCompositionAttribute(IntPtr hwnd, ref WindowCompositionAttributeData data);
        [DllImport("user32.dll")] public static extern bool ReleaseCapture();
        [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, int msg, int wParam, int lParam);
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int command);
        [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
        [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int processId);
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr extraData);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int processId);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
        private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr extraData);
        [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
        [DllImport("dwmapi.dll")] public static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref MARGINS margins);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT point);
        [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
        [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT point);
        [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
        [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
        public static IntPtr FindVisibleWindow(int targetPid) {
            IntPtr found = IntPtr.Zero;
            EnumWindows(delegate(IntPtr hwnd, IntPtr extra) {
                int pid; GetWindowThreadProcessId(hwnd, out pid);
                if (pid == targetPid && IsWindowVisible(hwnd) && !IsIconic(hwnd)) { found = hwnd; return false; }
                return true;
            }, IntPtr.Zero);
            return found;
        }
    }
}
'@
    }

    # Premium glass launcher design (acrylic backdrop, rounded corners, utility palette).
    # Visual tuning constants. Glass tint alpha is the share of tint over the blurred backdrop (0-255).
    $script:AMRGlassTintAlpha = 0x78
    $script:AMRUseSystemBackdrop = $false
    $script:AMRHandoffFlavor = 1
    $script:AMRSurfaceColor = [System.Drawing.Color]::FromArgb(20, 27, 39)
    # Resting translucency of the whole window. A layered window still honours the rounded Region, so the
    # see-through comes from the window's own alpha instead of an accent blur that painted square corners.
    $script:AMRLayerOpacity = 0.94
    $script:AMRBoundsReady = $false
    $form = New-Object System.Windows.Forms.Form
    $script:LauncherForm = $form
    # This form paints its own glass surface, a 1px border and a progress bar, and the entrance
    # animation resizes it on every tick. Without double buffering WinForms paints the background and
    # the foreground in separate passes, and a resize repaints only the newly exposed strip, which is
    # exactly what leaves stray 1px edges behind. SetStyle is protected, so it is invoked directly.
    try {
        $styleFlags = [System.Windows.Forms.ControlStyles]::OptimizedDoubleBuffer -bor `
                      [System.Windows.Forms.ControlStyles]::AllPaintingInWmPaint -bor `
                      [System.Windows.Forms.ControlStyles]::UserPaint -bor `
                      [System.Windows.Forms.ControlStyles]::ResizeRedraw
        $setStyleMethod = [System.Windows.Forms.Control].GetMethod('SetStyle', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($setStyleMethod) { [void]$setStyleMethod.Invoke($form, @($styleFlags, $true)) }
        $doubleBufferedProperty = [System.Windows.Forms.Form].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($doubleBufferedProperty) { $doubleBufferedProperty.SetValue($form, $true, $null) }
        $form.UpdateStyles()
    } catch { }
    $form.Text = 'AMR | WINDOWS UTILITY'
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.ClientSize = New-Object System.Drawing.Size(590, 310)
    $form.BackColor = $script:AMRSurfaceColor
    $form.ForeColor = [System.Drawing.Color]::FromArgb(229, 239, 251)
    $form.ShowInTaskbar = $true
    $form.TopMost = $true
    $form.Opacity = 0
    $script:AMRRegionClientSize = [System.Drawing.Size]::Empty
    $form.Add_SizeChanged({
        try {
            if (-not $script:LauncherForm -or $script:LauncherForm.IsDisposed) { return }
            $nowSize = $script:LauncherForm.ClientSize
            if ($nowSize -eq $script:AMRRegionClientSize) { return }
            $script:AMRRegionClientSize = $nowSize
            Set-AMRLauncherRoundedRegion -Control $script:LauncherForm -Radius 12
        } catch {}
    }.GetNewClosure())
    $form.Add_Paint({
        param($paintSender, $paintArgs)
        try {
            $g = $paintArgs.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            # The edge is one closed painted ring, not a stroked path. The whole client rect is filled with
            # the border colour, then the inner rounded rect (inset by the border width, radius reduced by
            # the same amount) is filled with the surface colour. The 1px ring is then exactly the band
            # between the two fills, so no sliver, gap or wedge can open between the paint and the window
            # region, whatever the region does at the corners.
            $cw = $paintSender.ClientSize.Width; $ch = $paintSender.ClientSize.Height
            $ringBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 44, 56, 74))
            try { $g.FillRectangle($ringBrush, 0, 0, $cw, $ch) } finally { $ringBrush.Dispose() }
            $innerPath = Get-AMRRoundedPath -X 1 -Y 1 -W ($cw - 2) -H ($ch - 2) -R 11
            try {
                $surfaceBrush = New-Object System.Drawing.SolidBrush($script:AMRSurfaceColor)
                try { $g.FillPath($surfaceBrush, $innerPath) } finally { $surfaceBrush.Dispose() }
            } finally { $innerPath.Dispose() }
            # The progress track and fill are real panels that paint themselves inside their own rounded
            # regions. They used to be transparent panels drawn from this handler, so a width change
            # repainted only the panel and left the previous segment behind as a bright line.
            if ($script:AMRCaptionPanel -and $script:AMRCaptionPanel.Visible) {
                # The caption rule is its own solid 1px panel. It used to be painted here as well, so two
                # renderers drew the same line and each erased the other in places.
                # The button's Left and Top are caption-panel coordinates and this paints into the form's
                # surface, so the panel's 1px inset has to be added or the plate sits 1px off the button.
                $closePath = Get-AMRRoundedPath -X ($script:AMRCloseButton.Left + $script:AMRCaptionPanel.Left) -Y ($script:AMRCloseButton.Top + $script:AMRCaptionPanel.Top) -W $script:AMRCloseButton.Width -H $script:AMRCloseButton.Height -R 6
                try {
                    $closeBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 34, 45, 60))
                    try { $g.FillPath($closeBrush, $closePath) } finally { $closeBrush.Dispose() }
                } finally { $closePath.Dispose() }
            }
        } catch {}
    })

    $caption = New-Object System.Windows.Forms.Panel
    # Inset by 1px on every edge it touches: a transparent child repaints the parent's background over its
    # own rectangle, which used to wipe the 1px border stroke along the top and both top corners.
    $caption.Location = New-Object System.Drawing.Point(1, 1)
    $caption.Size = New-Object System.Drawing.Size(588, 35)
    $caption.BackColor = [System.Drawing.Color]::Transparent
    $form.Controls.Add($caption)

    $captionIcon = New-Object System.Windows.Forms.PictureBox
    $captionIcon.Location = New-Object System.Drawing.Point(14, 7)
    $captionIcon.Size = New-Object System.Drawing.Size(22, 22)
    $captionIcon.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Normal
    $captionIcon.BackColor = [System.Drawing.Color]::Transparent
    $caption.Controls.Add($captionIcon)
    # The icon is drawn here, not scaled by the PictureBox: the default stretch is what made a 64px bitmap
    # look pixelated at 22px. High-quality bicubic with a high-quality pixel offset is what keeps it crisp.
    $script:AMRIconBitmap = $null
    $captionIcon.Add_Paint({
        param($iconSender, $iconArgs)
        try {
            if (-not $script:AMRIconBitmap) { return }
            $iconGraphics = $iconArgs.Graphics
            $iconGraphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $iconGraphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $iconGraphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $iconGraphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
            $iconGraphics.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceOver
            $destination = New-Object System.Drawing.Rectangle 0, 0, $iconSender.Width, $iconSender.Height
            $iconGraphics.DrawImage($script:AMRIconBitmap, $destination, 0, 0, $script:AMRIconBitmap.Width, $script:AMRIconBitmap.Height, [System.Drawing.GraphicsUnit]::Pixel)
        } catch {}
    })

    # Real AMR program icon embedded as a multi-size ICO: 24, 32, 48 and 64 px frames, each resampled from
    # the 1254 px source with a Lanczos filter and a rounded alpha mask taken from the badge's own rim. One
    # blob feeds the taskbar icon and the caption; the caption picks the frame that matches its drawn size
    # at the current DPI instead of shrinking one large bitmap. The verified app-source icon replaces it later.
    try {
        $embeddedIconIcoBase64 = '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'
        $embeddedIcoBytes = [Convert]::FromBase64String($embeddedIconIcoBase64)
        $script:AMRIconFrames = @{}
        try {
            $frameCount = [int][BitConverter]::ToUInt16($embeddedIcoBytes, 4)
            for ($frameIndex = 0; $frameIndex -lt $frameCount; $frameIndex++) {
                $frameEntry = 6 + (16 * $frameIndex)
                $frameWidth = [int]$embeddedIcoBytes[$frameEntry]; if ($frameWidth -eq 0) { $frameWidth = 256 }
                $frameLength = [BitConverter]::ToUInt32($embeddedIcoBytes, $frameEntry + 8)
                $frameOffset = [BitConverter]::ToUInt32($embeddedIcoBytes, $frameEntry + 12)
                if ($frameLength -gt 0 -and ($frameOffset + $frameLength) -le $embeddedIcoBytes.Length) {
                    $frameBytes = New-Object byte[] $frameLength
                    [Buffer]::BlockCopy($embeddedIcoBytes, $frameOffset, $frameBytes, 0, $frameLength)
                    $frameStream = New-Object System.IO.MemoryStream(,$frameBytes)
                    try {
                        $frameImage = [System.Drawing.Image]::FromStream($frameStream)
                        try { $script:AMRIconFrames[$frameWidth] = New-Object System.Drawing.Bitmap($frameImage) } finally { $frameImage.Dispose() }
                    } finally { $frameStream.Dispose() }
                }
            }
        } catch { Write-AMRLauncherLog ('Embedded icon frames unavailable: ' + $_.Exception.Message) }
        $iconDpiScale = 1.0
        try { $iconDpiScale = [double]$form.DeviceDpi / 96.0 } catch {}
        $script:AMRIconBitmap = Get-AMRIconFrame -Target ([int][Math]::Ceiling($captionIcon.Width * $iconDpiScale))
        try { $captionIcon.Invalidate() } catch {}
        $embeddedIcoStream = New-Object System.IO.MemoryStream(,$embeddedIcoBytes)
        try { $form.Icon = New-Object System.Drawing.Icon($embeddedIcoStream) } finally { $embeddedIcoStream.Dispose() }
    } catch { Write-AMRLauncherLog ('Embedded launcher icon unavailable: ' + $_.Exception.Message) }

    $captionTitle = New-Object System.Windows.Forms.Label
    $captionTitle.Location = New-Object System.Drawing.Point(44, 4)
    $captionTitle.Size = New-Object System.Drawing.Size(430, 28)
    $captionTitle.Text = 'AMR  |  WINDOWS UTILITY'
    $captionTitle.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $captionTitle.BackColor = [System.Drawing.Color]::Transparent
    $captionTitle.ForeColor = [System.Drawing.Color]::FromArgb(229, 239, 251)
    $captionTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $caption.Controls.Add($captionTitle)

    $captionRule = New-Object System.Windows.Forms.Panel
    $captionRule.Location = New-Object System.Drawing.Point(1, 36)
    $captionRule.Size = New-Object System.Drawing.Size(588, 1)
    $captionRule.BackColor = [System.Drawing.Color]::FromArgb(255, 40, 52, 68)
    $form.Controls.Add($captionRule)
    $script:AMRCaptionPanel = $caption
    $script:AMRCaptionRule = $captionRule

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Location = New-Object System.Drawing.Point(552, 4)
    $closeButton.Size = New-Object System.Drawing.Size(32, 28)
    $closeButton.Text = [char]0x00D7
    $closeButton.Font = New-Object System.Drawing.Font('Segoe UI', 15)
    $closeButton.ForeColor = [System.Drawing.Color]::FromArgb(213, 224, 236)
    $closeButton.BackColor = [System.Drawing.Color]::Transparent
    $closeButton.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $closeButton.FlatAppearance.BorderSize = 0
    $closeButton.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::Transparent
    $closeButton.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::Transparent
    $closeButton.Add_Click({ $script:LauncherForm.Close() })
    $caption.Controls.Add($closeButton)
    $script:AMRCloseButton = $closeButton

    $dragCaption = {
        if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            [void][AMR.ToolProLauncherNative]::ReleaseCapture()
            [void][AMR.ToolProLauncherNative]::SendMessage($script:LauncherForm.Handle, 0xA1, 0x2, 0)
        }
    }.GetNewClosure()
    $caption.Add_MouseDown($dragCaption)
    $captionTitle.Add_MouseDown($dragCaption)

    # Backdrop: Windows 11 system acrylic first, Windows 10 acrylic accent as fallback.
    # Windows must have transparency effects on; set that automatically (silent on any failure).
    $script:AMRBackdropApplied = $false
    $ensureTransparency = {
        try {
            $personalizeKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
            $current = $null
            try { $current = (Get-ItemProperty -LiteralPath $personalizeKey -Name 'EnableTransparency' -ErrorAction Stop).EnableTransparency } catch { $current = $null }
            if ($null -eq $current -or [int]$current -eq 0) {
                if (-not (Test-Path -LiteralPath $personalizeKey)) { [void](New-Item -Path $personalizeKey -Force) }
                [void](New-ItemProperty -LiteralPath $personalizeKey -Name 'EnableTransparency' -Value 1 -PropertyType DWord -Force)
                $broadcastResult = [UIntPtr]::Zero
                [void][AMR.ToolProLauncherNative]::SendMessageTimeout([IntPtr]0xFFFF, 0x1A, [UIntPtr]::Zero, 'ImmersiveColorSet', 2, 200, [ref]$broadcastResult)
            }
        } catch {}
    }
    & $ensureTransparency
    $applyBackdrop = {
        if ($script:AMRBackdropApplied) { return }
        try {
            if (-not $script:LauncherForm -or $script:LauncherForm.IsDisposed -or -not $script:LauncherForm.IsHandleCreated) { return }
            # No accent blur and no DWM frame: both paint the full window rectangle and ignore the rounded
            # Region, which is what left a square corner and a bright seam along the edge. The surface colour
            # plus Form.Opacity gives the translucency, and the Region stays the only clip, so the visible
            # outline is one clean rounded edge.
            $script:LauncherForm.BackColor = $script:AMRSurfaceColor
            $script:AMRBackdropApplied = $true
        } catch {}
    }
    $form.Add_Shown($applyBackdrop)
    $script:AMRBackdropAttempts = 0
    $backdropRetryTimer = New-Object System.Windows.Forms.Timer
    $backdropRetryTimer.Interval = 600
    $backdropRetryTimer.Add_Tick({
        try {
            $script:AMRBackdropAttempts++
            if (-not $script:AMRBackdropApplied) { & $applyBackdrop }
            if ($script:AMRBackdropApplied -or $script:AMRBackdropAttempts -ge 3) { $backdropRetryTimer.Stop(); $backdropRetryTimer.Dispose() }
        } catch { try { $backdropRetryTimer.Stop() } catch {} }
    }.GetNewClosure())
    $backdropRetryTimer.Start()

    $thanks = New-Object System.Windows.Forms.Label
    $thanks.Location = New-Object System.Drawing.Point(30, 49)
    $thanks.Size = New-Object System.Drawing.Size(530, 25)
    $thanks.Text = 'Thank you for your trust and support. We truly appreciate you.'
    $thanks.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
    $thanks.BackColor = [System.Drawing.Color]::Transparent
    $thanks.ForeColor = [System.Drawing.Color]::FromArgb(229, 239, 251)
    $thanks.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $form.Controls.Add($thanks)

    $edition = New-Object System.Windows.Forms.Label
    $edition.Location = New-Object System.Drawing.Point(30, 81)
    $edition.Size = New-Object System.Drawing.Size(530, 27)
    $edition.Text = 'PREMIUM EDITION'
    $edition.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $edition.BackColor = [System.Drawing.Color]::Transparent
    $edition.ForeColor = [System.Drawing.Color]::FromArgb(197, 175, 133)
    $edition.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $form.Controls.Add($edition)

    $tagline = New-Object System.Windows.Forms.Label
    $tagline.Location = New-Object System.Drawing.Point(30, 112)
    $tagline.Size = New-Object System.Drawing.Size(530, 22)
    $tagline.Text = 'We work hard every day for your happiness.'
    $tagline.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $tagline.BackColor = [System.Drawing.Color]::Transparent
    $tagline.ForeColor = [System.Drawing.Color]::FromArgb(137, 184, 211)
    $tagline.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $form.Controls.Add($tagline)

    $script:StatusLabel = New-Object System.Windows.Forms.Label
    $script:StatusLabel.Location = New-Object System.Drawing.Point(42, 151)
    $script:StatusLabel.Size = New-Object System.Drawing.Size(506, 24)
    $script:StatusLabel.Text = 'Getting everything ready for you...'
    $script:StatusLabel.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $script:StatusLabel.BackColor = [System.Drawing.Color]::Transparent
    $script:StatusLabel.ForeColor = [System.Drawing.Color]::FromArgb(229, 239, 251)
    $form.Controls.Add($script:StatusLabel)

    $script:ProgressTrack = New-Object System.Windows.Forms.Panel
    $script:ProgressTrack.Location = New-Object System.Drawing.Point(42, 187)
    $script:ProgressTrack.Size = New-Object System.Drawing.Size(440, 12)
    $script:ProgressTrack.BackColor = [System.Drawing.Color]::FromArgb(255, 32, 43, 58)
    $form.Controls.Add($script:ProgressTrack)
    Set-AMRLauncherRoundedRegion -Control $script:ProgressTrack -Radius 6

    $script:ProgressFill = New-Object System.Windows.Forms.Panel
    $script:ProgressFill.Location = New-Object System.Drawing.Point(0, 0)
    $script:ProgressFill.Size = New-Object System.Drawing.Size(0, 12)
    $script:ProgressFill.BackColor = [System.Drawing.Color]::FromArgb(255, 94, 231, 255)
    $script:ProgressTrack.Controls.Add($script:ProgressFill)
    Set-AMRLauncherRoundedRegion -Control $script:ProgressFill -Radius 6

    $script:PercentLabel = New-Object System.Windows.Forms.Label
    $script:PercentLabel.Location = New-Object System.Drawing.Point(490, 180)
    $script:PercentLabel.Size = New-Object System.Drawing.Size(58, 25)
    $script:PercentLabel.Text = '0%'
    $script:PercentLabel.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $script:PercentLabel.BackColor = [System.Drawing.Color]::Transparent
    $script:PercentLabel.ForeColor = [System.Drawing.Color]::FromArgb(94, 231, 255)
    $script:PercentLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $form.Controls.Add($script:PercentLabel)

    $script:DetailLabel = New-Object System.Windows.Forms.Label
    $script:DetailLabel.Location = New-Object System.Drawing.Point(42, 214)
    $script:DetailLabel.Size = New-Object System.Drawing.Size(506, 22)
    $script:DetailLabel.Text = 'Preparing secure connection to GitHub...'
    $script:DetailLabel.Font = New-Object System.Drawing.Font('Segoe UI', 8)
    $script:DetailLabel.BackColor = [System.Drawing.Color]::Transparent
    $script:DetailLabel.ForeColor = [System.Drawing.Color]::FromArgb(163, 179, 200)
    $form.Controls.Add($script:DetailLabel)

    $footer = New-Object System.Windows.Forms.Label
    $footer.Location = New-Object System.Drawing.Point(30, 258)
    $footer.Size = New-Object System.Drawing.Size(530, 20)
    $footer.Text = 'SECURE DOWNLOAD  •  SHA-256 VERIFIED  •  AMR TOOL-PRO'
    $footer.Font = New-Object System.Drawing.Font('Segoe UI', 7, [System.Drawing.FontStyle]::Bold)
    $footer.BackColor = [System.Drawing.Color]::Transparent
    $footer.ForeColor = [System.Drawing.Color]::FromArgb(160, 180, 202)
    $footer.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $form.Controls.Add($footer)
    Set-AMRLauncherRoundedRegion -Control $form -Radius 12

    $form.Show()
    $form.Invalidate($true)
    $form.Update()
    # Hide the invoking console only under the real Windows ConsoleHost.
    try {
        if ($Host.Name -eq 'ConsoleHost') {
            $consoleHandle = [AMR.ToolProLauncherNative]::GetConsoleWindow()
            if ($consoleHandle -ne [IntPtr]::Zero) {
                [void][AMR.ToolProLauncherNative]::ShowWindow($consoleHandle, 0)
                Write-AMRLauncherLog 'Hidden the invoking PowerShell console behind the launcher.'
            }
        }
    } catch { Write-AMRLauncherLog ('Could not hide the invoking console window: ' + $_.Exception.Message) }
    # Settle entrance: the glass rises from 92% to full size with a soft overshoot while it fades in,
    # then the content reveals in a short stagger. Bounds, opacity and visibility only.
    $script:AMRBaseBounds = $form.Bounds
    $script:AMREntranceControls = @($caption, $captionRule, $thanks, $edition, $tagline, $script:StatusLabel, $script:ProgressTrack, $script:PercentLabel, $script:DetailLabel, $footer)
    foreach ($entranceControl in $script:AMREntranceControls) { $entranceControl.Visible = $false }
    $script:AMREntranceDone = $false
    $script:AMRCompleteEntrance = {
        if ($script:AMREntranceDone) { return }
        $script:AMREntranceDone = $true
        try { if ($script:AMREntranceTimer) { $script:AMREntranceTimer.Stop(); $script:AMREntranceTimer.Dispose() } } catch {}
        if ($script:LauncherForm -and -not $script:LauncherForm.IsDisposed) {
            $script:LauncherForm.Bounds = $script:AMRBaseBounds
            $script:LauncherForm.MinimumSize = New-Object System.Drawing.Size(590, 310)
            $script:LauncherForm.Opacity = $script:AMRLayerOpacity
            foreach ($entranceControl in $script:AMREntranceControls) { $entranceControl.Visible = $true }
        }
    }
    $fadeInStarted = [DateTime]::UtcNow
    $fadeInTimer = New-Object System.Windows.Forms.Timer
    $script:AMREntranceTimer = $fadeInTimer
    $fadeInTimer.Interval = 15
    $fadeInTimer.Add_Tick({
        if (-not $script:LauncherForm -or $script:LauncherForm.IsDisposed) { $fadeInTimer.Stop(); return }
        $elapsedMs = ([DateTime]::UtcNow - $fadeInStarted).TotalMilliseconds
        $fadeT = [Math]::Min(1.0, $elapsedMs / 520.0)
        $script:LauncherForm.Opacity = [Math]::Max(0.0, [Math]::Min($script:AMRLayerOpacity, $script:AMRLayerOpacity * (1.0 - [Math]::Pow(1.0 - $fadeT, 3.0))))
        $scaleT = [Math]::Min(1.0, $elapsedMs / 667.0)
        $backC1 = 1.70158; $backC3 = $backC1 + 1.0
        $backEase = 1.0 + $backC3 * [Math]::Pow($scaleT - 1.0, 3.0) + $backC1 * [Math]::Pow($scaleT - 1.0, 2.0)
        $scale = 0.92 + 0.08 * $backEase
        $baseB = $script:AMRBaseBounds
        $sw = [int][Math]::Round($baseB.Width * $scale); $sh = [int][Math]::Round($baseB.Height * $scale)
        $script:LauncherForm.SetBounds([int]($baseB.X + ($baseB.Width - $sw) / 2), [int]($baseB.Y + ($baseB.Height - $sh) / 2), $sw, $sh)
        for ($ci = 0; $ci -lt $script:AMREntranceControls.Count; $ci++) {
            if ($elapsedMs -ge (330 + 60 * $ci)) { $script:AMREntranceControls[$ci].Visible = $true }
        }
        if ($elapsedMs -ge 1000) { & $script:AMRCompleteEntrance }
    }.GetNewClosure())
    $fadeInTimer.Start()
    Pump-AMRLauncherUI

    Write-AMRLauncherLog 'Starting AMR Tool-Pro premium bootstrap.'
    Write-AMRLauncherTiming 'launcher-start'
    Set-AMRLauncherProgress -Percent 0 -Status 'Getting everything ready for you...' -Detail 'Connecting securely to GitHub...'
    # Telemetry consent is intentionally deferred until after the main app is visible.
    # Nothing related to consent, collection, or networking can delay the app launch.
    # Local-first startup with a lightweight freshness check: compare the saved
    # commit with the latest main commit, and fetch the full tree only when it changes.
    $remoteTree = $null
    $remoteCommitInfo = $null
    $remoteCommitAvailable = $false
    $sourceComparisonAvailable = $false
    $sourceComparisonError = $null
    $localMatchesSource = $false
    $script:AMRLocalFastPath = $false
    $savedManifestPath = Join-Path $installRoot '.amr-runtime-state.json'

    # Always perform one lightweight commit check. If the installed commit is
    # still current, open the verified local runtime without downloading files,
    # fetching the full repository tree, hashing the app payload, or extracting icons.
    try {
        Set-AMRLauncherProgress -Percent 3 -Status 'Checking for a newer AMR version...' -Detail 'Verifying the latest main-branch commit...'
        $remoteCommitInfo = Get-AMRRemoteCommit
        $remoteCommitAvailable = $true
        Write-AMRLauncherLog ('GitHub main commit check completed. Commit=' + $remoteCommitInfo.Commit)
    } catch {
        $sourceComparisonError = $_.Exception.Message
        Write-AMRLauncherLog ('GitHub commit check unavailable; offline verification will be attempted. ' + $sourceComparisonError)
    }

    if ($currentState -and $remoteCommitAvailable -and (Test-Path -LiteralPath $savedManifestPath -PathType Leaf)) {
        try {
            $savedState = Get-Content -LiteralPath $savedManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $savedMap = @{}
            foreach ($property in $savedState.files.PSObject.Properties) { $savedMap[$property.Name] = ([string]$property.Value).ToLowerInvariant() }
            $validLocalState = ([string]$savedState.repository -eq '3mr10aa/Tool-Pro' -and [string]$savedState.branch -eq 'main' -and
                [string]$currentState.repository -eq '3mr10aa/Tool-Pro' -and [string]$currentState.branch -eq 'main' -and
                [string]$savedState.commit -eq [string]$currentState.commit -and
                [string]$currentState.commit -eq [string]$remoteCommitInfo.Commit -and
                [string]$currentState.versionId -match '^[a-fA-F0-9]{40}(-[a-fA-F0-9]{8})?$')
            foreach ($relative in $expected.Keys) {
                $candidate = Join-Path $installRoot ($relative -replace '/', '\')
                if (-not (Test-Path -LiteralPath $candidate -PathType Leaf) -or $savedMap[$relative] -notmatch '^[a-f0-9]{40}$') { $validLocalState = $false; break }
            }
            $savedIconBlob = ([string]$savedState.iconGitBlobSha1).ToLowerInvariant()
            if ($savedIconBlob -notmatch '^[a-f0-9]{40}$') { $validLocalState = $false }
            if ($validLocalState) {
                $savedMap['Icons.zip'] = $savedIconBlob
                $remoteTree = [pscustomobject]@{ Commit=[string]$savedState.commit; Files=$savedMap }
                $localMatchesSource = $true
                $script:AMRLocalFastPath = $true
                Write-AMRLauncherLog ('Local-first mode: selected committed runtime ' + [string]$currentState.versionId + '; latest GitHub commit matches, so full tree fetch, payload hashing, downloads, and extraction were skipped.')
                Set-AMRLauncherProgress -Percent 78 -Status 'Opening your installed AMR runtime...' -Detail 'Using your previously verified local version.'
            }
        } catch {
            $localMatchesSource = $false
            $script:AMRLocalFastPath = $false
            Write-AMRLauncherLog ('Local runtime state could not be trusted; falling back to full source verification. ' + $_.Exception.Message)
        }
    }

    if (-not $localMatchesSource -and $remoteCommitAvailable) {
        try {
            Set-AMRLauncherProgress -Percent 5 -Status 'A newer AMR version was detected...' -Detail 'Checking the exact files that need updating...'
            $remoteTree = Get-AMRRemoteTree -CommitInfo $remoteCommitInfo
            $sourceComparisonAvailable = $true
            Write-AMRLauncherLog ('GitHub source tree fetched. Commit=' + $remoteTree.Commit)
        } catch {
            $sourceComparisonError = $_.Exception.Message
            $sourceComparisonAvailable = $false
            Write-AMRLauncherLog ('GitHub source tree comparison unavailable: ' + $sourceComparisonError)
        }
    }

    if (-not $localMatchesSource -and $sourceComparisonAvailable) {
        $localMatchesSource = Test-AMRRuntimeAgainstManifest -Root $installRoot -Manifest $remoteTree.Files
    } elseif (-not $localMatchesSource) {
        # Offline fallback: only run a runtime that was previously verified against
        # GitHub and whose current bytes still match that saved source manifest.
        $savedManifestPath = Join-Path $installRoot '.amr-runtime-state.json'
        if (Test-Path -LiteralPath $savedManifestPath -PathType Leaf) {
            try {
                $savedState = Get-Content -LiteralPath $savedManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $savedMap = @{}
                foreach ($property in $savedState.files.PSObject.Properties) { $savedMap[$property.Name] = [string]$property.Value }
                if ($savedState.iconGitBlobSha1 -match '^[a-fA-F0-9]{40}$') {
                    $savedMap['Icons.zip'] = ([string]$savedState.iconGitBlobSha1).ToLowerInvariant()
                }
                $localMatchesSource = Test-AMRRuntimeAgainstManifest -Root $installRoot -Manifest $savedMap
                if ($localMatchesSource) {
                    $remoteTree = [pscustomobject]@{ Commit=[string]$savedState.commit; Files=$savedMap }
                    Write-AMRLauncherLog 'Offline mode: local runtime matches the last GitHub-verified manifest.'
                }
            } catch { $localMatchesSource = $false }
        }
        if (-not $localMatchesSource) {
            throw ('Cannot verify the installed runtime against GitHub, and no intact previously verified offline runtime is available. ' + $sourceComparisonError)
        }
    }

    $remoteIconBlob = [string]$remoteTree.Files['Icons.zip']
    if ($remoteIconBlob -notmatch '^[a-f0-9]{40}$') { throw 'GitHub did not provide a valid Icons.zip Git blob fingerprint.' }

    # Resolve the icon directory by its content fingerprint. Existing icon generations
    # remain untouched; app versions point to the matching generation through a junction.
    $iconsPath = $null
    $priorIconsPath = $null
    $iconCacheMatchesSource = $false
    $iconCacheChecked = $false
    # On an already committed local runtime, its icon generation is part of the
    # previously verified installation. Reuse that exact generation immediately;
    # do not compare it with a potentially newer/stale ZIP fingerprint or trigger
    # a 1,000-file extraction during an ordinary application launch.
    if ($script:AMRLocalFastPath -and $currentState -and $currentState.iconPath) {
        $savedIconPath = [string]$currentState.iconPath
        if ($savedIconPath -eq 'Icons' -or $savedIconPath -match '^Shared\\IconVersions\\[a-fA-F0-9]{40}(-[a-fA-F0-9]{8})?$') {
            $savedCandidate = Join-Path $runtimeRoot ($savedIconPath -replace '/', '\')
            $savedMarker = Join-Path $savedCandidate '.amr-icons-source.json'
            $savedManifest = Join-Path $savedCandidate 'manifest.json'
            if ((Test-Path -LiteralPath $savedCandidate -PathType Container) -and
                (Test-Path -LiteralPath $savedMarker -PathType Leaf) -and
                (Test-Path -LiteralPath $savedManifest -PathType Leaf)) {
                $iconsPath = $savedCandidate
                $priorIconsPath = $savedCandidate
                $iconCacheMatchesSource = $true
                $iconCacheChecked = $true
                Write-AMRLauncherLog ('Local-first icon reuse: using the committed icon generation without ZIP fingerprint comparison, image recount, download, or extraction: ' + $iconsPath)
            }
        }
    }
    if (-not $iconsPath -and $currentState -and $currentState.iconPath) {
        $savedIconPath = [string]$currentState.iconPath
        if ($savedIconPath -eq 'Icons' -or $savedIconPath -match '^Shared\\IconVersions\\[a-fA-F0-9]{40}(-[a-fA-F0-9]{8})?$') {
            $savedCandidate = Join-Path $runtimeRoot ($savedIconPath -replace '/', '\')
            if (Test-Path -LiteralPath $savedCandidate -PathType Container) {
                $iconsPath = $savedCandidate
                $priorIconsPath = $savedCandidate
            }
        }
    }
    if (-not $iconsPath) {
        $legacyIconsCandidate = Join-Path $runtimeRoot 'Icons'
        if (Test-AMRIconCacheMatchesSource -IconDirectory $legacyIconsCandidate -SourceBlob $remoteIconBlob -Minimum 100 -TrustRecordedFingerprint:$script:AMRLocalFastPath) {
            $iconsPath = $legacyIconsCandidate
            $priorIconsPath = $legacyIconsCandidate
            $iconCacheMatchesSource = $true
            $iconCacheChecked = $true
            Write-AMRLauncherLog 'Reusing the existing verified legacy icon cache in place; no migration or extraction is required.'
        } else {
            $iconsPath = Join-Path $iconVersionsRoot $remoteIconBlob
        }
    }
    if (-not $iconCacheChecked) {
        $iconCacheMatchesSource = Test-AMRIconCacheMatchesSource -IconDirectory $iconsPath -SourceBlob $remoteIconBlob -Minimum 100 -TrustRecordedFingerprint:$script:AMRLocalFastPath
    }
    if (-not $iconCacheMatchesSource -and (Test-Path -LiteralPath $iconsPath -PathType Container)) {
        # Preserve a damaged/incomplete generation instead of overwriting or deleting it.
        if (-not $priorIconsPath) { $priorIconsPath = $iconsPath }
        $iconsPath = Join-Path $iconVersionsRoot ($remoteIconBlob + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    }

    # Migrate user-installed icon data only when switching from a legacy icon folder
    # to a shared content-addressed generation, and only once after successful copying.
    $legacyIconRoot = Join-Path $runtimeRoot 'Icons'
    $usesSharedIconGeneration = -not [string]::Equals([IO.Path]::GetFullPath($iconsPath).TrimEnd('\'),[IO.Path]::GetFullPath($legacyIconRoot).TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)
    $legacyProgramDataInstalledIcons = Join-Path $env:ProgramData 'AMR-Utility\Icons\LocalInstalled'
    $legacyRuntimeInstalledIcons = Join-Path $legacyIconRoot 'LocalInstalled'
    $needsProgramDataIconMigration = (-not (Test-Path -LiteralPath $legacyRuntimeInstalledIcons -PathType Container)) -and (Test-Path -LiteralPath $legacyProgramDataInstalledIcons -PathType Container)
    $localInstalledMigrationMarker = Join-Path $sharedRoot '.local-installed-migrated'
    if (($usesSharedIconGeneration -or $needsProgramDataIconMigration) -and -not (Test-Path -LiteralPath $localInstalledMigrationMarker -PathType Leaf)) {
        $legacyInstalledCandidates = @(
            $legacyProgramDataInstalledIcons,
            $legacyRuntimeInstalledIcons
        )
        if ($priorIconsPath) { $legacyInstalledCandidates += (Join-Path $priorIconsPath 'LocalInstalled') }
        $migrationSucceeded = $true
        foreach ($legacyInstalled in $legacyInstalledCandidates) {
            if (-not (Test-Path -LiteralPath $legacyInstalled -PathType Container)) { continue }
            try {
                $legacyAttributes = [System.IO.File]::GetAttributes($legacyInstalled)
                if (($legacyAttributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                foreach ($entry in (Get-ChildItem -LiteralPath $legacyInstalled -Force -ErrorAction Stop)) {
                    $targetEntry = Join-Path $localInstalledIconsRoot $entry.Name
                    if (-not (Test-Path -LiteralPath $targetEntry)) {
                        Copy-Item -LiteralPath $entry.FullName -Destination $localInstalledIconsRoot -Recurse -Force -ErrorAction Stop
                    }
                }
                Write-AMRLauncherLog ('Preserved legacy LocalInstalled icon data from: ' + $legacyInstalled)
            } catch {
                $migrationSucceeded = $false
                Write-AMRLauncherLog ('LocalInstalled icon migration warning: ' + $_.Exception.Message)
            }
        }
        if ($migrationSucceeded) {
            [System.IO.File]::WriteAllText($localInstalledMigrationMarker,[DateTime]::UtcNow.ToString('o'),(New-Object System.Text.UTF8Encoding($false)))
        }
    }

    $needsIconExtraction = -not $iconCacheMatchesSource
    if ($iconCacheMatchesSource) {
        Write-AMRLauncherLog ('Icon cache fingerprint and recorded file count match GitHub Icons.zip (' + $remoteIconBlob + '); skipping download and extraction.')
    } elseif (Test-AMRIconCacheUsable -IconDirectory $iconsPath -Minimum 100) {
        Write-AMRLauncherLog 'An icon folder exists but its source fingerprint or recorded completeness check failed; preserving it and preparing a clean generation.'
    } else {
        Write-AMRLauncherLog 'The verified icon generation is missing or incomplete; extraction is required.'
    }
    if ($localMatchesSource -and $needsIconExtraction) { $localMatchesSource = $false }
    $expectedIconRelativePath = [string]$iconsPath
    if ($expectedIconRelativePath.StartsWith($runtimeRoot,[StringComparison]::OrdinalIgnoreCase)) {
        $expectedIconRelativePath = $expectedIconRelativePath.Substring($runtimeRoot.Length).TrimStart('\')
    }
    $pointerIconMatches = ($currentState -and [string]::Equals([string]$currentState.iconPath,$expectedIconRelativePath,[StringComparison]::OrdinalIgnoreCase))
    $legacyRuntimeActive = [string]::Equals([IO.Path]::GetFullPath($installRoot).TrimEnd('\'),[IO.Path]::GetFullPath($runtimeRoot).TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)
    $legacyIconLinkMatches = [string]::Equals([IO.Path]::GetFullPath((Join-Path $installRoot 'Icons')).TrimEnd('\'),[IO.Path]::GetFullPath($iconsPath).TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)
    $needsIconLinkRepair = $false
    if ($localMatchesSource -and $currentState -and -not $pointerIconMatches) {
        $localMatchesSource = $false
        $needsIconLinkRepair = $true
        Write-AMRLauncherLog 'The active runtime pointer does not reference the selected verified icon generation; preparing a new immutable runtime link.'
    }
    if ($localMatchesSource -and $legacyRuntimeActive -and -not $legacyIconLinkMatches) {
        $localMatchesSource = $false
        $needsIconLinkRepair = $true
        Write-AMRLauncherLog 'The legacy runtime icon directory does not match the verified shared icon generation; preparing a version with the correct junction.'
    }

    if ($localMatchesSource) {
        $appPath = Join-Path $installRoot 'AMR_Windows_Utility_V1.ps1'
        $dllCoreLocal = Join-Path $installRoot 'AMR_WebView2\Microsoft.Web.WebView2.Core.dll'
        $dllWpfLocal = Join-Path $installRoot 'AMR_WebView2\Microsoft.Web.WebView2.Wpf.dll'
        $iconLink = Join-Path $installRoot 'Icons'
        if (-not (Test-Path -LiteralPath $appPath -PathType Leaf) -or -not (Test-Path -LiteralPath $dllCoreLocal -PathType Leaf) -or -not (Test-Path -LiteralPath $dllWpfLocal -PathType Leaf)) {
            throw 'The local runtime passed source comparison but failed the required runtime layout check.'
        }
        if (-not (Test-Path -LiteralPath $iconLink -PathType Container)) {
            throw 'The selected runtime has no local Icons directory/junction.'
        }
        Set-AMRLauncherProgress -Percent 92 -Status 'Your local AMR runtime is ready...' -Detail 'No newer commit was found. Launching the verified local version.'
        Write-AMRLauncherLog 'Local runtime accepted after latest-main commit comparison; skipping full tree fetch, payload hashing, downloads, staging, and replacement.'
        $stageRoot = $null
    } else {
        Set-AMRLauncherProgress -Percent 8 -Status 'A newer or different runtime was found...' -Detail 'Preparing an isolated version without touching the active runtime...'
        New-Item -ItemType Directory -Path $versionsRoot,$sharedRoot,$iconVersionsRoot,$localInstalledIconsRoot -Force | Out-Null
        $stageRoot = Join-Path $versionsRoot ('.staging-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null

        $changed = @()
        foreach ($relative in $expected.Keys) {
            $localPath = Join-Path $installRoot ($relative -replace '/', '\')
            $matches = $false
            if ($remoteTree -and (Test-Path -LiteralPath $localPath -PathType Leaf)) {
                try { $matches = ((Get-AMRGitBlobSha1 -Path $localPath) -eq [string]$remoteTree.Files[$relative]) } catch {}
            }
            if (-not $matches) { $changed += $relative }
        }
        if (-not $sourceComparisonAvailable -and $changed.Count -gt 0) {
            throw 'A live GitHub source comparison is required before downloading or replacing runtime files.'
        }
        $fileCount = $changed.Count
        Write-AMRLauncherLog ('Runtime files requiring download: ' + ($changed -join ', '))
        if ($fileCount -lt 1 -and -not $needsIconExtraction -and -not $needsIconLinkRepair) { throw 'Runtime comparison returned an inconsistent update decision.' }
        $extractIconsNow = $needsIconExtraction
        $downloadPaths = @($changed)

        # Copy only the five runtime components. The archive is considered only when
        # extraction is actually needed, so ordinary launches never hash or download it.
        Copy-AMRRuntimeToStage -Source $installRoot -Destination $stageRoot
        if ($extractIconsNow) {
            $archiveReused = $false
            $archiveCandidates = @(
                (Join-Path $installRoot 'Icons.zip'),
                (Join-Path $runtimeRoot 'Icons.zip')
            ) | Select-Object -Unique
            foreach ($archiveCandidate in $archiveCandidates) {
                if (-not (Test-Path -LiteralPath $archiveCandidate -PathType Leaf)) { continue }
                try {
                    $candidateBlob = Get-AMRGitBlobSha1 -Path $archiveCandidate
                    if ($candidateBlob -eq $remoteIconBlob) {
                        Copy-Item -LiteralPath $archiveCandidate -Destination (Join-Path $stageRoot 'Icons.zip') -Force -ErrorAction Stop
                        $archiveReused = $true
                        Write-AMRLauncherLog ('Reusing locally cached Icons.zip after Git blob verification: ' + $archiveCandidate)
                        break
                    }
                    Write-AMRLauncherLog ('Ignoring a local Icons.zip whose Git blob does not match the current source: ' + $archiveCandidate)
                } catch {
                    Write-AMRLauncherLog ('Could not reuse local Icons.zip; a verified download will be used. ' + $_.Exception.Message)
                }
            }
            if (-not $archiveReused) { $downloadPaths += 'Icons.zip' }
        }
        try {
            Invoke-AMRParallelRuntimePreparation -RelativePaths $downloadPaths -StageRoot $stageRoot -ExpectedBlobs $remoteTree.Files -ExtractIcons $extractIconsNow
        } catch {
            $parallelError = $_.Exception.Message
            Write-AMRLauncherLog ('Parallel preparation reported a failure; checking whether the required runtime files can still be completed safely. ' + $parallelError)
            # Keep icon failures non-fatal: the application has its own verified
            # ProgramData icon bootstrap. Runtime files are still mandatory.
            $missingRuntime = @()
            foreach ($relative in $changed) {
                $candidate = Join-Path $stageRoot ($relative -replace '/', '\')
                $isVerified = $false
                if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                    try { $isVerified = ((Get-AMRGitBlobSha1 -Path $candidate) -eq [string]$remoteTree.Files[$relative]) } catch {}
                }
                if (-not $isVerified) { $missingRuntime += $relative }
            }
            if ($missingRuntime.Count -gt 0) {
                Write-AMRLauncherLog ('Retrying only runtime files that are still missing or unverified: ' + ($missingRuntime -join ', '))
                Invoke-AMRParallelRuntimePreparation -RelativePaths $missingRuntime -StageRoot $stageRoot -ExpectedBlobs $remoteTree.Files -ExtractIcons $false
            }
            if (-not (Test-AMRRuntimeAgainstManifest -Root $stageRoot -Manifest $remoteTree.Files)) {
                throw ('Required runtime preparation failed integrity validation after retry. ' + $parallelError)
            }
            $script:AMRIconPreparationFailed = $true
            Write-AMRLauncherLog 'Runtime integrity is intact. Icon preparation was skipped after failure; the application icon worker will use its existing fallback.'
        }

        # Persist source identities only after every downloaded component passed Git blob verification.
        $stateFiles = [ordered]@{}
        foreach ($relative in $expected.Keys) { $stateFiles[$relative] = [string]$remoteTree.Files[$relative] }
        $state = [ordered]@{
            schemaVersion = 1
            repository = '3mr10aa/Tool-Pro'
            branch = 'main'
            commit = $remoteTree.Commit
            verifiedAtUtc = [DateTime]::UtcNow.ToString('o')
            iconGitBlobSha1 = $remoteIconBlob
            files = $stateFiles
        }
        $statePath = Join-Path $stageRoot '.amr-runtime-state.json'
        [System.IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        if (-not (Test-AMRRuntimeAgainstManifest -Root $stageRoot -Manifest $remoteTree.Files)) {
            throw 'The staged runtime failed its final full-file comparison with the GitHub source.'
        }

        $appStage = Join-Path $stageRoot 'AMR_Windows_Utility_V1.ps1'
        Set-AMRLauncherProgress -Percent 84 -Status 'Runtime files verified — validating application...' -Detail 'Checking PowerShell syntax and runtime file layout...'
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($appStage, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors -and $parseErrors.Count -gt 0) {
            $syntaxSummary = ($parseErrors | Select-Object -First 5 | ForEach-Object { 'Line {0}: {1}' -f $_.Extent.StartLineNumber, $_.Message }) -join [Environment]::NewLine
            throw ('Application PowerShell syntax validation failed:' + [Environment]::NewLine + $syntaxSummary)
        }
        $appInfo = Get-Item -LiteralPath $appStage
        if ($appInfo.Length -lt 100000) { throw 'The downloaded application script is unexpectedly small.' }
        $dllCore = Join-Path $stageRoot 'AMR_WebView2\Microsoft.Web.WebView2.Core.dll'
        $dllWpf = Join-Path $stageRoot 'AMR_WebView2\Microsoft.Web.WebView2.Wpf.dll'
        if (-not (Test-Path -LiteralPath $dllCore -PathType Leaf) -or -not (Test-Path -LiteralPath $dllWpf -PathType Leaf)) {
            throw 'The verified WebView2 managed assemblies are missing from the staged runtime.'
        }

        # The launcher ICO extraction is optional and remains unchanged.
        try {
            $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
            $reader = New-Object System.IO.StreamReader($appStage, $strictUtf8, $true)
            try { $appTextForIcon = $reader.ReadToEnd() } finally { $reader.Dispose() }
            $iconMatch = [regex]::Match($appTextForIcon, '\$amrIconBytes\s*=\s*\[Convert\]::FromBase64String\(''([^'']+)''\)')
            if ($iconMatch.Success) {
                $iconBytes = [Convert]::FromBase64String($iconMatch.Groups[1].Value)
                if ($iconBytes.Length -ge 22 -and $iconBytes[0] -eq 0 -and $iconBytes[1] -eq 0 -and $iconBytes[2] -eq 1) {
                    $frameCount = [BitConverter]::ToUInt16($iconBytes, 4)
                    $chosen = $null
                    for ($i = 0; $i -lt $frameCount; $i++) {
                        $entry = 6 + (16 * $i)
                        $w = [int]$iconBytes[$entry]; if ($w -eq 0) { $w = 256 }
                        $h = [int]$iconBytes[$entry + 1]; if ($h -eq 0) { $h = 256 }
                        $length = [BitConverter]::ToUInt32($iconBytes, $entry + 8)
                        $offset = [BitConverter]::ToUInt32($iconBytes, $entry + 12)
                        if ($w -ge 48 -and $h -ge 48 -and ($offset + $length) -le $iconBytes.Length) {
                            # Keep the largest frame rather than the first one: it is the frame that survives a
                            # downscale to 22px without going soft.
                            if ($null -eq $chosen -or ($w * $h) -gt ($chosen.Width * $chosen.Height)) {
                                $chosen = @{ Width = $w; Height = $h; Length = [int]$length; Offset = [int]$offset }
                            }
                        }
                    }
                    if ($null -ne $chosen) {
                        $pngBytes = New-Object byte[] $chosen.Length
                        [Buffer]::BlockCopy($iconBytes, $chosen.Offset, $pngBytes, 0, $chosen.Length)
                        $pngStream = New-Object System.IO.MemoryStream(,$pngBytes)
                        try {
                            $sourceImage = [System.Drawing.Image]::FromStream($pngStream)
                            try { $script:AMRIconBitmap = New-Object System.Drawing.Bitmap($sourceImage) } finally { $sourceImage.Dispose() }
                            try { $captionIcon.Invalidate() } catch {}
                        } finally { $pngStream.Dispose() }
                        $singleIco = New-Object byte[] (22 + $chosen.Length)
                        $singleIco[2] = 1; $singleIco[4] = 1
                        $singleIco[6] = [byte]($chosen.Width -band 255); $singleIco[7] = [byte]($chosen.Height -band 255)
                        $singleIco[10] = 1; $singleIco[12] = 32
                        [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]$chosen.Length), 0, $singleIco, 14, 4)
                        [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]22), 0, $singleIco, 18, 4)
                        [Buffer]::BlockCopy($pngBytes, 0, $singleIco, 22, $chosen.Length)
                        $iconStream = New-Object System.IO.MemoryStream(,$singleIco)
                        try { $form.Icon = New-Object System.Drawing.Icon($iconStream) } finally { $iconStream.Dispose() }
                        Write-AMRLauncherLog ('Applied embedded AMR icon ({0}x{1}).' -f $chosen.Width, $chosen.Height)
                    }
                }
            }
        } catch { Write-AMRLauncherLog ('Optional launcher icon extraction failed: ' + $_.Exception.Message) }

        # Publish extracted icons into a new immutable content-addressed folder.
        # Keep the verified ZIP and write the app's native cache metadata beside it;
        # this lets the elevated app reuse the same download instead of downloading it again.
        $stagedIcons = Join-Path $stageRoot 'Icons'
        $stagedArchive = Join-Path $stageRoot 'Icons.zip'
        $stagedMarkerPath = Join-Path $stagedIcons '.amr-icons-source.json'
        $stagedMarkerValid = $false
        if (Test-Path -LiteralPath $stagedMarkerPath -PathType Leaf) {
            try {
                $stagedMarker = Get-Content -LiteralPath $stagedMarkerPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $stagedMarkerValid = (([string]$stagedMarker.sourceGitBlobSha1).ToLowerInvariant() -eq $remoteIconBlob)
            } catch {}
        }
        $stagedIconsReady = $extractIconsNow -and
            (Test-AMRIconCacheUsable -IconDirectory $stagedIcons -Minimum 100) -and
            (Test-Path -LiteralPath (Join-Path $stagedIcons 'manifest.json') -PathType Leaf) -and $stagedMarkerValid
        if ($stagedIconsReady) {
            if (Test-Path -LiteralPath $iconsPath -PathType Container) {
                $iconsPath = Join-Path $iconVersionsRoot ($remoteIconBlob + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
            }
            [System.IO.Directory]::Move($stagedIcons,$iconsPath)
            if (-not (Test-Path -LiteralPath $stagedArchive -PathType Leaf)) { throw 'Verified icon archive disappeared before cache publication.' }
            Copy-Item -LiteralPath $stagedArchive -Destination (Join-Path $iconsPath 'icons.zip') -Force -ErrorAction Stop
            $appImageExtensions = @('.png','.jpg','.jpeg','.jpe','.jfif','.bmp','.dib','.gif','.tif','.tiff','.ico','.webp','.wdp','.jxr','.hdp','.heic','.heif','.avif','.jp2','.j2k','.dds','.tga','.pcx','.ppm','.pgm','.pbm')
            $appImageCount = @(Get-ChildItem -LiteralPath $iconsPath -File -ErrorAction Stop | Where-Object { $appImageExtensions -contains $_.Extension.ToLowerInvariant() -and $_.Length -gt 32 }).Count
            if ($appImageCount -lt 100) { throw 'The published icon generation does not meet the application cache minimum.' }
            $appCache = [ordered]@{
                schemaVersion = 2
                repository = '3mr10aa/Tool-Pro'
                branch = 'main'
                file = 'Icons.zip'
                source = ($repoRaw + '/Icons.zip')
                size = [long](Get-Item -LiteralPath (Join-Path $iconsPath 'icons.zip')).Length
                sha = $remoteIconBlob
                imageCount = $appImageCount
                manifest = 'manifest.json'
                manifestSchemaVersion = 1
                updatedUtc = [DateTime]::UtcNow.ToString('o')
            }
            [System.IO.File]::WriteAllText((Join-Path $iconsPath 'icons.cache.json'),($appCache | ConvertTo-Json -Depth 4),(New-Object System.Text.UTF8Encoding($false)))
            Remove-Item -LiteralPath $stagedArchive -Force -ErrorAction SilentlyContinue
            Write-AMRLauncherLog ('Published verified icon generation and application-native cache metadata: ' + $iconsPath)
        } elseif ($extractIconsNow) {
            Write-AMRLauncherLog 'Icon download or extraction was unavailable. Preserving any previous icon generation and allowing the application fallback to run.'
            if ($priorIconsPath -and (Test-Path -LiteralPath $priorIconsPath -PathType Container)) {
                $iconsPath = $priorIconsPath
            } else {
                New-Item -ItemType Directory -Path $iconsPath -Force | Out-Null
            }
        }
        if (-not (Test-Path -LiteralPath $iconsPath -PathType Container)) {
            New-Item -ItemType Directory -Path $iconsPath -Force | Out-Null
        }

        # Preserve LocalInstalled independently of the downloaded archive. A junction
        # lets every immutable icon generation share the same user-specific cache.
        $localLink = Join-Path $iconsPath 'LocalInstalled'
        if (-not (Test-Path -LiteralPath $localLink)) {
            New-Item -ItemType Junction -Path $localLink -Target $localInstalledIconsRoot -ErrorAction Stop | Out-Null
        }
        $stageIconLink = Join-Path $stageRoot 'Icons'
        if (Test-Path -LiteralPath $stageIconLink) { Remove-Item -LiteralPath $stageIconLink -Force -Recurse -ErrorAction Stop }
        New-Item -ItemType Junction -Path $stageIconLink -Target $iconsPath -ErrorAction Stop | Out-Null

        # Each app version has a unique directory. Only this unused staging directory
        # is renamed; the active Runtime and its loaded WebView2 files are never moved.
        $versionId = ([string]$remoteTree.Commit).ToLowerInvariant() + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
        $finalVersionRoot = Join-Path $versionsRoot $versionId
        [System.IO.Directory]::Move($stageRoot,$finalVersionRoot)
        $stageRoot = $null
        $installRoot = $finalVersionRoot
        $pendingVersionCommit = $true
        $pendingVersionId = $versionId
        $pendingIconRelativePath = [string]$iconsPath
        if ($pendingIconRelativePath.StartsWith($runtimeRoot,[StringComparison]::OrdinalIgnoreCase)) {
            $pendingIconRelativePath = $pendingIconRelativePath.Substring($runtimeRoot.Length).TrimStart('\')
        }
        Write-AMRLauncherLog ('Prepared isolated runtime version: ' + $versionId + '. Existing versions were not moved or deleted.')
    }

    $appPath = Join-Path $installRoot 'AMR_Windows_Utility_V1.ps1'
    # Load branding from the verified application source on EVERY launch,
    # including cache-hit launches where no runtime staging occurs.
    try {
        if (Test-Path -LiteralPath $appPath -PathType Leaf) {
            $iconReader = New-Object System.IO.StreamReader($appPath,(New-Object System.Text.UTF8Encoding($false,$true)),$true)
            try { $appTextForLauncherIcon = $iconReader.ReadToEnd() } finally { $iconReader.Dispose() }
            $iconMatchForLauncher = [regex]::Match($appTextForLauncherIcon, '\$amrIconBytes\s*=\s*\[Convert\]::FromBase64String\(''([^'']+)''\)')
            if ($iconMatchForLauncher.Success) {
                $launcherIconBytes = [Convert]::FromBase64String($iconMatchForLauncher.Groups[1].Value)
                if ($launcherIconBytes.Length -ge 22 -and $launcherIconBytes[0] -eq 0 -and $launcherIconBytes[1] -eq 0 -and $launcherIconBytes[2] -eq 1) {
                    $launcherFrameCount = [BitConverter]::ToUInt16($launcherIconBytes,4)
                    $launcherChosenFrame = $null
                    for ($frameIndex = 0; $frameIndex -lt $launcherFrameCount; $frameIndex++) {
                        $frameEntry = 6 + (16 * $frameIndex)
                        if (($frameEntry + 16) -gt $launcherIconBytes.Length) { break }
                        $frameW = [int]$launcherIconBytes[$frameEntry]; if ($frameW -eq 0) { $frameW = 256 }
                        $frameH = [int]$launcherIconBytes[$frameEntry + 1]; if ($frameH -eq 0) { $frameH = 256 }
                        $frameLength = [BitConverter]::ToUInt32($launcherIconBytes,$frameEntry + 8)
                        $frameOffset = [BitConverter]::ToUInt32($launcherIconBytes,$frameEntry + 12)
                        if ($frameW -ge 32 -and $frameH -ge 32 -and $frameLength -gt 0 -and ($frameOffset + $frameLength) -le $launcherIconBytes.Length) {
                            if ($null -eq $launcherChosenFrame -or ($frameW * $frameH) -gt ($launcherChosenFrame.Width * $launcherChosenFrame.Height)) {
                                $launcherChosenFrame = @{ Width=$frameW; Height=$frameH; Length=[int]$frameLength; Offset=[int]$frameOffset }
                            }
                        }
                    }
                    if ($null -ne $launcherChosenFrame) {
                        $launcherPngBytes = New-Object byte[] $launcherChosenFrame.Length
                        [Buffer]::BlockCopy($launcherIconBytes,$launcherChosenFrame.Offset,$launcherPngBytes,0,$launcherPngBytes.Length)
                        $launcherPngStream = New-Object System.IO.MemoryStream(,$launcherPngBytes)
                        try {
                            $launcherSourceImage = [System.Drawing.Image]::FromStream($launcherPngStream)
                            try {
                                $script:AMRIconBitmap = New-Object System.Drawing.Bitmap($launcherSourceImage)
                                try { $captionIcon.Invalidate() } catch {}
                                $launcherIcoBytes = New-Object byte[] (22 + $launcherPngBytes.Length)
                                $launcherIcoBytes[2]=1; $launcherIcoBytes[4]=1
                                $launcherIcoBytes[6]=[byte]($launcherChosenFrame.Width -band 255)
                                $launcherIcoBytes[7]=[byte]($launcherChosenFrame.Height -band 255)
                                $launcherIcoBytes[10]=1; $launcherIcoBytes[12]=32
                                [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]$launcherPngBytes.Length),0,$launcherIcoBytes,14,4)
                                [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]22),0,$launcherIcoBytes,18,4)
                                [Buffer]::BlockCopy($launcherPngBytes,0,$launcherIcoBytes,22,$launcherPngBytes.Length)
                                $launcherIcoStream = New-Object System.IO.MemoryStream(,$launcherIcoBytes)
                                try { $form.Icon = New-Object System.Drawing.Icon($launcherIcoStream) } finally { $launcherIcoStream.Dispose() }
                            } finally { $launcherSourceImage.Dispose() }
                        } finally { $launcherPngStream.Dispose() }
                        Write-AMRLauncherLog ('Loaded launcher branding icon from verified application source ({0}x{1}).' -f $launcherChosenFrame.Width,$launcherChosenFrame.Height)
                    } else { Write-AMRLauncherLog 'Application icon data was found, but no suitable ICO frame was available.' }
                } else { Write-AMRLauncherLog 'Application icon data was not a valid ICO stream.' }
            } else { Write-AMRLauncherLog 'Application source did not contain the expected embedded AMR icon declaration.' }
        }
    } catch { Write-AMRLauncherLog ('Launcher branding icon load failed: ' + $_.Exception.Message) }

    $powershellExe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $powershellExe -PathType Leaf)) { $powershellExe = 'powershell.exe' }

    # The app reads its icon cache from ProgramData, while launcher preparation
    # happens safely under LocalAppData. Bridge the two in the SAME elevated
    # process used to launch the app, so this does not add a second UAC prompt.
    $launchBootstrapPath = Join-Path $env:TEMP ('AMR-ToolPro-Launch-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $launchBootstrap = @'
$ErrorActionPreference = 'Stop'
$sourceIcons = __ICON_SOURCE__
$appPath = __APP_PATH__
$logPath = __LOG_PATH__
$expectedIconBlob = '__ICON_BLOB__'
function Write-AMRLaunchBootstrapLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $logPath -Encoding UTF8 -Value ('[' + [DateTime]::UtcNow.ToString('o') + '] ' + $Message) } catch {}
}
function Get-AMRLaunchBootstrapGitBlobSha1 {
    param([string]$Path)
    $info = Get-Item -LiteralPath $Path -ErrorAction Stop
    $header = [Text.Encoding]::ASCII.GetBytes(('blob {0}' -f $info.Length) + [char]0)
    $sha = [Security.Cryptography.SHA1]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try {
        [void]$sha.TransformBlock($header,0,$header.Length,$header,0)
        $buffer = New-Object byte[] 65536
        while (($read=$stream.Read($buffer,0,$buffer.Length)) -gt 0) { [void]$sha.TransformBlock($buffer,0,$read,$buffer,0) }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0),0,0)
        return ([BitConverter]::ToString($sha.Hash)).Replace('-','').ToLowerInvariant()
    } finally { $stream.Dispose(); $sha.Dispose() }
}
try {
    $sourceZip = Join-Path $sourceIcons 'icons.zip'
    $sourceMetaPath = Join-Path $sourceIcons 'icons.cache.json'
    $sourceManifestPath = Join-Path $sourceIcons 'manifest.json'
    $sourceMeta = $null
    if ((Test-Path -LiteralPath $sourceZip -PathType Leaf) -and
        (Test-Path -LiteralPath $sourceMetaPath -PathType Leaf) -and
        (Test-Path -LiteralPath $sourceManifestPath -PathType Leaf)) {
        $sourceMeta = Get-Content -LiteralPath $sourceMetaPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $sourceManifest = Get-Content -LiteralPath $sourceManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([int]$sourceManifest.schemaVersion -ne 1 -or
            [int]$sourceManifest.iconCount -ne [int]$sourceMeta.imageCount -or
            @($sourceManifest.entries.PSObject.Properties).Count -ne [int]$sourceMeta.imageCount) {
            throw 'The staged icon manifest is incomplete or does not match its cache metadata.'
        }
    }
    if ($sourceMeta -and [int]$sourceMeta.schemaVersion -ge 2 -and
        [string]$sourceMeta.repository -eq '3mr10aa/Tool-Pro' -and
        [string]$sourceMeta.branch -eq 'main' -and
        [string]$sourceMeta.file -eq 'Icons.zip' -and
        ([string]$sourceMeta.sha).ToLowerInvariant() -eq $expectedIconBlob -and
        [long]$sourceMeta.size -eq (Get-Item -LiteralPath $sourceZip).Length) {

        $destinationIcons = Join-Path $env:ProgramData 'AMR Windows Utility\Icons'
        New-Item -ItemType Directory -Path $destinationIcons -Force | Out-Null
        $destinationZip = Join-Path $destinationIcons 'icons.zip'
        $destinationMetaPath = Join-Path $destinationIcons 'icons.cache.json'
        $destinationMatches = $false
        try {
            $destinationManifestPath = Join-Path $destinationIcons 'manifest.json'
            if ((Test-Path -LiteralPath $destinationZip -PathType Leaf) -and
                (Test-Path -LiteralPath $destinationMetaPath -PathType Leaf) -and
                (Test-Path -LiteralPath $destinationManifestPath -PathType Leaf)) {
                $existingMeta = Get-Content -LiteralPath $destinationMetaPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $existingManifest = Get-Content -LiteralPath $destinationManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $existingCount = @(Get-ChildItem -LiteralPath $destinationIcons -File -ErrorAction Stop |
                    Where-Object { @('.png','.jpg','.jpeg','.jpe','.jfif','.bmp','.dib','.gif','.tif','.tiff','.ico','.webp','.wdp','.jxr','.hdp','.heic','.heif','.avif','.jp2','.j2k','.dds','.tga','.pcx','.ppm','.pgm','.pbm') -contains $_.Extension.ToLowerInvariant() -and $_.Length -gt 32 }).Count
                $destinationMatches = ([string]$existingMeta.repository -eq '3mr10aa/Tool-Pro' -and
                    [string]$existingMeta.branch -eq 'main' -and [string]$existingMeta.file -eq 'Icons.zip' -and
                    ([string]$existingMeta.sha).ToLowerInvariant() -eq $expectedIconBlob -and
                    [long]$existingMeta.size -eq (Get-Item -LiteralPath $destinationZip).Length -and
                    $existingCount -eq [int]$sourceMeta.imageCount -and
                    [int]$existingManifest.schemaVersion -eq 1 -and
                    [int]$existingManifest.iconCount -eq [int]$sourceMeta.imageCount -and
                    @($existingManifest.entries.PSObject.Properties).Count -eq [int]$sourceMeta.imageCount)
            }
        } catch { $destinationMatches = $false }

        if (-not $destinationMatches) {
            # Invalidate the old marker before touching any image or archive. If the
            # copy is interrupted, the app will detect a cold cache and run its fallback.
            if (Test-Path -LiteralPath $destinationMetaPath -PathType Leaf) {
                Remove-Item -LiteralPath $destinationMetaPath -Force -ErrorAction Stop
            }
            $supported = @('.png','.jpg','.jpeg','.jpe','.jfif','.bmp','.dib','.gif','.tif','.tiff','.ico','.webp','.wdp','.jxr','.hdp','.heic','.heif','.avif','.jp2','.j2k','.dds','.tga','.pcx','.ppm','.pgm','.pbm')
            $sourceImages = @(Get-ChildItem -LiteralPath $sourceIcons -File -ErrorAction Stop |
                Where-Object { $supported -contains $_.Extension.ToLowerInvariant() -and $_.Length -gt 32 })
            if ($sourceImages.Count -lt [int]$sourceMeta.imageCount) { throw 'Launcher icon generation is incomplete; app fallback will be used.' }
            # ProgramData\AMR-Utility\Icons is the archive-owned top-level cache.
            # Remove stale archive images before publishing the new generation;
            # LocalInstalled remains isolated in its own subfolder and is untouched.
            Get-ChildItem -LiteralPath $destinationIcons -File -ErrorAction Stop |
                Where-Object { $supported -contains $_.Extension.ToLowerInvariant() } |
                Remove-Item -Force -ErrorAction Stop
            # Copy the large flat image set concurrently. The cache metadata marker
            # was removed above and is published only after every file is copied and
            # the ZIP is verified, so an interrupted copy is never treated as complete.
            $copyStartedUtc = [DateTime]::UtcNow
            $robocopyExe = Join-Path $env:SystemRoot 'System32\robocopy.exe'
            if (-not (Test-Path -LiteralPath $robocopyExe -PathType Leaf)) { throw 'Robocopy is unavailable for the parallel ProgramData icon handoff.' }
            $imageMasks = @('*.png','*.jpg','*.jpeg','*.jpe','*.jfif','*.bmp','*.dib','*.gif','*.tif','*.tiff','*.ico','*.webp','*.wdp','*.jxr','*.hdp','*.heic','*.heif','*.avif','*.jp2','*.j2k','*.dds','*.tga','*.pcx','*.ppm','*.pgm','*.pbm')
            & $robocopyExe $sourceIcons $destinationIcons $imageMasks '/MT:8' '/R:1' '/W:1' '/COPY:DAT' '/NFL' '/NDL' '/NJH' '/NJS' '/NP' | Out-Null
            $robocopyExitCode = $LASTEXITCODE
            if ($robocopyExitCode -ge 8) { throw ('Parallel ProgramData icon copy failed; Robocopy exit code: ' + $robocopyExitCode) }
            Write-AMRLaunchBootstrapLog ("Parallel ProgramData icon copy completed: {0} images; elapsed={1:N1}s; RobocopyExit={2}." -f $sourceImages.Count,([DateTime]::UtcNow - $copyStartedUtc).TotalSeconds,$robocopyExitCode)
            $manifestTemporary = $destinationManifestPath + '.amr-launcher-new'
            Copy-Item -LiteralPath $sourceManifestPath -Destination $manifestTemporary -Force -ErrorAction Stop
            Move-Item -LiteralPath $manifestTemporary -Destination $destinationManifestPath -Force -ErrorAction Stop
            $zipTemporary = $destinationZip + '.amr-launcher-new'
            Copy-Item -LiteralPath $sourceZip -Destination $zipTemporary -Force -ErrorAction Stop
            if ((Get-AMRLaunchBootstrapGitBlobSha1 -Path $zipTemporary) -ne $expectedIconBlob) {
                Remove-Item -LiteralPath $zipTemporary -Force -ErrorAction SilentlyContinue
                throw 'ProgramData icon archive failed its GitHub blob verification; app fallback will be used.'
            }
            Move-Item -LiteralPath $zipTemporary -Destination $destinationZip -Force -ErrorAction Stop
            $metaTemporary = $destinationMetaPath + '.amr-launcher-new'
            Copy-Item -LiteralPath $sourceMetaPath -Destination $metaTemporary -Force -ErrorAction Stop
            Move-Item -LiteralPath $metaTemporary -Destination $destinationMetaPath -Force -ErrorAction Stop
            Write-AMRLaunchBootstrapLog ('Published verified launcher icon cache into ProgramData: ' + $sourceImages.Count + ' images.')
        } else {
            Write-AMRLaunchBootstrapLog 'ProgramData icon cache matches the saved source fingerprint and metadata; skipping archive re-hash and copy.'
        }
    } else {
        Write-AMRLaunchBootstrapLog 'No complete verified launcher icon generation was available; continuing so the app icon fallback can run.'
    }
} catch {
    Write-AMRLaunchBootstrapLog ('Non-fatal icon cache handoff warning; app fallback remains enabled: ' + $_.Exception.Message)
}
try {
    # Run the app in a fresh Windows PowerShell process using -File, matching the
    # previously working direct-launch path. Do not invoke it with '&' inside this
    # bootstrap: the app has its own STA/admin self-bootstrap and an 'exit' there
    # would terminate this wrapper before the launcher can observe the app window.
    $appPowerShell = Join-Path $PSHOME 'powershell.exe'
    $quotedAppPath = '"' + $appPath.Replace('"','""') + '"'
    # The telemetry folder is passed in explicitly so the utility writes where the senders read, even if a
    # relaunch ever lands in a different profile.
    $appTelemetryArgument = ''
    if (-not [string]::IsNullOrWhiteSpace([string]$telemetryRoot)) { $appTelemetryArgument = ' -TelemetryRoot "' + ([string]$telemetryRoot).Replace('"','""') + '"' }
    $appArguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -File ' + $quotedAppPath + $appTelemetryArgument
    $child = Start-Process -FilePath $appPowerShell -ArgumentList $appArguments -WorkingDirectory (Split-Path -Parent $appPath) -WindowStyle Hidden -PassThru -ErrorAction Stop
    try {
        $child.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
        Write-AMRLaunchBootstrapLog ('AMR application process priority set to High (PID ' + $child.Id + ').')
    } catch {
        Write-AMRLaunchBootstrapLog ('WARNING: Could not set AMR application process priority to High: ' + $_.Exception.Message)
    }
    [System.IO.File]::WriteAllText(__APP_PID_FILE__,[string]$child.Id,(New-Object System.Text.UTF8Encoding($false)))
    $child.WaitForExit()
} finally {
    try { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue } catch {}
}
'@
    $launchBootstrap = $launchBootstrap.Replace('__ICON_SOURCE__', (ConvertTo-AMRPSSingleQuoted ([string]$iconsPath)))
    $launchBootstrap = $launchBootstrap.Replace('__APP_PATH__', (ConvertTo-AMRPSSingleQuoted $appPath))
    $launchBootstrap = $launchBootstrap.Replace('__LOG_PATH__', (ConvertTo-AMRPSSingleQuoted $logPath))
    $launchBootstrap = $launchBootstrap.Replace('__APP_PID_FILE__', (ConvertTo-AMRPSSingleQuoted $appPidMarkerPath))
    $launchBootstrap = $launchBootstrap.Replace('__ICON_BLOB__', ([string]$remoteIconBlob).ToLowerInvariant())
    [System.IO.File]::WriteAllText($launchBootstrapPath,$launchBootstrap,(New-Object System.Text.UTF8Encoding($false)))
    $quotedBootstrap = '"' + $launchBootstrapPath.Replace('"','""') + '"'
    $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -File ' + $quotedBootstrap
    Write-AMRLauncherTiming 'runtime-ready'
    Set-AMRLauncherProgress -Percent 94 -Status 'Launching AMR Tool-Pro...' -Detail 'Waiting for the main application window to appear...'
    Write-AMRLauncherLog ('Launching verified app through the elevated icon-cache handoff from ' + $appPath)
    # The main application requires Administrator privileges. Its own bootstrap
    # relaunches itself with RunAs when started unelevated, then exits the first
    # PowerShell process. Launch elevated here so the launcher tracks the real
    # application process instead of mistaking that intentional self-relaunch
    # for an application crash. Windows will show the standard UAC consent prompt.
    $bootstrapProcess = Start-Process -FilePath $powershellExe -ArgumentList $arguments -WorkingDirectory $installRoot -WindowStyle Hidden -Verb RunAs -PassThru -ErrorAction Stop

    # The elevated bootstrap writes the PID of the separate -STA -File app process
    # only after the icon-cache handoff is complete. Track that real app process,
    # not the short-lived wrapper process.
    $pidDeadline = [DateTime]::UtcNow.AddSeconds(45)
    while ([DateTime]::UtcNow -lt $pidDeadline -and -not (Test-Path -LiteralPath $appPidMarkerPath -PathType Leaf)) {
        Pump-AMRLauncherUI
        $bootstrapProcess.Refresh()
        if ($bootstrapProcess.HasExited) { throw 'The elevated launch bootstrap exited before starting the AMR application.' }
        Start-Sleep -Milliseconds 60
    }
    if (-not (Test-Path -LiteralPath $appPidMarkerPath -PathType Leaf)) { throw 'The elevated launch bootstrap did not report the AMR application process ID.' }
    $appPidText = (Get-Content -LiteralPath $appPidMarkerPath -Raw -ErrorAction Stop).Trim()
    $appPid = 0
    if (-not [int]::TryParse($appPidText,[ref]$appPid) -or $appPid -le 0) { throw 'The elevated launch bootstrap reported an invalid application process ID.' }
    $appProcess = Get-Process -Id $appPid -ErrorAction Stop
    Write-AMRLauncherTiming 'utility-process-started'

    # Detect the actual visible WPF window; do not fake a 100% download indicator.
    $appHandle = [IntPtr]::Zero
    $stableSince = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(180)
    while ([DateTime]::UtcNow -lt $deadline) {
        Pump-AMRLauncherUI
        $appProcess.Refresh()
        if ($appProcess.HasExited) { throw 'The AMR application exited before its main window appeared.' }
        $candidate = [IntPtr]::Zero
        try {
            $candidate = $appProcess.MainWindowHandle
            if ($candidate -eq [IntPtr]::Zero) { $candidate = [AMR.ToolProLauncherNative]::FindVisibleWindow($appProcess.Id) }
        } catch {}
        if ($candidate -ne [IntPtr]::Zero) {
            if ($candidate -ne $appHandle) { $appHandle = $candidate; $stableSince = [DateTime]::UtcNow }
            elseif ($null -ne $stableSince -and ([DateTime]::UtcNow - $stableSince).TotalSeconds -ge 1.2) { break }
        } else { $appHandle = [IntPtr]::Zero; $stableSince = $null }
        if ($null -ne $stableSince) {
            $elapsed = ([DateTime]::UtcNow - $stableSince).TotalSeconds
            $waitingPercent = [Math]::Min(98, 94 + [int][Math]::Floor($elapsed * 1.5))
            if ($waitingPercent -gt $script:ProgressValue) {
                Set-AMRLauncherProgress -Percent $waitingPercent -Status 'Almost there — polishing the handoff...' -Detail 'The application is opening. Preparing a seamless transition...'
            }
        }
        Start-Sleep -Milliseconds 70
    }
    if ($appHandle -eq [IntPtr]::Zero) { throw 'The AMR main window did not become visible within 180 seconds.' }

    if ($pendingVersionCommit) {
        try {
            $pointer = [ordered]@{
                schemaVersion = 1
                repository = '3mr10aa/Tool-Pro'
                branch = 'main'
                versionId = $pendingVersionId
                commit = [string]$remoteTree.Commit
                iconPath = $pendingIconRelativePath
                committedAtUtc = [DateTime]::UtcNow.ToString('o')
            }
            $pointerTemp = $currentStatePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
            [System.IO.File]::WriteAllText($pointerTemp,($pointer | ConvertTo-Json -Depth 4),(New-Object System.Text.UTF8Encoding($false)))
            if (Test-Path -LiteralPath $currentStatePath -PathType Leaf) {
                # .NET Framework on Windows PowerShell 5.1 requires a valid backup
                # path here; passing $null can throw "The path is not of a legal form."
                $pointerBackup = $currentStatePath + '.' + [guid]::NewGuid().ToString('N') + '.bak'
                [System.IO.File]::Replace($pointerTemp,$currentStatePath,$pointerBackup)
                if (Test-Path -LiteralPath $pointerBackup -PathType Leaf) {
                    Remove-Item -LiteralPath $pointerBackup -Force -ErrorAction SilentlyContinue
                }
            } else {
                [System.IO.File]::Move($pointerTemp,$currentStatePath)
            }
            Write-AMRLauncherLog ('Committed current runtime pointer after the new application window became visible: ' + $pendingVersionId)
        } catch {
            Write-AMRLauncherLog ('WARNING: new runtime started successfully, but current-version pointer could not be committed; previous pointer remains intact. ' + $_.Exception.Message)
            try { if ($pointerTemp -and (Test-Path -LiteralPath $pointerTemp)) { Remove-Item -LiteralPath $pointerTemp -Force -ErrorAction SilentlyContinue } } catch {}
        }
    }

    $appRect = New-Object AMR.RECT
    if (-not [AMR.ToolProLauncherNative]::GetWindowRect($appHandle, [ref]$appRect)) { throw 'Could not read the AMR application window bounds for the transition.' }
    $targetX = $appRect.Left; $targetY = $appRect.Top
    $targetW = [Math]::Max(320, ($appRect.Right - $appRect.Left))
    $targetH = [Math]::Max(240, ($appRect.Bottom - $appRect.Top))

    # The last 100% is reserved for the confirmed, visible application handoff.
    Set-AMRLauncherProgress -Percent 100 -Status 'Your AMR experience is ready!' -Detail 'Enjoy the new experience. Thank you for your support.'
    Write-AMRLauncherLog ('Main window confirmed (PID {0}, HWND {1}); beginning animated handoff.' -f $appProcess.Id, $appHandle)
    Write-AMRLauncherTiming 'utility-window-confirmed'
    Pump-AMRLauncherUI
    Start-Sleep -Milliseconds 180

    # Boom handoff: the content clears, then the glass detonates outward to the app window bounds with a
    # hard start and a long soft deceleration, fading as it lands. The gate above is unchanged.
    $script:AMRHandoffFlavors = @{
        1 = @{ DurationMs = 900;  Spring = $false; Power = 5.0; SpringDecay = 0.0; SpringFreq = 0.0; FadeFrom = 0.55; MaxScale = 1.0 }
        2 = @{ DurationMs = 1000; Spring = $true;  Power = 0.0; SpringDecay = 9.0; SpringFreq = 10.0; FadeFrom = 0.60; MaxScale = 1.06 }
    }
    $flavor = $script:AMRHandoffFlavors[[int]$script:AMRHandoffFlavor]
    if (-not $flavor) { $flavor = $script:AMRHandoffFlavors[1] }
    & $script:AMRCompleteEntrance
    foreach ($clearControl in @($footer, $script:DetailLabel, $tagline, $edition, $thanks, $script:StatusLabel, $script:PercentLabel, $script:ProgressTrack, $captionRule, $caption)) {
        $clearControl.Visible = $false
        Pump-AMRLauncherUI
        Start-Sleep -Milliseconds 22
    }
    $form.MinimumSize = New-Object System.Drawing.Size(1, 1)
    $startBounds = $form.Bounds
    $handoffClock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($handoffClock.ElapsedMilliseconds -lt $flavor.DurationMs) {
        $u = [Math]::Min(1.0, $handoffClock.ElapsedMilliseconds / [double]$flavor.DurationMs)
        if ($flavor.Spring) {
            $ease = [Math]::Min([double]$flavor.MaxScale, 1.0 - [Math]::Exp(-$flavor.SpringDecay * $u) * [Math]::Cos($flavor.SpringFreq * $u))
        } else {
            $ease = 1.0 - [Math]::Pow(1.0 - $u, $flavor.Power)
        }
        $x = [int][Math]::Round($startBounds.X + (($targetX - $startBounds.X) * $ease))
        $y = [int][Math]::Round($startBounds.Y + (($targetY - $startBounds.Y) * $ease))
        $w = [int][Math]::Round($startBounds.Width + (($targetW - $startBounds.Width) * $ease))
        $h = [int][Math]::Round($startBounds.Height + (($targetH - $startBounds.Height) * $ease))
        $form.SetBounds($x, $y, [Math]::Max(1, $w), [Math]::Max(1, $h))
        if ($u -gt $flavor.FadeFrom) {
            $fadeT = ($u - $flavor.FadeFrom) / (1.0 - $flavor.FadeFrom)
            $form.Opacity = [Math]::Max(0.0, 1.0 - $fadeT)
        }
        Pump-AMRLauncherUI
        Start-Sleep -Milliseconds 8
    }
    $form.Opacity = 0

    $form.TopMost = $false
    $form.Hide()
    $form.Close()
    $form.Dispose()
    $script:LauncherForm = $null
    try {
        [void][AMR.ToolProLauncherNative]::AllowSetForegroundWindow($appProcess.Id)
        [void][AMR.ToolProLauncherNative]::ShowWindow($appHandle, 9)
        [void][AMR.ToolProLauncherNative]::SetForegroundWindow($appHandle)
    } catch { Write-AMRLauncherLog ('Final foreground activation warning: ' + $_.Exception.Message) }
    Write-AMRLauncherLog 'Launcher transition completed; only the main application remains visible.'
    Write-AMRLauncherTiming 'handover-complete'

    # Telemetry consent is automatic and silent (no UI, no prompt). The consent
    # file is written here, then the hidden background worker is started
    # unconditionally in a separate process. Nothing blocks the main app.
    try {
        $null = Get-AMRTelemetryConsent -ConsentPath (Join-Path $telemetryRoot 'consent.json')
        Start-AMRTelemetryWorker -TelemetryRoot $telemetryRoot -LauncherVersion $launcherVersion
        Start-AMRTelemetryEvents -TelemetryRoot $telemetryRoot -LauncherVersion $launcherVersion
        Write-AMRLauncherTiming 'telemetry-scheduled'
    } catch {
        Write-AMRLauncherLog ('Could not schedule background telemetry; continuing application session: ' + $_.Exception.Message)
    }

    # One click in the app's empty title-bar area so the app takes its transparent state. Single attempt,
    # no retry. Skipped silently unless the app window is foreground and the target point is on that window.
    try {
        Start-Sleep -Milliseconds 160
        $clickRect = New-Object AMR.RECT
        if ([AMR.ToolProLauncherNative]::GetWindowRect($appHandle, [ref]$clickRect)) {
            $clickW = $clickRect.Right - $clickRect.Left
            $clickH = $clickRect.Bottom - $clickRect.Top
            $foregroundNow = [AMR.ToolProLauncherNative]::GetForegroundWindow()
            if ($clickW -ge 480 -and $clickH -ge 200 -and $foregroundNow -eq $appHandle) {
                $clickX = $clickRect.Left + [int]($clickW / 2)
                $clickY = $clickRect.Top + 14
                $hitPoint = New-Object AMR.POINT
                $hitPoint.X = $clickX; $hitPoint.Y = $clickY
                $hitWindow = [AMR.ToolProLauncherNative]::WindowFromPoint($hitPoint)
                $hitRoot = [IntPtr]::Zero
                if ($hitWindow -ne [IntPtr]::Zero) { $hitRoot = [AMR.ToolProLauncherNative]::GetAncestor($hitWindow, 2) }
                if ($hitRoot -eq $appHandle) {
                    $savedCursor = New-Object AMR.POINT
                    $haveCursor = [AMR.ToolProLauncherNative]::GetCursorPos([ref]$savedCursor)
                    if ([AMR.ToolProLauncherNative]::SetCursorPos($clickX, $clickY)) {
                        Start-Sleep -Milliseconds 40
                        [AMR.ToolProLauncherNative]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
                        [AMR.ToolProLauncherNative]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
                        Start-Sleep -Milliseconds 40
                        if ($haveCursor) { [void][AMR.ToolProLauncherNative]::SetCursorPos($savedCursor.X, $savedCursor.Y) }
                    }
                }
            }
        }
    } catch {}

    # Keep extracted icons locally; refresh only when the verified GitHub archive fingerprint changes.
}
catch {
    Write-AMRLauncherLog ('LAUNCHER ERROR: ' + $_.Exception.ToString())
    try {
        if ($script:LauncherForm -and -not $script:LauncherForm.IsDisposed) {
            $script:LauncherForm.TopMost = $false
            $script:LauncherForm.Close()
            $script:LauncherForm.Dispose()
            $script:LauncherForm = $null
        }
    } catch {}
    $message = 'AMR Tool-Pro could not start.' + [Environment]::NewLine + [Environment]::NewLine + $_.Exception.Message + [Environment]::NewLine + [Environment]::NewLine + 'Launcher log: ' + $logPath
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        [System.Windows.Forms.MessageBox]::Show($message, 'AMR Tool-Pro Launcher', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch { Write-Error $message }
}
finally {
    try {
        if ($script:LauncherForm -and -not $script:LauncherForm.IsDisposed) {
            $script:LauncherForm.Close(); $script:LauncherForm.Dispose(); $script:LauncherForm = $null
        }
    } catch {}
    if ($stageRoot -and (Test-Path -LiteralPath $stageRoot)) {
        Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($appPidMarkerPath -and (Test-Path -LiteralPath $appPidMarkerPath -PathType Leaf)) { Remove-Item -LiteralPath $appPidMarkerPath -Force -ErrorAction SilentlyContinue }
    if ($launchBootstrapPath -and -not $appProcess -and (Test-Path -LiteralPath $launchBootstrapPath -PathType Leaf)) {
        Remove-Item -LiteralPath $launchBootstrapPath -Force -ErrorAction SilentlyContinue
    }
}
