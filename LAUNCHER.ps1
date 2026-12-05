#requires -Version 5.1
# AMR Tool-Pro | Premium animated bootstrap launcher | Parallel runtime + icon handoff
# Windows PowerShell 5.1 | Public command: irm <raw-launcher-url> | iex

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Measures the open path only. Every stage logs "TIMING | <stage> | +<ms>" to the launcher log, so the
# startup cost can be read from numbers instead of estimated.
$script:AMRLaunchClock = [System.Diagnostics.Stopwatch]::StartNew()
$repoRaw = 'https://raw.githubusercontent.com/3mr10aa/Tool-Pro/main'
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
    $workerUrl = $repoRaw + '/AMR-Telemetry-Worker.ps1'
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
    $eventsUrl = $repoRaw + '/AMR-Telemetry-Events.ps1'
    # Pin the exact GitHub blob published on main. This is the Git object SHA-1, not a file SHA-1/SHA-256.
    $eventsGitBlobSha1 = '1aa6a43644e3e114d2bb6ab8fe69ce3edc31f8f3'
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
    if ($script:LauncherForm -and -not $script:LauncherForm.IsDisposed) { $script:LauncherForm.Invalidate($true); $script:LauncherForm.Update() }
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
                $closePath = Get-AMRRoundedPath -X $script:AMRCloseButton.Left -Y $script:AMRCloseButton.Top -W $script:AMRCloseButton.Width -H $script:AMRCloseButton.Height -R 6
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

    # Real AMR program icon embedded for first-pixel display; the later icon from the verified app source replaces it.
    try {
        $embeddedIconBase64 = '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'
        $embeddedIconPng = [Convert]::FromBase64String($embeddedIconBase64)
        $embeddedImageStream = New-Object System.IO.MemoryStream(,$embeddedIconPng)
        try {
            $embeddedImage = [System.Drawing.Image]::FromStream($embeddedImageStream)
            try { $script:AMRIconBitmap = New-Object System.Drawing.Bitmap($embeddedImage) } finally { $embeddedImage.Dispose() }
            try { $captionIcon.Invalidate() } catch {}
        } finally { $embeddedImageStream.Dispose() }
        $embeddedIco = New-Object byte[] (22 + $embeddedIconPng.Length)
        $embeddedIco[2] = 1; $embeddedIco[4] = 1
        $embeddedIco[6] = 64; $embeddedIco[7] = 64
        $embeddedIco[10] = 1; $embeddedIco[12] = 32
        [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]$embeddedIconPng.Length), 0, $embeddedIco, 14, 4)
        [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]22), 0, $embeddedIco, 18, 4)
        [Buffer]::BlockCopy($embeddedIconPng, 0, $embeddedIco, 22, $embeddedIconPng.Length)
        $embeddedIcoStream = New-Object System.IO.MemoryStream(,$embeddedIco)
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

        $destinationIcons = Join-Path $env:ProgramData 'AMR-Utility\Icons'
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
    $appArguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -File ' + $quotedAppPath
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
