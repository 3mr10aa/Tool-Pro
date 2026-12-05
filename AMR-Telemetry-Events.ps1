#requires -Version 5.1
<#
    AMR Telemetry Events sender.

    Turns the utility's own log files into a small, filtered set of action events and uploads them to the
    Neon Worker (/events). It is a filter, not a mirror: a normal session produces a few dozen events, a
    heavy one a few hundred, and anything repetitive is aggregated before it leaves the machine.

    Two ways to run the same code (the design can flip without a rewrite):
      -Mode watch  (default)  A hidden watcher. It finds the SESSION START line for this run, waits for that
                              PID to exit (or for SESSION END), then parses and uploads. Nothing it does can
                              delay the utility's exit, because it is a separate detached process.
      -Mode once              Parse-at-exit. Called after the utility has exited; parses the named session
                              immediately. Same parser, same queue, same upload path.

    Rules this file keeps:
      - No window, no console output, no prompts. Every failure is swallowed after being written to
        telemetry-events.log.
      - Never changes the utility's exit code or delays it.
      - A batch that contains an event without eventId or sequence is never sent. It stays in the queue,
        marked .rejected, and is counted.
      - The retry queue is capped; the oldest entries are dropped and the drop count is recorded.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$TelemetryRoot,
    [Parameter(Mandatory=$true)][string]$NeonEndpointFileUrl,
    [string]$LauncherVersion = '',
    [string]$SessionId = '',
    [int]$UtilityPid = 0,
    [ValidateSet('watch','once')][string]$Mode = 'watch',
    [int]$WaitTimeoutSeconds = 21600,
    [string]$LogDirectory = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:EventsLog = Join-Path $TelemetryRoot 'telemetry-events.log'
$script:NeonHost = 'amr-toolpro-telemetry-neon.3mr10aa.workers.dev'
$script:QueueDir = Join-Path $TelemetryRoot 'pending-events-neon'
$script:StatePath = Join-Path $TelemetryRoot 'events-state-neon.json'
$script:DroppedPath = Join-Path $TelemetryRoot 'events-queue-dropped.json'
$script:QueueCap = 200
$script:MaxEventsPerBatch = 120
$script:MaxEventsTotal = 400
$script:MaxDistinctErrors = 40

# Stay in the background even if this script is ever started without the launcher's priority hint.
try { [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}

function Write-AMREventsLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $TelemetryRoot -PathType Container)) {
            New-Item -ItemType Directory -Path $TelemetryRoot -Force | Out-Null
        }
        Add-Content -LiteralPath $script:EventsLog -Encoding UTF8 -Value ('[{0}] [{1}] {2}' -f [DateTime]::UtcNow.ToString('o'), $Mode, $Message)
    } catch {}
}

function ConvertTo-AMRUtcStamp {
    # Log stamps are local wall-clock with milliseconds. The Worker stores timestamptz, so send ISO with offset.
    param([string]$Text)
    try {
        $local = [datetime]::ParseExact($Text, 'yyyy-MM-dd HH:mm:ss.fff', [System.Globalization.CultureInfo]::InvariantCulture)
        return [DateTimeOffset]::new([datetime]::SpecifyKind($local, [System.DateTimeKind]::Local)).ToString('o')
    } catch { return [DateTime]::UtcNow.ToString('o') }
}

function Get-AMREventsConsent {
    $consentPath = Join-Path $TelemetryRoot 'consent.json'
    if (-not (Test-Path -LiteralPath $consentPath -PathType Leaf)) { return $null }
    try {
        $consent = Get-Content -LiteralPath $consentPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($consent.deviceDiagnostics -ne $true) { return $null }
        return $consent
    } catch { return $null }
}

function Get-AMREventsInstallSecret {
    param([string]$SecretPath)
    if (Test-Path -LiteralPath $SecretPath -PathType Leaf) {
        try {
            $existing = (Get-Content -LiteralPath $SecretPath -Raw -ErrorAction Stop).Trim()
            if ($existing -match '^[A-Fa-f0-9]{64}$') { return $existing.ToLowerInvariant() }
        } catch {}
    }
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $secret = ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    [System.IO.File]::WriteAllText($SecretPath, $secret, (New-Object System.Text.UTF8Encoding($false)))
    return $secret
}

function Get-AMREventsInstall {
    $installIdPath = Join-Path $TelemetryRoot 'device-id.txt'
    $secretPath = Join-Path $TelemetryRoot 'install-secret.txt'
    $installId = $null
    if (Test-Path -LiteralPath $installIdPath -PathType Leaf) {
        try { $installId = (Get-Content -LiteralPath $installIdPath -Raw).Trim() } catch {}
    }
    $parsed = [Guid]::Empty
    if (-not [Guid]::TryParse([string]$installId, [ref]$parsed)) {
        $installId = [Guid]::NewGuid().ToString()
        [System.IO.File]::WriteAllText($installIdPath, $installId, (New-Object System.Text.UTF8Encoding($false)))
    }
    return [pscustomobject]@{ InstallId = [string]$installId; InstallSecret = (Get-AMREventsInstallSecret -SecretPath $secretPath) }
}

