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
        # Contract v2: every timestamp leaves the machine as UTC with a Z suffix, never a local offset.
        return [DateTimeOffset]::new([datetime]::SpecifyKind($local, [System.DateTimeKind]::Local)).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    } catch { return [DateTime]::UtcNow.ToString('o') }
}

function ConvertTo-AMRIsoTime {
    # ConvertFrom-Json on Windows PowerShell 5.1 turns an ISO string into a DateTime, and re-emitting it
    # gives the machine's local format ("12/05/2026 00:00:00"). Anything that leaves this script as a
    # timestamp goes back out as ISO 8601 UTC.
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) {
        $utc = $Value
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { $utc = [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $utc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    }
    return [string]$Value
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
    # Both senders read and write this one file. If the collector created it in the same instant, the
    # value on disk wins: read it back so the two can never end up holding different secrets.
    try {
        $written = (Get-Content -LiteralPath $SecretPath -Raw -ErrorAction Stop).Trim()
        if ($written -match '^[A-Fa-f0-9]{64}$') { return $written.ToLowerInvariant() }
    } catch {}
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
    # The utility moved its data root from "AMR-Utility" to "AMR Windows Utility" (ram61, 2026-12-07). Read the
    # folder that holds the newest log, so a machine that has not migrated yet, a machine that has both folders,
    # and a fresh install are each read correctly. With no log in either, the new root is the place to look.
    $current = Join-Path $programData 'AMR Windows Utility\Logs'
    $legacy = Join-Path $programData 'AMR-Utility\Logs'
    $best = $current
    $bestTime = [datetime]::MinValue
    foreach ($dir in @($current, $legacy)) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        $newest = Get-ChildItem -LiteralPath $dir -Filter 'AMR_*.log*' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if ($null -ne $newest -and $newest.LastWriteTimeUtc -gt $bestTime) { $bestTime = $newest.LastWriteTimeUtc; $best = $dir }
    }
    return $best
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

function ConvertTo-AMRDetailMap {
    # Log fields arrive as text. A count, an exit code or a flag must reach the database as a number or
    # a boolean, not as the string "0" or "False", or every later query has to cast it. Only known keys
    # are converted, so a name or a version that happens to be digits stays text.
    param($Detail)
    $numericKeys = @('exitCode','hresult','devices','drivers','outdated','errors','results','rows','deleted','failed',
                     'switches','dwellSeconds','repeatCount','logLines','continuationLines','distinctErrorMessages',
                     'tweakRecords','tabSwitches','downloads','distinct','filteredOut','emittedEvents','warnings')
    $booleanKeys = @('verified','rebootRequired','aborted','silent','success')
    $map = [ordered]@{}
    foreach ($key in $Detail.Keys) {
        $value = $Detail[$key]
        if ($value -is [string]) {
            $text = $value.Trim()
            if ($booleanKeys -contains $key -and ($text -eq 'True' -or $text -eq 'False')) {
                $map[$key] = [bool]($text -eq 'True')
                continue
            }
            if ($numericKeys -contains $key -and $text -match '^-?\d+$') {
                $map[$key] = [long]$text
                continue
            }
        }
        $map[$key] = $value
    }
    return $map
}

function New-AMREvent {
    param(
        [string]$Kind, [string]$Area, [string]$Status, [string]$At, [string]$Target = '',
        [int]$DurationMs = -1, $Detail = $null, [string]$ErrorCode = '', [string]$ErrorMessage = '',
        [string]$ActionId = '', [string]$ParentActionId = '', [long]$ItemCount = -1, [long]$SizeBytes = -1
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
    if ($ItemCount -ge 0) { $event.itemCount = $ItemCount }
    if ($SizeBytes -ge 0) { $event.sizeBytes = $SizeBytes }
    if ($ActionId) { $event.actionId = $ActionId }
    if ($ParentActionId) { $event.parentActionId = $ParentActionId }
    if ($Detail) { $event.detail = (ConvertTo-AMRDetailMap -Detail $Detail) }
    if ($ErrorCode) { $event.error = [ordered]@{ code = $ErrorCode; message = $ErrorMessage } }
    elseif ($ErrorMessage) { $event.error = [ordered]@{ code = 'error'; message = $ErrorMessage } }
    return $event
}

function ConvertTo-AMRFieldMap {
    # "Prefix | Key=value | Key=value" -> hashtable. Missing or malformed pairs are ignored, never thrown.
    param([string]$Message, [string]$Prefix)
    if ([string]::IsNullOrEmpty($Message) -or -not $Message.StartsWith($Prefix)) { return $null }
    $map = @{}
    foreach ($part in ($Message.Substring($Prefix.Length) -split '\|')) {
        $p = $part.Trim()
        if (-not $p) { continue }
        $i = $p.IndexOf('=')
        if ($i -lt 1) { continue }
        $map[$p.Substring(0, $i).Trim()] = $p.Substring($i + 1).Trim()
    }
    return $map
}

function ConvertTo-AMREventStatus {
    # One vocabulary for every parser: ok/succeeded/true -> succeeded, fail/error -> failed, otherwise partial.
    param([string]$Text)
    $v = ([string]$Text).Trim().ToLowerInvariant()
    if ($v -in @('ok','succeeded','success','true','yes','1')) { return 'succeeded' }
    if ($v -in @('fail','failed','error','false','no','0')) { return 'failed' }
    if ($v -in @('partial','partialfailure')) { return 'partial' }
    if ($v -in @('skipped','skip')) { return 'skipped' }
    if ($v -in @('nochange','no change')) { return 'no_change' }
    return 'partial'
}

function ConvertTo-AMRInt {
    param([string]$Text, [long]$Default = -1)
    $n = 0L
    if ([long]::TryParse(([string]$Text).Trim(), [ref]$n)) { return $n }
    return $Default
}

function Read-AMREventsTelemetryEvents {
    # New action lines never go into the visible log. The utility writes one JSON object per line to
    # <TelemetryRoot>\action-events-<yyyyMMdd>.jsonl, a hidden file next to the telemetry state, and this
    # reader hands those objects straight to the batch. There is no text format to parse and no numbers
    # to unmask: the utility wrote the event, not a sentence about the event.
    param([string]$From, [string]$To, [string]$SessionId = '')

    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($TelemetryRoot)) { return @() }
    if (-not (Test-Path -LiteralPath $TelemetryRoot -PathType Container)) { return @() }

    $fromUtc = $null
    $toUtc = $null
    try { if (-not [string]::IsNullOrWhiteSpace($From)) { $fromUtc = [DateTimeOffset]::Parse($From, [System.Globalization.CultureInfo]::InvariantCulture).UtcDateTime } } catch {}
    try { if (-not [string]::IsNullOrWhiteSpace($To)) { $toUtc = [DateTimeOffset]::Parse($To, [System.Globalization.CultureInfo]::InvariantCulture).UtcDateTime } } catch {}
    if ($null -eq $fromUtc) { $fromUtc = [DateTime]::UtcNow.AddHours(-12) }
    if ($null -eq $toUtc) { $toUtc = [DateTime]::UtcNow.AddMinutes(5) }

    $stamps = New-Object System.Collections.ArrayList
    foreach ($day in @($fromUtc.Date.AddDays(-1), $fromUtc.Date, $fromUtc.Date.AddDays(1))) {
        $key = $day.ToString('yyyyMMdd')
        if (-not $stamps.Contains($key)) { [void]$stamps.Add($key) }
    }

    foreach ($stamp in $stamps) {
        foreach ($suffix in @('', '.1')) {
            $path = (Join-Path $TelemetryRoot ('action-events-{0}.jsonl' -f $stamp)) + $suffix
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            $lines = $null
            try { $lines = [System.IO.File]::ReadAllLines($path) } catch { continue }
            foreach ($line in $lines) {
                $text = ([string]$line).Trim()
                if (-not $text) { continue }
                $obj = $null
                try { $obj = $text | ConvertFrom-Json } catch { continue }
                if ($null -eq $obj) { continue }
                $kind = [string]$obj.kind
                if ($kind -notmatch '^[a-z][a-z0-9]*\.[a-z0-9_]+$') { continue }
                $at = $null
                try {
                    $stampText = ConvertTo-AMRIsoTime -Value $obj.occurredAt
                    if ([string]::IsNullOrWhiteSpace($stampText)) { continue }
                    $at = [DateTimeOffset]::Parse($stampText, [System.Globalization.CultureInfo]::InvariantCulture).UtcDateTime
                } catch { continue }
                # A line that names this session belongs to it whatever its clock says. The time window is
                # only the fallback for lines that carry no session id.
                $lineSession = [string]$obj.sessionId
                $sameSession = ($SessionId -and $lineSession -and ($lineSession -eq $SessionId))
                if (-not $sameSession -and ($at -lt $fromUtc -or $at -gt $toUtc)) { continue }

                $id = [string]$obj.eventId
                $parsedId = [Guid]::Empty
                if (-not [Guid]::TryParse($id, [ref]$parsedId)) { $id = [Guid]::NewGuid().ToString() }

                $event = [ordered]@{
                    eventId    = $id
                    sequence   = 0
                    occurredAt = $at.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
                    kind       = $kind
                    area       = $(if ([string]::IsNullOrWhiteSpace([string]$obj.area)) { 'System' } else { [string]$obj.area })
                    status     = $(if ([string]::IsNullOrWhiteSpace([string]$obj.status)) { 'unknown' } else { [string]$obj.status })
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$obj.target)) { $event.target = [string]$obj.target }
                foreach ($field in @('durationMs', 'itemCount', 'sizeBytes')) {
                    $raw = $obj.$field
                    if ($null -eq $raw) { continue }
                    $number = 0L
                    if ([long]::TryParse(([string]$raw).Trim(), [ref]$number) -and $number -ge 0) { $event[$field] = $number }
                }
                foreach ($field in @('actionId', 'parentActionId')) {
                    $value = [string]$obj.$field
                    $parsedRef = [Guid]::Empty
                    if ([Guid]::TryParse($value, [ref]$parsedRef)) { $event[$field] = $value }
                }
                if ($null -ne $obj.error) {
                    $code = [string]$obj.error.code
                    $message = [string]$obj.error.message
                    if ($code -or $message) { $event.error = [ordered]@{ code = $(if ($code) { $code } else { 'error' }); message = $message } }
                }
                if ($null -ne $obj.detail) { $event.detail = $obj.detail }
                [void]$out.Add($event)
            }
        }
    }
    return @($out)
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
    $sessionId = ''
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

        if ($msg -like '*SESSION START |*') {
            if (-not $sessionStartAt) { $sessionStartAt = $ts }
            $sidMatch = [regex]::Match($msg, 'Id=(?<id>[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})')
            if ($sidMatch.Success) { $sessionId = $sidMatch.Groups['id'].Value }
            continue
        }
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

        # Cleanup: the utility already writes both the start and the verified result. v1 read only the start,
        # which is why a finished cleanup looked like it never finished.
        $cleanup = [regex]::Match($msg, '^(?<kind>[A-Za-z0-9 _-]+) TEMP cleanup started: (?<label>.*)$')
        if ($cleanup.Success) {
            $cleanupId = [Guid]::NewGuid().ToString()
            $script:CleanupActionId = $cleanupId
            [void]$events.Add((New-AMREvent -Kind 'files.cleanup' -Area 'Cleanup' -Status 'started' -At $ts -Target $cleanup.Groups['kind'].Value.Trim() -ActionId $cleanupId -Detail ([ordered]@{ mode = $cleanup.Groups['label'].Value.Trim().TrimEnd('.') })))
            continue
        }
        $cleanupDone = [regex]::Match($msg, '^(?<kind>[A-Za-z0-9 _-]+) TEMP cleanup verified: (?<deleted>\d+) top-level entries deleted; (?<failed>\d+) failed\.?$')
        if ($cleanupDone.Success) {
            $failedCount = [int]$cleanupDone.Groups['failed'].Value
            $status = 'succeeded'
            if ($failedCount -gt 0) { $status = 'partial' }
            $actionId = [string]$script:CleanupActionId
            if ([string]::IsNullOrWhiteSpace($actionId)) { $actionId = [Guid]::NewGuid().ToString() }
            [void]$events.Add((New-AMREvent -Kind 'files.cleanup' -Area 'Cleanup' -Status $status -At $ts -Target $cleanupDone.Groups['kind'].Value.Trim() -ItemCount ([int]$cleanupDone.Groups['deleted'].Value) -ActionId $actionId -Detail ([ordered]@{ deleted = [int]$cleanupDone.Groups['deleted'].Value; failed = $failedCount })))
            $script:CleanupActionId = $null
            continue
        }

        # Files: one line per failed deletion (full path and reason), one counted line per folder for the rest.
        $deleteFailed = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Delete failed |'
        if ($null -ne $deleteFailed) {
            $reason = [string]$deleteFailed['Reason']
            $code = 'delete_failed'
            if ($reason) { $code = ([regex]::Replace($reason.ToLowerInvariant(), '[^a-z0-9]+', '_')).Trim('_') }
            [void]$events.Add((New-AMREvent -Kind 'files.delete' -Area 'Cleanup' -Status 'failed' -At $ts -Target ([string]$deleteFailed['Path']) -ParentActionId ([string]$script:CleanupActionId) -ErrorCode $code -ErrorMessage $reason -Detail ([ordered]@{ hresult = [string]$deleteFailed['HResult']; reason = $reason })))
            continue
        }
        $deleteSummary = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Delete summary |'
        if ($null -ne $deleteSummary) {
            $failedCount = ConvertTo-AMRInt -Text ([string]$deleteSummary['Failed']) -Default 0
            $status = 'succeeded'
            if ($failedCount -gt 0) { $status = 'partial' }
            [void]$events.Add((New-AMREvent -Kind 'files.delete' -Area 'Cleanup' -Status $status -At $ts -Target ([string]$deleteSummary['Folder']) -ItemCount (ConvertTo-AMRInt -Text ([string]$deleteSummary['Deleted']) -Default 0) -ParentActionId ([string]$script:CleanupActionId) -Detail ([ordered]@{ deleted = ConvertTo-AMRInt -Text ([string]$deleteSummary['Deleted']) -Default 0; failed = $failedCount })))
            continue
        }

        # Driver Center: search, scan, install, rollback.
        $driverSearch = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Driver search |'
        if ($null -ne $driverSearch) {
            $seconds = ConvertTo-AMRInt -Text ([string]$driverSearch['DurationSeconds'])
            $duration = -1
            if ($seconds -ge 0) { $duration = [int]($seconds * 1000) }
            [void]$events.Add((New-AMREvent -Kind 'drivers.search' -Area 'Driver Center' -Status 'succeeded' -At $ts -DurationMs $duration -ItemCount (ConvertTo-AMRInt -Text ([string]$driverSearch['Results']) -Default 0) -Detail ([ordered]@{ query = [string]$driverSearch['Query']; source = [string]$driverSearch['Source']; results = ConvertTo-AMRInt -Text ([string]$driverSearch['Results']) -Default 0 })))
            continue
        }
        $scanStarted = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Driver scan started |'
        if ($null -ne $scanStarted) {
            $script:DriverScanActionId = [Guid]::NewGuid().ToString()
            $script:DriverScanAt = $ts
            [void]$events.Add((New-AMREvent -Kind 'drivers.scan' -Area 'Driver Center' -Status 'started' -At $ts -ActionId ([string]$script:DriverScanActionId) -Detail ([ordered]@{ devices = ConvertTo-AMRInt -Text ([string]$scanStarted['Devices']) -Default 0 })))
            continue
        }
        $scanFinished = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Driver scan finished |'
        if ($null -ne $scanFinished) {
            $seconds = ConvertTo-AMRInt -Text ([string]$scanFinished['DurationSeconds'])
            $duration = -1
            if ($seconds -ge 0) { $duration = [int]($seconds * 1000) }
            $errorCount = ConvertTo-AMRInt -Text ([string]$scanFinished['Errors']) -Default 0
            $status = 'succeeded'
            if ($errorCount -gt 0) { $status = 'partial' }
            $actionId = [string]$script:DriverScanActionId
            if ([string]::IsNullOrWhiteSpace($actionId)) { $actionId = [Guid]::NewGuid().ToString() }
            [void]$events.Add((New-AMREvent -Kind 'drivers.scan' -Area 'Driver Center' -Status $status -At $ts -DurationMs $duration -ItemCount (ConvertTo-AMRInt -Text ([string]$scanFinished['Drivers']) -Default 0) -ActionId $actionId -Detail ([ordered]@{ devices = ConvertTo-AMRInt -Text ([string]$scanFinished['Devices']) -Default 0; drivers = ConvertTo-AMRInt -Text ([string]$scanFinished['Drivers']) -Default 0; outdated = ConvertTo-AMRInt -Text ([string]$scanFinished['Outdated']) -Default 0; errors = $errorCount })))
            $script:DriverScanActionId = $null
            continue
        }
        $driverInstall = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Driver install |'
        if ($null -ne $driverInstall) {
            $seconds = ConvertTo-AMRInt -Text ([string]$driverInstall['DurationSeconds'])
            $duration = -1
            if ($seconds -ge 0) { $duration = [int]($seconds * 1000) }
            $result = [string]$driverInstall['Result']
            $status = ConvertTo-AMREventStatus -Text $result
            $errText = ''
            if ($status -ne 'succeeded') { $errText = 'result ' + $result }
            [void]$events.Add((New-AMREvent -Kind 'drivers.install' -Area 'Driver Center' -Status $status -At $ts -Target ([string]$driverInstall['Device']) -DurationMs $duration -ErrorCode $(if ($status -eq 'succeeded') { '' } else { 'driver_install_failed' }) -ErrorMessage $errText -Detail ([ordered]@{ from = [string]$driverInstall['From']; to = [string]$driverInstall['To']; method = [string]$driverInstall['Method']; result = $result; rebootRequired = [string]$driverInstall['Reboot'] })))
            continue
        }
        $driverRollback = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Driver rollback |'
        if ($null -ne $driverRollback) {
            $seconds = ConvertTo-AMRInt -Text ([string]$driverRollback['DurationSeconds'])
            $duration = -1
            if ($seconds -ge 0) { $duration = [int]($seconds * 1000) }
            $result = [string]$driverRollback['Result']
            $status = ConvertTo-AMREventStatus -Text $result
            [void]$events.Add((New-AMREvent -Kind 'drivers.rollback' -Area 'Driver Center' -Status $status -At $ts -Target ([string]$driverRollback['Device']) -DurationMs $duration -ErrorCode $(if ($status -eq 'succeeded') { '' } else { 'driver_rollback_failed' }) -Detail ([ordered]@{ to = [string]$driverRollback['To']; result = $result })))
            continue
        }

        # Downloads, exports, settings and buttons.
        $download = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Download |'
        if ($null -ne $download) {
            $seconds = ConvertTo-AMRInt -Text ([string]$download['DurationSeconds'])
            $duration = -1
            if ($seconds -ge 0) { $duration = [int]($seconds * 1000) }
            $result = [string]$download['Result']
            $status = ConvertTo-AMREventStatus -Text $result
            [void]$events.Add((New-AMREvent -Kind 'download.file' -Area 'Software' -Status $status -At $ts -Target ([string]$download['Name']) -DurationMs $duration -SizeBytes (ConvertTo-AMRInt -Text ([string]$download['Bytes']) -Default 0) -ErrorCode $(if ($status -eq 'succeeded') { '' } else { 'download_failed' }) -Detail ([ordered]@{ kind = [string]$download['Kind']; result = $result })))
            continue
        }
        $export = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Export |'
        if ($null -ne $export) {
            $result = [string]$export['Result']
            $status = ConvertTo-AMREventStatus -Text $result
            [void]$events.Add((New-AMREvent -Kind 'export.file' -Area 'System' -Status $status -At $ts -Target ([string]$export['Name']) -ItemCount (ConvertTo-AMRInt -Text ([string]$export['Rows']) -Default 0) -SizeBytes (ConvertTo-AMRInt -Text ([string]$export['Bytes']) -Default 0) -Detail ([ordered]@{ format = [string]$export['Kind']; result = $result })))
            continue
        }
        $setting = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Setting changed |'
        if ($null -ne $setting) {
            [void]$events.Add((New-AMREvent -Kind 'settings.change' -Area 'Settings' -Status 'succeeded' -At $ts -Target ([string]$setting['Key']) -Detail ([ordered]@{ from = [string]$setting['From']; to = [string]$setting['To'] })))
            continue
        }
        $button = ConvertTo-AMRFieldMap -Message $msg -Prefix 'Button |'
        if ($null -ne $button) {
            [void]$events.Add((New-AMREvent -Kind 'ui.button' -Area 'UI' -Status 'succeeded' -At $ts -Target ([string]$button['Name']) -Detail ([ordered]@{ tab = [string]$button['Tab']; controlId = [string]$button['Kind'] })))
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
                # v2: the stored message is the raw line with its numbers intact; the normalized form is the
                # dedupe signature only. v1 stored the masked text and lost every number in it.
                $rawText = $msg
                if ($rawText.Length -gt 2000) { $rawText = $rawText.Substring(0, 2000) }
                $errors[$key] = [pscustomobject]@{ Area = $area; Level = $level; Text = $normalized; Raw = $rawText; Count = 0; First = $ts; Last = $ts }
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
        [void]$events.Add((New-AMREvent -Kind 'log.error' -Area $entry.Area -Status $status -At $entry.Last -Target $entry.Area -Detail ([ordered]@{ level = $entry.Level; repeatCount = $entry.Count; firstAt = $entry.First; message = $entry.Raw; signature = $entry.Text })))
        $emitted = $emitted + 1
    }

    # New action lines live in the hidden telemetry file, never in the visible log. They arrive already
    # structured, so merge them here before the summary counts what the session produced.
    $telemetryEvents = @(Read-AMREventsTelemetryEvents -From $sessionStartAt -To $sessionEndAt -SessionId $sessionId)
    if ($telemetryEvents.Count -gt 0) {
        # Kinds the visible log already produces are never taken from the telemetry file as well. Those
        # lines stay where they are today; only the new kinds travel in the telemetry file.
        $logOwned = @('ui.tab', 'install.app', 'session.summary', 'log.error', 'tweak.apply', 'tweak.no_change', 'install.downloads')
        $seen = @{}
        foreach ($existing in $events) {
            $seen[(([string]$existing.kind) + '|' + ([string]$existing.occurredAt) + '|' + ([string]$existing.target) + '|' + ([string]$existing.status))] = $true
        }
        foreach ($item in $telemetryEvents) {
            if ($logOwned -contains [string]$item.kind) { continue }
            $key = (([string]$item.kind) + '|' + ([string]$item.occurredAt) + '|' + ([string]$item.target) + '|' + ([string]$item.status))
            # Only a collision with a log-derived event is skipped. Two telemetry events that share a
            # second, a kind and a target are both real: a start and a finish often land in one second.
            if ($seen.ContainsKey($key)) { continue }
            [void]$events.Add($item)
        }
    }

    # Session summary: the one event that makes the rest auditable, including what was filtered out.
    # A session with no SESSION END (killed, crashed) still gets a summary, stamped at its start.
    $script:LastSessionEndAt = $sessionEndAt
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
        downloads = @($events | Where-Object { $_.kind -eq 'download.file' }).Count
        telemetryEvents = $telemetryEvents.Count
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

function Get-AMREventsFailureDetail {
    # A rejected upload must say why. The status code and the Worker's own error body go into the log,
    # so a stuck batch is diagnosable from the machine without guessing.
    param($ErrorRecord)
    $status = 0
    $body = ''
    try {
        $response = $ErrorRecord.Exception.Response
        if ($null -ne $response) {
            try { $status = [int]$response.StatusCode } catch {}
            try {
                $content = $null
                if ($response.PSObject.Properties['Content']) { $content = $response.Content }
                if ($null -ne $content -and $content.PSObject.Methods['ReadAsStringAsync']) {
                    $body = [string]$content.ReadAsStringAsync().GetAwaiter().GetResult()
                } elseif ($response.PSObject.Methods['GetResponseStream']) {
                    $stream = $response.GetResponseStream()
                    if ($null -ne $stream) {
                        $reader = New-Object System.IO.StreamReader($stream)
                        try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
                    }
                }
            } catch {}
        }
    } catch {}
    if ([string]::IsNullOrWhiteSpace($body)) {
        try {
            $details = $ErrorRecord.ErrorDetails
            if ($null -ne $details -and -not [string]::IsNullOrWhiteSpace([string]$details.Message)) { $body = [string]$details.Message }
        } catch {}
    }
    $body = ([string]$body).Trim()
    if ($body.Length -gt 300) { $body = $body.Substring(0, 300) }
    $body = ($body -replace '\s+', ' ')
    return [pscustomobject]@{ Status = $status; Body = $body }
}

function Save-AMREventsAttempt {
    # Attempts are kept next to the queued batch so a batch that keeps failing is visibly stuck
    # instead of quietly waiting forever.
    param([string]$Path, [int]$Status, [string]$ErrorText)
    $metaPath = $Path + '.attempt.json'
    $attempts = 0
    if (Test-Path -LiteralPath $metaPath -PathType Leaf) {
        try { $attempts = [int](Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json).attempts } catch { $attempts = 0 }
    }
    $attempts = $attempts + 1
    $meta = [ordered]@{
        attempts = $attempts
        lastAttemptAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        lastStatus = $Status
        lastError = $ErrorText
    }
    try { [System.IO.File]::WriteAllText($metaPath, ($meta | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false))) } catch {}
    return [pscustomobject]$meta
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
                Remove-Item -LiteralPath ($file.FullName + '.attempt.json') -Force -ErrorAction SilentlyContinue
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
                Write-AMREventsLog ('Uploaded {0} event(s) in batch {1}.' -f [int]$result.accepted, $file.Name)
                if ([int]$result.rejected -gt 0) {
                    Write-AMREventsLog ('Server stored the batch but rejected {0} event(s): {1}' -f [int]$result.rejected, $file.Name)
                }
                Remove-Item -LiteralPath $file.FullName, ($file.FullName + '.attempt.json') -Force -ErrorAction SilentlyContinue
            } else {
                $attempt = Save-AMREventsAttempt -Path $file.FullName -Status 0 -ErrorText 'server did not report ok'
                Write-AMREventsLog ('Server did not accept the batch (attempt {0}) and it stays queued: {1}' -f $attempt.attempts, $file.Name)
                break
            }
        } catch {
            $failure = Get-AMREventsFailureDetail -ErrorRecord $_
            $attempt = Save-AMREventsAttempt -Path $file.FullName -Status $failure.Status -ErrorText $failure.Body
            $detail = ''
            if ($failure.Status -gt 0) { $detail = ' HTTP ' + $failure.Status + '.' }
            if ($failure.Body) { $detail = $detail + ' ' + $failure.Body }
            Write-AMREventsLog ('Upload deferred (attempt {0}); the batch stays queued: {1}{2}' -f $attempt.attempts, $file.Name, $detail)
            if ($attempt.attempts -eq 3) {
                Write-AMREventsLog ('A queued batch has failed three times and is stuck until it succeeds or is inspected: ' + $file.Name)
            }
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

    # Drain anything left from a previous run first. v1 only uploaded after a new session, so a batch that
    # failed once waited for the next launch that actually opened the utility.
    try {
        $queued = @(Get-ChildItem -LiteralPath $script:QueueDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
        if ($queued.Count -gt 0) {
            Send-AMREventsQueue -Endpoint (Resolve-AMREventsEndpoint -FileUrl $NeonEndpointFileUrl) -State $state
        }
    } catch {
        Write-AMREventsLog ('Queue drain skipped this run: ' + $_.Exception.Message)
    }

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

    # The launch id the collector already wrote for this run, so a session and its launch share one id.
    $launchId = ''
    try {
        $localRecordPath = Join-Path $TelemetryRoot 'User count.json'
        if (Test-Path -LiteralPath $localRecordPath -PathType Leaf) {
            $localRecord = Get-Content -LiteralPath $localRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $parsedLaunch = [Guid]::Empty
            if ([Guid]::TryParse([string]$localRecord.launchId, [ref]$parsedLaunch)) { $launchId = [string]$localRecord.launchId }
        }
    } catch {}
    $payload = [ordered]@{
        installId = $install.InstallId
        installSecret = $install.InstallSecret
        consent = [ordered]@{ deviceDiagnostics = $true; consentedAtUtc = (ConvertTo-AMRIsoTime -Value $consent.consentedAtUtc) }
        launcherVersion = $LauncherVersion
        session = [ordered]@{
            sessionId = $start.SessionId
            startedAt = (ConvertTo-AMRUtcStamp -Text $start.StartedLocal.ToString('yyyy-MM-dd HH:mm:ss.fff'))
            endedAt = $(if ([string]::IsNullOrWhiteSpace([string]$script:LastSessionEndAt)) { $null } else { [string]$script:LastSessionEndAt })
            exitCode = $null
        }
        batch = [ordered]@{
            batchId = [Guid]::NewGuid().ToString()
            batchSeq = [int]$state.nextBatchSeq
            firstOccurredAt = $events[0].occurredAt
            lastOccurredAt = $events[$events.Count - 1].occurredAt
        }
        events = $events
    }
    if ($launchId) { $payload.launchId = $launchId }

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