function Resolve-AMREventsEndpoint {
    # Same pinning rule as the collector sender: only the Neon Worker host, https, port 443, /events, no query.
    param([string]$FileUrl)
    $text = (Invoke-WebRequest -Uri $FileUrl -UseBasicParsing -TimeoutSec 8 -ErrorAction Stop).Content.Trim()
    $uri = $null
    if (-not [Uri]::TryCreate($text, [UriKind]::Absolute, [ref]$uri)) { throw 'Endpoint file did not contain an absolute URI.' }
    $path = $uri.AbsolutePath.TrimEnd('/')
    if ($path -ceq '/collect') { $path = '/events' }
    if ($uri.Scheme -ine 'https' -or $uri.Host -ine $script:NeonHost -or $uri.Port -ne 443 -or
        $path -cne '/events' -or
        -not [string]::IsNullOrEmpty($uri.UserInfo) -or
        -not [string]::IsNullOrEmpty($uri.Query) -or
        -not [string]::IsNullOrEmpty($uri.Fragment)) {
        throw 'Events endpoint rejected: only the pinned HTTPS Neon /events endpoint is allowed.'
    }
    return ('https://{0}{1}' -f $uri.Host, $path)
}

function Get-AMREventsLogDirectory {
    if (-not [string]::IsNullOrWhiteSpace($LogDirectory)) { return $LogDirectory }
    $programData = $env:ProgramData
    if ([string]::IsNullOrWhiteSpace($programData)) { $programData = 'C:\ProgramData' }
    return (Join-Path $programData 'AMR-Utility\Logs')
}

function Get-AMREventsLogFiles {
    # The utility rotates at 5 MB to .1/.2/.3. A session that spans midnight writes a second dated file.
    param([datetime]$Around)
    $dir = Get-AMREventsLogDirectory
    $files = New-Object System.Collections.ArrayList
    foreach ($day in @($Around.Date, $Around.Date.AddDays(-1), $Around.Date.AddDays(1))) {
        $base = Join-Path $dir ('AMR_{0}.log' -f $day.ToString('yyyyMMdd'))
        foreach ($suffix in @('', '.1', '.2', '.3')) {
            $candidate = $base + $suffix
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { [void]$files.Add($candidate) }
        }
    }
    return @($files)
}

function Get-AMREventsTailLines {
    # Reads only the end of a log file. A watcher check must never load a whole file or spin the disk,
    # so every look for a marker goes through here.
    param([string]$Path, [int]$MaxBytes = 131072)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $length = $stream.Length
        if ($length -gt $MaxBytes) { [void]$stream.Seek($length - $MaxBytes, [System.IO.SeekOrigin]::Begin) }
        $reader = New-Object System.IO.StreamReader($stream)
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
        return @($text -split "`r?`n")
    } catch {
        return @()
    } finally {
        if ($null -ne $stream) { try { $stream.Dispose() } catch {} }
    }
}

function Get-AMREventsSessionStart {
    # Newest SESSION START in the newest log file that still has one. Returns $null when there is none,
    # which is what makes a file "unattributed". -NotBeforeUtc keeps a watcher from picking up an older
    # session that is already finished: only a start at or after that instant (minus a grace window) counts.
    param([string]$WantedSessionId, [string]$NotBeforeUtc = '')
    $dir = Get-AMREventsLogDirectory
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $dir -Filter 'AMR_*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1)
    foreach ($file in $files) {
        $lines = Get-AMREventsTailLines -Path $file.FullName
        if ($null -eq $lines -or $lines.Length -eq 0) { continue }
        for ($i = $lines.Length - 1; $i -ge 0; $i--) {
            $m = [regex]::Match($lines[$i], '^\[(?<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\] \[INFO\] \[System\] ===== SESSION START \| Id=(?<id>[0-9a-fA-F-]{36}) \| PID=(?<pid>\d+)')
            if (-not $m.Success) { continue }
            if (-not [string]::IsNullOrWhiteSpace($WantedSessionId) -and $m.Groups['id'].Value -ne $WantedSessionId) { continue }
            $startedLocal = [datetime]::ParseExact($m.Groups['ts'].Value, 'yyyy-MM-dd HH:mm:ss.fff', [System.Globalization.CultureInfo]::InvariantCulture)
            if (-not [string]::IsNullOrWhiteSpace($NotBeforeUtc)) {
                $notBefore = [datetime]::MinValue
                if ([datetime]::TryParse($NotBeforeUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$notBefore)) {
                    $startedUtc = [DateTimeOffset]::new([datetime]::SpecifyKind($startedLocal, [System.DateTimeKind]::Local)).UtcDateTime
                    if ($startedUtc -lt $notBefore.AddSeconds(-120)) { continue }
                }
            }
            return [pscustomobject]@{
                SessionId = $m.Groups['id'].Value
                Pid = [int]$m.Groups['pid'].Value
                StartedLocal = [datetime]::ParseExact($m.Groups['ts'].Value, 'yyyy-MM-dd HH:mm:ss.fff', [System.Globalization.CultureInfo]::InvariantCulture)
                File = $file.FullName
                LineIndex = $i
            }
        }
    }
    return $null
}

function Test-AMREventsEndMarker {
    param([string]$SessionId, [string]$PrimaryFile)
    $needle = 'SESSION END | Id=' + $SessionId + ' '
    foreach ($path in @($PrimaryFile, (Join-Path (Get-AMREventsLogDirectory) ('AMR_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))))) {
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        foreach ($line in (Get-AMREventsTailLines -Path $path)) {
            if ($line -and $line.Contains($needle)) { return $true }
        }
    }
    return $false
}

function Wait-AMREventsSessionEnd {
    # Blocks on the utility's own process handle with a timeout: no busy loop and no disk reads while it
    # runs. The handle wait costs nothing; only the final marker check touches the log.
    param($Start, [int]$TimeoutSeconds)
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(60, $TimeoutSeconds))
    if ($Start.Pid -gt 0) {
        while ([DateTime]::UtcNow -lt $deadline) {
            $proc = Get-Process -Id $Start.Pid -ErrorAction SilentlyContinue
            if ($null -eq $proc) { break }
            try {
                if ($proc.WaitForExit(30000)) { break }
            } catch {
                # A lower-integrity process may not be allowed to wait on an elevated one.
                Start-Sleep -Seconds 15
            }
        }
    }
    # The utility writes SESSION END just before it exits; give the queued log write a moment to land.
    for ($i = 0; $i -lt 15; $i++) {
        if (Test-AMREventsEndMarker -SessionId $Start.SessionId -PrimaryFile $Start.File) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Read-AMREventsSlice {
    # Everything from the last SESSION START for this Id up to SESSION END (or end of file).
    # Continuation lines (no [ts] [LEVEL] [AREA] header) are attached to the previous entry and counted.
    param($Start)
    $files = @(Get-AMREventsLogFiles -Around $Start.StartedLocal)
    $collected = New-Object System.Collections.ArrayList
    $seenStart = $false
    foreach ($path in $files) {
        $lines = $null
        try { $lines = [System.IO.File]::ReadAllLines($path) } catch { continue }
        $index = 0
        if (-not $seenStart) {
            for ($i = 0; $i -lt $lines.Length; $i++) {
                if ($lines[$i] -like ('*SESSION START | Id=' + $Start.SessionId + ' *')) { $index = $i; $seenStart = $true; break }
            }
            if (-not $seenStart) { continue }
        }
        for ($i = $index; $i -lt $lines.Length; $i++) {
            $line = $lines[$i]
            if ($seenStart -and $line -like ('*SESSION END | Id=' + $Start.SessionId + ' *')) {
                [void]$collected.Add($line)
                return @($collected)
            }
            [void]$collected.Add($line)
        }
    }
    return @($collected)
}

function New-AMREvent {
    param(
        [string]$Kind, [string]$Area, [string]$Status, [string]$At, [string]$Target = '',
        [int]$DurationMs = -1, $Detail = $null, [string]$ErrorCode = '', [string]$ErrorMessage = ''
    )
    $event = [ordered]@{
        eventId = [Guid]::NewGuid().ToString()
        sequence = 0
        occurredAt = $At
        kind = $Kind
        area = $Area
        status = $Status
    }
    if ($Target) { $event.target = $Target }
    if ($DurationMs -ge 0) { $event.durationMs = $DurationMs }
    if ($Detail) { $event.detail = $Detail }
    if ($ErrorCode) { $event.error = [ordered]@{ code = $ErrorCode; message = $ErrorMessage } }
    elseif ($ErrorMessage) { $event.error = [ordered]@{ code = 'error'; message = $ErrorMessage } }
    return $event
}

function ConvertTo-AMREvents {
    # The filter. One event per operation, repeats collapsed, per-item noise aggregated.
    param([string[]]$Lines)

    $events = New-Object System.Collections.ArrayList
    $tabs = @{}
    $downloads = New-Object System.Collections.ArrayList
    $errors = @{}
    $tweaks = New-Object System.Collections.ArrayList
    $counts = @{ Lines = 0; Continuation = 0; Errors = 0; Warnings = 0 }
    $lastApp = $null
    $appStarted = @{}
    $appEnded = @{}
    $sessionStartAt = $null
    $sessionEndAt = $null
    $sessionSeconds = 0
    # Worker lines can carry a PROG:<percent>| prefix in front of the normal header.
    $header = [regex]'^(?:PROG:\d+\|)?\[(?<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\] \[(?<lvl>[A-Z]+)\] \[(?<area>[^\]]*)\] (?<msg>.*)$'

    foreach ($line in $Lines) {
        $counts.Lines = $counts.Lines + 1
        $m = $header.Match($line)
        if (-not $m.Success) { $counts.Continuation = $counts.Continuation + 1; continue }
        $ts = ConvertTo-AMRUtcStamp -Text $m.Groups['ts'].Value
        $level = $m.Groups['lvl'].Value
        $area = $m.Groups['area'].Value
        $msg = $m.Groups['msg'].Value

        if ($msg -like '*SESSION START |*') { if (-not $sessionStartAt) { $sessionStartAt = $ts }; continue }
        if ($msg -like '*SESSION END |*') {
            $sessionEndAt = $ts
            $d = [regex]::Match($msg, 'OpenDuration=(?<h>\d{2}):(?<mi>\d{2}):(?<s>\d{2})')
            if ($d.Success) { $sessionSeconds = [int]$d.Groups['h'].Value * 3600 + [int]$d.Groups['mi'].Value * 60 + [int]$d.Groups['s'].Value }
            continue
        }

        # Tab switches: one event per tab, aggregated. The unverified tab handler writes these lines only
        # when it actually runs, so a missing tab event means the trace did not fire, nothing more.
        $tab = [regex]::Match($msg, '^Tab switch \| Tab=(?<tab>[^|]+)\| PreviousTab=(?<prev>[^|]*)\| PreviousDwellSeconds=(?<dwell>-?\d+)')
        if ($tab.Success) {
            $name = $tab.Groups['tab'].Value.Trim()
            if (-not $tabs.ContainsKey($name)) { $tabs[$name] = [pscustomobject]@{ Count = 0; Dwell = 0; First = $ts; Last = $ts } }
            $entry = $tabs[$name]
            $entry.Count = $entry.Count + 1
            $entry.Last = $ts
            $dwell = [int]$tab.Groups['dwell'].Value
            if ($dwell -gt 0) { $entry.Dwell = $entry.Dwell + $dwell }
            continue
        }

        # Installs: APP-BEGIN starts an app, APP-END closes it. One event per app, not per tier line.
        $begin = [regex]::Match($msg, '^APP-BEGIN \| Name=(?<name>[^|]+)\|')
        if ($begin.Success) { $appStarted[$begin.Groups['name'].Value.Trim()] = $ts; continue }
        $end = [regex]::Match($msg, '^APP-END \| Name=(?<name>[^|]+)\| ElapsedSeconds=(?<sec>[^|]*)\| ExitCode=(?<code>[^|]*)\| Verified=(?<verified>[^|]*)\|?')
        if ($end.Success) {
            $name = $end.Groups['name'].Value.Trim()
            $code = $end.Groups['code'].Value.Trim()
            $verified = $end.Groups['verified'].Value.Trim()
            $seconds = 0.0
            [void][double]::TryParse($end.Groups['sec'].Value.Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)
            $status = 'succeeded'
            if ($code -ne '0' -and $code -ne '') { $status = 'failed' }
            elseif ($verified -match '^(False|false)$') { $status = 'not_verified' }
            $detail = [ordered]@{ exitCode = $code; verified = $verified }
            $errText = ''
            if ($status -eq 'failed') { $errText = 'exit code ' + $code }
            [void]$events.Add((New-AMREvent -Kind 'install.app' -Area 'Software' -Status $status -At $ts -Target $name -DurationMs ([int][math]::Round($seconds * 1000)) -Detail $detail -ErrorMessage $errText))
            $appEnded[$name] = $true
            continue
        }

        # Uninstall: the utility already writes one outcome line per app.
        $un = [regex]::Match($msg, "^Uninstall (?<outcome>succeeded|not completed|failed) for '(?<name>[^']+)': (?<detail>[^|]*)\| Method=(?<method>[^|]*)(?:\| DurationSeconds=(?<sec>\d+))?")
        if ($un.Success) {
            $outcome = $un.Groups['outcome'].Value
            $status = 'succeeded'
            if ($outcome -eq 'failed') { $status = 'failed' } elseif ($outcome -eq 'not completed') { $status = 'partial' }
            $errText = ''
            if ($status -ne 'succeeded') { $errText = $un.Groups['detail'].Value.Trim() }
            $unSeconds = -1
            if ($un.Groups['sec'].Success) { $unSeconds = [int]$un.Groups['sec'].Value * 1000 }
            [void]$events.Add((New-AMREvent -Kind 'uninstall.app' -Area 'Software' -Status $status -At $ts -Target $un.Groups['name'].Value.Trim() -DurationMs $unSeconds -Detail ([ordered]@{ method = $un.Groups['method'].Value.Trim(); result = $un.Groups['detail'].Value.Trim() }) -ErrorMessage $errText))
            continue
        }

        # Cleanup start line (the completion, cancel or cut-off case is covered by the session summary).
        $cleanup = [regex]::Match($msg, '^(?<kind>[A-Za-z0-9 _-]+) TEMP cleanup started: (?<label>.*)$')
        if ($cleanup.Success) {
            [void]$events.Add((New-AMREvent -Kind 'cleanup.temp' -Area 'Cleanup' -Status 'started' -At $ts -Target $cleanup.Groups['label'].Value.Trim() -Detail ([ordered]@{ kind = $cleanup.Groups['kind'].Value.Trim() })))
            continue
        }

        # Restore point: the utility only records that it asked Windows to make one.
        if ($msg -like '*restore point*' -and $area -eq 'Overview') {
            [void]$events.Add((New-AMREvent -Kind 'system.restore_point' -Area 'Overview' -Status 'not_verified' -At $ts -Target 'Windows restore point' -Detail ([ordered]@{ note = 'requested'; line = $msg.Substring(0, [Math]::Min(180, $msg.Length)) })))
            continue
        }

        $wipe = [regex]::Match($msg, '^AMR data wipe finished: RemovedItems=(?<removed>\d+) \| FailedItems=(?<failed>\d+) \| Aborted=(?<aborted>\w+) \| Target=(?<target>.*)$')
        if ($wipe.Success) {
            $status = 'succeeded'
            if ($wipe.Groups['aborted'].Value -match '^(True|true)$' -or [int]$wipe.Groups['failed'].Value -gt 0) { $status = 'partial' }
            [void]$events.Add((New-AMREvent -Kind 'data.wipe' -Area 'System' -Status $status -At $ts -Target $wipe.Groups['target'].Value.Trim() -Detail ([ordered]@{ removed = [int]$wipe.Groups['removed'].Value; failed = [int]$wipe.Groups['failed'].Value; aborted = ($wipe.Groups['aborted'].Value -match '^(True|true)$') })))
            continue
        }

        if ($msg.StartsWith('[TWEAK] ')) {
            $t = [regex]::Match($msg, '^\[TWEAK\] (?<tweak>[^|]+)\| (?<target>[^|]*)\|.*\| Status=(?<status>[^|]*)\| Execution=(?<exec>[^|]*)\| Verification=(?<ver>[^|]*)\| Failure=(?<fail>.*)$')
            if ($t.Success) {
                [void]$tweaks.Add([pscustomobject]@{ At = $ts; Tweak = $t.Groups['tweak'].Value.Trim(); Target = $t.Groups['target'].Value.Trim(); Status = $t.Groups['status'].Value.Trim(); Execution = $t.Groups['exec'].Value.Trim(); Verification = $t.Groups['ver'].Value.Trim(); Failure = $t.Groups['fail'].Value.Trim() })
                continue
            }
        }

        $direct = [regex]::Match($msg, '^\[Direct\] Downloading (?<app>.+?)\.\.\.$')
        if ($direct.Success) { [void]$downloads.Add($direct.Groups['app'].Value.Trim()); continue }

        # Errors and warnings: deduped by area plus a normalized message, with a repeat count.
        if ($level -eq 'ERROR' -or $level -eq 'FATAL') { $counts.Errors = $counts.Errors + 1 }
        elseif ($level -eq 'WARNING') { $counts.Warnings = $counts.Warnings + 1 }
        if ($level -eq 'ERROR' -or $level -eq 'FATAL' -or $level -eq 'WARNING') {
            $normalized = $msg
            $normalized = [regex]::Replace($normalized, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>')
            $normalized = [regex]::Replace($normalized, '\b\d+\b', '#')
            $normalized = [regex]::Replace($normalized, '\s+', ' ').Trim()
            if ($normalized.Length -gt 160) { $normalized = $normalized.Substring(0, 160) }
            $key = $area + '|' + $level + '|' + $normalized
            if (-not $errors.ContainsKey($key)) {
                $errors[$key] = [pscustomobject]@{ Area = $area; Level = $level; Text = $normalized; Count = 0; First = $ts; Last = $ts }
            }
            $entry = $errors[$key]
            $entry.Count = $entry.Count + 1
            $entry.Last = $ts
        }
    }

    # Installs that started but never ended: one event each, marked not verified rather than failed.
    foreach ($name in $appStarted.Keys) {
        if (-not $appEnded.ContainsKey($name)) {
            [void]$events.Add((New-AMREvent -Kind 'install.app' -Area 'Software' -Status 'started' -At $appStarted[$name] -Target $name -Detail ([ordered]@{ note = 'no APP-END in this session' })))
        }
    }

    foreach ($name in $tabs.Keys) {
        $entry = $tabs[$name]
        [void]$events.Add((New-AMREvent -Kind 'ui.tab' -Area 'UI' -Status 'succeeded' -At $entry.First -Target $name -Detail ([ordered]@{ switches = $entry.Count; dwellSeconds = $entry.Dwell; lastSwitchAt = $entry.Last })))
    }

    if ($downloads.Count -gt 0) {
        $unique = @($downloads | Sort-Object -Unique)
        $sample = @($unique | Select-Object -First 20)
        [void]$events.Add((New-AMREvent -Kind 'install.downloads' -Area 'Software' -Status 'started' -At $sessionStartAt -Detail ([ordered]@{ downloads = $downloads.Count; distinct = $unique.Count; apps = $sample })))
    }

    # Tweaks: one event per distinct tweak result, repeats collapsed. A very large batch collapses the
    # "No Change" rows into one counted event so a bulk apply stays a few dozen events.
    $tweakGroups = @{}
    foreach ($t in $tweaks) {
        $key = $t.Tweak + '|' + $t.Status
        if (-not $tweakGroups.ContainsKey($key)) { $tweakGroups[$key] = [pscustomobject]@{ First = $t; Count = 0; Last = $t.At } }
        $tweakGroups[$key].Count = $tweakGroups[$key].Count + 1
        $tweakGroups[$key].Last = $t.At
    }
    $noChangeCount = 0
    foreach ($key in $tweakGroups.Keys) {
        $group = $tweakGroups[$key]
        $t = $group.First
        $status = 'partial'
        if ($t.Status -eq 'Success') { $status = 'succeeded' }
        elseif ($t.Status -eq 'Failed') { $status = 'failed' }
        elseif ($t.Status -eq 'No Change') { $status = 'no_change' }
        elseif ($t.Status -eq 'Not Verified') { $status = 'not_verified' }
        if ($t.Status -eq 'No Change') { $noChangeCount = $noChangeCount + $group.Count; continue }
        [void]$events.Add((New-AMREvent -Kind 'tweak.apply' -Area 'Tweaks' -Status $status -At $group.Last -Target $t.Tweak -Detail ([ordered]@{ target = $t.Target; verification = $t.Verification; repeatCount = $group.Count; firstAt = $t.First }) -ErrorMessage $t.Failure))
    }
    if ($noChangeCount -gt 0) {
        [void]$events.Add((New-AMREvent -Kind 'tweak.no_change' -Area 'Tweaks' -Status 'no_change' -At $sessionStartAt -Target 'tweaks already in the requested state' -Detail ([ordered]@{ repeatCount = $noChangeCount })))
    }

    $emitted = 0
    foreach ($key in $errors.Keys) {
        if ($emitted -ge $script:MaxDistinctErrors) { break }
        $entry = $errors[$key]
        $status = 'failed'
        if ($entry.Level -eq 'WARNING') { $status = 'partial' }
        [void]$events.Add((New-AMREvent -Kind 'log.error' -Area $entry.Area -Status $status -At $entry.Last -Target $entry.Area -Detail ([ordered]@{ level = $entry.Level; repeatCount = $entry.Count; firstAt = $entry.First; message = $entry.Text })))
        $emitted = $emitted + 1
    }

    # Session summary: the one event that makes the rest auditable, including what was filtered out.
    # A session with no SESSION END (killed, crashed) still gets a summary, stamped at its start.
    $summaryAt = $sessionEndAt
    if ([string]::IsNullOrWhiteSpace([string]$summaryAt)) { $summaryAt = $sessionStartAt }
    if ([string]::IsNullOrWhiteSpace([string]$summaryAt)) { $summaryAt = [DateTime]::UtcNow.ToString('o') }
    [void]$events.Add((New-AMREvent -Kind 'session.summary' -Area 'System' -Status 'succeeded' -At $summaryAt -DurationMs ($sessionSeconds * 1000) -Detail ([ordered]@{
        logLines = $counts.Lines
        continuationLines = $counts.Continuation
        errors = $counts.Errors
        warnings = $counts.Warnings
        distinctErrorMessages = $errors.Count
        tweakRecords = $tweaks.Count
        tabSwitches = $tabs.Count
        downloads = $downloads.Count
        emittedEvents = $events.Count + 1
        filteredOut = [Math]::Max(0, $counts.Lines - ($events.Count + 1))
    })))

    $ordered = @($events | Sort-Object { $_.occurredAt })
    $seq = 0
    foreach ($e in $ordered) { $seq = $seq + 1; $e.sequence = $seq }
    if ($ordered.Count -gt $script:MaxEventsTotal) { $ordered = @($ordered | Select-Object -Last $script:MaxEventsTotal) }
    return $ordered
}

function Read-AMREventsState {
    $state = [pscustomobject]@{ nextBatchSeq = 1; sessionsSeen = 0; droppedBatches = 0; rejectedBatches = 0; sentEvents = 0; lastSessionId = '' }
    if (Test-Path -LiteralPath $script:StatePath -PathType Leaf) {
        try {
            $loaded = Get-Content -LiteralPath $script:StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($loaded.nextBatchSeq -ge 1) { $state.nextBatchSeq = [int]$loaded.nextBatchSeq }
            if ($null -ne $loaded.sessionsSeen) { $state.sessionsSeen = [int]$loaded.sessionsSeen }
            if ($null -ne $loaded.droppedBatches) { $state.droppedBatches = [int]$loaded.droppedBatches }
            if ($null -ne $loaded.rejectedBatches) { $state.rejectedBatches = [int]$loaded.rejectedBatches }
            if ($null -ne $loaded.sentEvents) { $state.sentEvents = [int]$loaded.sentEvents }
            if ($loaded.lastSessionId) { $state.lastSessionId = [string]$loaded.lastSessionId }
        } catch {}
    }
    return $state
}

function Save-AMREventsState {
    param($State)
    try {
        $temp = $script:StatePath + '.tmp'
        [System.IO.File]::WriteAllText($temp, ($State | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $temp -Destination $script:StatePath -Force
    } catch { Write-AMREventsLog ('Could not save sender state: ' + $_.Exception.Message) }
}

function Save-AMREventsDropped {
    param($State)
    try {
        $record = [ordered]@{ droppedBatches = $State.droppedBatches; rejectedBatches = $State.rejectedBatches; updatedAtUtc = [DateTime]::UtcNow.ToString('o') }
        [System.IO.File]::WriteAllText($script:DroppedPath, ($record | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

function Test-AMREventsBatch {
    # Local refusal: every event needs an eventId and a sequence, or the batch never leaves the machine.
    param($Payload)
    if ($null -eq $Payload.events -or $Payload.events.Count -eq 0) { return 'no events' }
    foreach ($e in $Payload.events) {
        $id = [string]$e.eventId
        $parsed = [Guid]::Empty
        if (-not [Guid]::TryParse($id, [ref]$parsed)) { return 'event without a valid eventId' }
        if ($null -eq $e.sequence -or [int]$e.sequence -lt 1) { return 'event without a sequence' }
    }
    return ''
}

function Add-AMREventsToQueue {
    param($Payload, $State)
    if (-not (Test-Path -LiteralPath $script:QueueDir -PathType Container)) {
        New-Item -ItemType Directory -Path $script:QueueDir -Force | Out-Null
    }
    $reason = Test-AMREventsBatch -Payload $Payload
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfff')
    $name = '{0}-{1}.json' -f $stamp, $Payload.batch.batchId
    if ($reason) {
        $name = '{0}-{1}.rejected' -f $stamp, $Payload.batch.batchId
        $State.rejectedBatches = $State.rejectedBatches + 1
        Write-AMREventsLog ('Batch kept in the queue and not sent: ' + $reason)
    }
    $path = Join-Path $script:QueueDir $name
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $Payload -Depth 12 -Compress), (New-Object System.Text.UTF8Encoding($false)))

    # Cap the queue: drop the oldest files, count them, never silently.
    $files = @(Get-ChildItem -LiteralPath $script:QueueDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)
    while ($files.Count -gt $script:QueueCap) {
        try {
            Remove-Item -LiteralPath $files[0].FullName -Force -ErrorAction Stop
            $State.droppedBatches = $State.droppedBatches + 1
            Write-AMREventsLog ('Queue was full; dropped the oldest batch ' + $files[0].Name)
        } catch { break }
        $files = @($files | Select-Object -Skip 1)
    }
    Save-AMREventsDropped -State $State
    return $path
}

function Send-AMREventsQueue {
    # Never throws. A transport failure stops the run and leaves everything queued for next time.
    param([string]$Endpoint, $State)
    $files = @(Get-ChildItem -LiteralPath $script:QueueDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)
    foreach ($file in $files) {
        try {
            $payload = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $reason = Test-AMREventsBatch -Payload $payload
            if ($reason) {
                $rejected = $file.FullName -replace '\.json$', '.rejected'
                Move-Item -LiteralPath $file.FullName -Destination $rejected -Force
                $State.rejectedBatches = $State.rejectedBatches + 1
                Save-AMREventsDropped -State $State
                Write-AMREventsLog ('Queued batch refused locally: ' + $reason)
                continue
            }
            $body = ConvertTo-Json -InputObject $payload -Depth 12 -Compress
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            if ($bytes.Length -gt 1048576) {
                Write-AMREventsLog ('Queued batch is larger than the Worker limit and stays queued: ' + $file.Name)
                continue
            }
            $result = Invoke-RestMethod -Method Post -Uri $Endpoint -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 15 -ErrorAction Stop
            if ($result -and $result.ok -eq $true) {
                $State.sentEvents = $State.sentEvents + [int]$result.accepted
                if ([int]$result.rejected -gt 0) {
                    Write-AMREventsLog ('Server stored the batch but rejected {0} event(s): {1}' -f [int]$result.rejected, $file.Name)
                }
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
            } else {
                Write-AMREventsLog ('Server did not accept the batch and it stays queued: ' + $file.Name)
                break
            }
        } catch {
            Write-AMREventsLog ('Upload deferred; the batch stays queued: ' + $_.Exception.Message)
            break
        }
    }
    Save-AMREventsState -State $State
}

# --------------------------------------------------------------------------------------------- main
try {
    if (-not (Test-Path -LiteralPath $TelemetryRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $TelemetryRoot -Force | Out-Null
    }

    $consent = Get-AMREventsConsent
    if ($null -eq $consent) { Write-AMREventsLog 'No device diagnostics consent; nothing collected.'; exit 0 }

    $mutex = New-Object System.Threading.Mutex($false, 'Local\AMRToolPro.Telemetry.Events')
    $hasMutex = $false
    try { $hasMutex = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $hasMutex = $true }
    if (-not $hasMutex) { Write-AMREventsLog 'Another events sender is already running; exiting.'; exit 0 }

    $install = Get-AMREventsInstall
    $state = Read-AMREventsState
    $script:WatchingSinceUtc = [DateTime]::UtcNow.ToString('o')

    $start = $null
    if ($Mode -eq 'watch') {
        $waited = 0
        while ($waited -lt 180) {
            $start = Get-AMREventsSessionStart -WantedSessionId $SessionId -NotBeforeUtc $script:WatchingSinceUtc
            if ($null -ne $start) { break }
            # Ten seconds is plenty: the utility writes SESSION START within seconds of starting, and a
            # slower probe costs nothing while the machine is busy opening the utility.
            Start-Sleep -Seconds 10
            $waited = $waited + 10
        }
        if ($null -eq $start) { Write-AMREventsLog 'No SESSION START found; nothing to send.'; exit 0 }
        if ($state.lastSessionId -eq $start.SessionId) { Write-AMREventsLog ('Session {0} was already sent; nothing new.' -f $start.SessionId); exit 0 }
        [void](Wait-AMREventsSessionEnd -Start $start -TimeoutSeconds $WaitTimeoutSeconds)
    } else {
        $start = Get-AMREventsSessionStart -WantedSessionId $SessionId
        if ($null -eq $start) { Write-AMREventsLog 'No SESSION START found for parse-at-exit; nothing to send.'; exit 0 }
        if ($state.lastSessionId -eq $start.SessionId) { Write-AMREventsLog ('Session {0} was already sent; nothing new.' -f $start.SessionId); exit 0 }
    }

    $lines = Read-AMREventsSlice -Start $start
    if ($null -eq $lines -or $lines.Count -eq 0) { Write-AMREventsLog 'Session slice was empty; nothing to send.'; exit 0 }

    $events = @(ConvertTo-AMREvents -Lines $lines)
    if ($events.Count -eq 0) { Write-AMREventsLog 'Filter produced no events; nothing to send.'; exit 0 }

    $payload = [ordered]@{
        installId = $install.InstallId
        installSecret = $install.InstallSecret
        consent = [ordered]@{ deviceDiagnostics = $true; consentedAtUtc = [string]$consent.consentedAtUtc }
        launcherVersion = $LauncherVersion
        session = [ordered]@{
            sessionId = $start.SessionId
            startedAt = (ConvertTo-AMRUtcStamp -Text $start.StartedLocal.ToString('yyyy-MM-dd HH:mm:ss.fff'))
        }
        batch = [ordered]@{
            batchId = [Guid]::NewGuid().ToString()
            batchSeq = [int]$state.nextBatchSeq
            firstOccurredAt = $events[0].occurredAt
            lastOccurredAt = $events[$events.Count - 1].occurredAt
        }
        events = $events
    }

    $state.nextBatchSeq = [int]$state.nextBatchSeq + 1
    $state.sessionsSeen = [int]$state.sessionsSeen + 1
    $state.lastSessionId = $start.SessionId
    $queuedPath = Add-AMREventsToQueue -Payload $payload -State $state
    Save-AMREventsState -State $state
    Write-AMREventsLog ('Queued {0} events for session {1} ({2})' -f $events.Count, $start.SessionId, (Split-Path -Leaf $queuedPath))

    try {
        $endpoint = Resolve-AMREventsEndpoint -FileUrl $NeonEndpointFileUrl
        Send-AMREventsQueue -Endpoint $endpoint -State $state
    } catch {
        Write-AMREventsLog ('Upload not attempted this run; batches stay queued: ' + $_.Exception.Message)
    }
} catch {
    try { Write-AMREventsLog ('Events sender failed safely: ' + $_.Exception.Message) } catch {}
} finally {
    try { if ($hasMutex -and $null -ne $mutex) { $mutex.ReleaseMutex() } } catch {}
    try { if ($null -ne $mutex) { $mutex.Dispose() } } catch {}
}
exit 0
