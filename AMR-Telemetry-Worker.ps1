
#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$TelemetryRoot,
    [Parameter(Mandatory=$true)][string]$LauncherVersion,
    [Parameter(Mandatory=$true)][string]$EndpointFileUrl,
    [string]$NeonEndpointFileUrl = '',
    [switch]$DisableTelemetry
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:WorkerLog = Join-Path $TelemetryRoot 'telemetry-worker.log'
# The launcher already starts this process at BelowNormal priority; set it here too so the sender stays
# in the background even if it is ever started another way. Failure to set it is ignored.
try { [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
# Pinned hosts. Each endpoint file may only point at its own pinned HTTPS /collect URL.
$script:D1Host = 'amr-toolpro-telemetry.3mr10aa.workers.dev'
$script:NeonHost = 'amr-toolpro-telemetry-neon.3mr10aa.workers.dev'
$mutex = $null
$hasMutex = $false

function Write-AMRTelemetryLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $TelemetryRoot -PathType Container)) {
            New-Item -ItemType Directory -Path $TelemetryRoot -Force | Out-Null
        }
        Add-Content -LiteralPath $script:WorkerLog -Encoding UTF8 -Value ('[{0}] {1}' -f [DateTime]::UtcNow.ToString('o'), $Message)
    } catch {}
}

function Resolve-AMRIdentity {
    # Best-effort user and computer name for the device row. Never throws and never blocks: every step
    # is guarded, the console-session lookup only runs when the process identity is not a real user
    # (SYSTEM, service accounts), and an empty string is an accepted answer.
    $result = [ordered]@{ userName = ''; computerName = '' }
    try { if ($env:COMPUTERNAME) { $result.computerName = [string]$env:COMPUTERNAME } } catch {}
    if (-not $result.computerName) {
        try { $result.computerName = [string](Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).Name } catch {}
    }
    try {
        $current = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        if ($current -and $current.Name) {
            $name = [string]$current.Name
            $slash = $name.LastIndexOf('\')
            if ($slash -ge 0 -and $slash -lt ($name.Length - 1)) { $name = $name.Substring($slash + 1) }
            if ($name -and $name -notmatch '^(SYSTEM|LOCAL SERVICE|NETWORK SERVICE|UMFD-\d+|DWM-\d+)$') { $result.userName = $name }
        }
    } catch {}
    if (-not $result.userName) {
        # Elevated processes can report SYSTEM instead of the logged-on user. quser lists the console
        # session's user; its first line is always a header, whatever the display language is.
        try {
            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = 'quser.exe'
            $startInfo.Arguments = ''
            $startInfo.RedirectStandardOutput = $true
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $quser = [System.Diagnostics.Process]::Start($startInfo)
            if ($quser) {
                $output = ''
                if ($quser.WaitForExit(2000)) { try { $output = [string]$quser.StandardOutput.ReadToEnd() } catch {} }
                else { try { $quser.Kill() } catch {} }
                try { $quser.Dispose() } catch {}
                $lines = @($output -split "`r?`n" | Where-Object { $_.Trim() })
                if ($lines.Count -gt 1) {
                    foreach ($line in $lines[1..($lines.Count - 1)]) {
                        $trimmed = $line.Trim()
                        if ($trimmed -match '^>?\s*(\S+)\s+\S') { $result.userName = $matches[1]; break }
                    }
                }
            }
        } catch {}
    }
    if (-not $result.userName) { try { if ($env:USERNAME) { $result.userName = [string]$env:USERNAME } } catch {} }
    return $result
}

function Get-AMRDeviceProfile {
    param([string]$InstallId)

    $computer = $null; $os = $null; $processors = @(); $gpus = @(); $disks = @(); $drivers = @()
    $bios = $null; $baseboard = $null
    $identity = Resolve-AMRIdentity
    try { $computer = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop } catch {}
    try { $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop } catch {}
    try { $processors = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 2) } catch {}
    try { $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop | Select-Object -First 8) } catch {}
    try { $disks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop | Select-Object -First 16) } catch {}
    try { $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop } catch {}
    try { $baseboard = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction Stop } catch {}

    try {
        $drivers = @(
            Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction Stop |
            Where-Object { $_.DeviceClass -in @('DISPLAY', 'NET', 'MEDIA', 'BLUETOOTH') } |
            Select-Object -First 100 |
            ForEach-Object {
                [ordered]@{
                    name = [string]$_.DeviceName
                    class = [string]$_.DeviceClass
                    provider = [string]$_.DriverProviderName
                    version = [string]$_.DriverVersion
                    date = [string]$_.DriverDate
                    inf = [string]$_.InfName
                }
            }
        )
    } catch { $drivers = @() }

    $cpuData = @(
        foreach ($cpu in $processors) {
            [ordered]@{
                name = [string]$cpu.Name
                manufacturer = [string]$cpu.Manufacturer
                cores = [int]$cpu.NumberOfCores
                logicalProcessors = [int]$cpu.NumberOfLogicalProcessors
                maxClockMHz = [int]$cpu.MaxClockSpeed
            }
        }
    )
    $gpuData = @(
        foreach ($gpu in $gpus) {
            [ordered]@{
                name = [string]$gpu.Name
                driverVersion = [string]$gpu.DriverVersion
                adapterRamGB = $(if ($gpu.AdapterRAM) { [Math]::Round(([double]$gpu.AdapterRAM / 1GB), 2) } else { $null })
                videoProcessor = [string]$gpu.VideoProcessor
            }
        }
    )
    $diskData = @(
        foreach ($disk in $disks) {
            [ordered]@{
                model = [string]$disk.Model
                interface = [string]$disk.InterfaceType
                mediaType = [string]$disk.MediaType
                sizeGB = $(if ($disk.Size) { [Math]::Round(([double]$disk.Size / 1GB), 1) } else { $null })
            }
        }
    )
    $ramGB = $null
    if ($computer -and $computer.TotalPhysicalMemory) {
        $ramGB = [Math]::Round(([double]$computer.TotalPhysicalMemory / 1GB), 1)
    }

    return [ordered]@{
        installId = $InstallId
        collectedAtUtc = [DateTime]::UtcNow.ToString('o')
        manufacturer = $(if ($computer) { [string]$computer.Manufacturer } else { $null })
        model = $(if ($computer) { [string]$computer.Model } else { $null })
        systemType = $(if ($computer) { [string]$computer.SystemType } else { $null })
        computerName = [string]$identity.computerName
        userName = [string]$identity.userName
        os = [ordered]@{
            caption = $(if ($os) { [string]$os.Caption } else { $null })
            version = $(if ($os) { [string]$os.Version } else { $null })
            build = $(if ($os) { [string]$os.BuildNumber } else { $null })
            architecture = $(if ($os) { [string]$os.OSArchitecture } else { $env:PROCESSOR_ARCHITECTURE })
        }
        cpu = $cpuData
        ramGB = $ramGB
        gpus = $gpuData
        storage = $diskData
        motherboard = $(if ($baseboard) { [ordered]@{ manufacturer = [string]$baseboard.Manufacturer; product = [string]$baseboard.Product } } else { $null })
        bios = [ordered]@{
            manufacturer = $(if ($bios) { [string]$bios.Manufacturer } else { $null })
            version = $(if ($bios) { [string]$bios.SMBIOSBIOSVersion } else { $null })
            releaseDate = $(if ($bios -and $bios.ReleaseDate) { ([DateTime]$bios.ReleaseDate).ToUniversalTime().ToString('yyyy-MM-dd') } else { $null })
        }
        drivers = $drivers
    }
}

function Get-AMRInstallSecret {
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

function Get-AMRValidatedTelemetryEndpoint {
    param([string]$Endpoint, [Parameter(Mandatory=$true)][string]$AllowedHost)

    $uri = $null
    if (-not [Uri]::TryCreate($Endpoint, [UriKind]::Absolute, [ref]$uri)) {
        throw 'Telemetry endpoint is not a valid absolute URI.'
    }
    if ($uri.Scheme -ine 'https' -or
        $uri.Host -ine $AllowedHost -or
        $uri.Port -ne 443 -or
        $uri.AbsolutePath.TrimEnd('/') -cne '/collect' -or
        -not [string]::IsNullOrEmpty($uri.UserInfo) -or
        -not [string]::IsNullOrEmpty($uri.Query) -or
        -not [string]::IsNullOrEmpty($uri.Fragment)) {
        throw 'Telemetry endpoint rejected: only the pinned HTTPS /collect endpoint is allowed.'
    }

    return $uri.AbsoluteUri.TrimEnd('/')
}


function Convert-AMRServerText {
    param($Value, [int]$MaxLength = 180)
    if ($null -eq $Value) { return $null }
    $text = ([string]$Value) -replace '[\x00-\x1f\x7f]', ' '
    return $text.Trim().Substring(0, [Math]::Min($text.Trim().Length, $MaxLength))
}

function Get-AMRServerDeviceProfile {
    param($Device)

    $os = $null
    if ($null -ne $Device.os) {
        $os = [ordered]@{
            caption = Convert-AMRServerText $Device.os.caption 120
            version = Convert-AMRServerText $Device.os.version 40
            build = Convert-AMRServerText $Device.os.build 40
            architecture = Convert-AMRServerText $Device.os.architecture 40
        }
    }
    $cpu = @()
    if ($null -eq $Device.cpu) { $cpu = $null }
    else { foreach ($item in @($Device.cpu) | Select-Object -First 2) { $cpu += ,[ordered]@{ name=Convert-AMRServerText $item.name 180; manufacturer=Convert-AMRServerText $item.manufacturer 80; cores=$item.cores; logicalProcessors=$item.logicalProcessors; maxClockMHz=$item.maxClockMHz } } }
    $gpus = @(); if ($null -eq $Device.gpus) { $gpus = $null } else { foreach ($item in @($Device.gpus) | Select-Object -First 8) { $gpus += ,[ordered]@{ name=Convert-AMRServerText $item.name 180; driverVersion=Convert-AMRServerText $item.driverVersion 80; adapterRamGB=$item.adapterRamGB; videoProcessor=Convert-AMRServerText $item.videoProcessor 120 } } }
    $storage = @(); if ($null -eq $Device.storage) { $storage = $null } else { foreach ($item in @($Device.storage) | Select-Object -First 16) { $storage += ,[ordered]@{ model=Convert-AMRServerText $item.model 180; interface=Convert-AMRServerText $item.interface 40; mediaType=Convert-AMRServerText $item.mediaType 80; sizeGB=$item.sizeGB } } }
    $drivers = @(); if ($null -eq $Device.drivers) { $drivers = $null } else { foreach ($item in @($Device.drivers) | Select-Object -First 100) { $drivers += ,[ordered]@{ name=Convert-AMRServerText $item.name 180; class=Convert-AMRServerText $item.class 40; provider=Convert-AMRServerText $item.provider 120; version=Convert-AMRServerText $item.version 80; date=Convert-AMRServerText $item.date 40; inf=Convert-AMRServerText $item.inf 80 } } }
    $motherboard = $null
    if ($null -ne $Device.motherboard) { $motherboard = [ordered]@{ manufacturer=Convert-AMRServerText $Device.motherboard.manufacturer 120; product=Convert-AMRServerText $Device.motherboard.product 180 } }
    $bios = $null
    if ($null -ne $Device.bios) { $bios = [ordered]@{ manufacturer=Convert-AMRServerText $Device.bios.manufacturer 120; version=Convert-AMRServerText $Device.bios.version 120; releaseDate=Convert-AMRServerText $Device.bios.releaseDate 20 } }

    return [ordered]@{
        manufacturer = Convert-AMRServerText $Device.manufacturer 120
        model = Convert-AMRServerText $Device.model 180
        systemType = Convert-AMRServerText $Device.systemType 80
        computerName = Convert-AMRServerText $Device.computerName 120
        userName = Convert-AMRServerText $Device.userName 120
        os = $os
        cpu = $cpu
        ramGB = $Device.ramGB
        gpus = $gpus
        storage = $storage
        motherboard = $motherboard
        bios = $bios
        drivers = $drivers
    }
}

function Get-AMRJsonValue {
    param($Value)
    return ConvertTo-Json -InputObject $Value -Depth 20 -Compress
}

function ConvertTo-AMRObjectMap {
    param($Value)
    if ($Value -is [System.Collections.IDictionary]) { return ,$Value }
    if ($null -ne $Value -and $Value -isnot [string] -and $Value -isnot [System.Array] -and $Value -is [System.Management.Automation.PSCustomObject]) {
        $map = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $map[$property.Name] = $property.Value }
        return ,$map
    }
    return ,$Value
}

function Get-AMRMergePatch {
    param($Base, $Current)
    $Base = ConvertTo-AMRObjectMap $Base
    $Current = ConvertTo-AMRObjectMap $Current
    if (($null -eq $Base) -or ($null -eq $Current) -or
        ($Base -isnot [System.Collections.IDictionary]) -or
        ($Current -isnot [System.Collections.IDictionary])) {
        if ((Get-AMRJsonValue $Base) -ceq (Get-AMRJsonValue $Current)) { return $null }
        return ,$Current
    }
    $patch = [ordered]@{}
    foreach ($key in $Current.Keys) {
        if (-not $Base.Contains($key)) { $patch[$key] = $Current[$key]; continue }
        $child = Get-AMRMergePatch $Base[$key] $Current[$key]
        if ($null -ne $child) { $patch[$key] = $child }
    }
    foreach ($key in $Base.Keys) {
        if (-not $Current.Contains($key)) { $patch[$key] = $null }
    }
    if ($patch.Count -eq 0) { return $null }
    return ,$patch
}

function Save-AMRSyncBaseline {
    param([string]$Path, [string]$InstallId, [int]$Revision, [string]$Hash, $Profile)
    if ($Revision -lt 1 -or $Hash -notmatch '^[0-9a-fA-F]{64}$') { return }
    $state = [ordered]@{ schemaVersion=1; installId=$InstallId; revision=$Revision; hash=$Hash.ToLowerInvariant(); profile=$Profile; savedAtUtc=[DateTime]::UtcNow.ToString('o') }
    $temp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $state -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $temp -Destination $Path -Force
}

function Invoke-AMRCollectRequest {
    param([string]$Endpoint, $Payload)
    $body = ConvertTo-Json -InputObject $Payload -Depth 20 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    try {
        $data = Invoke-RestMethod -Method Post -Uri $Endpoint -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 12 -ErrorAction Stop
        return [pscustomobject]@{ StatusCode=200; Data=$data }
    } catch [System.Net.WebException] {
        $webResponse = $_.Exception.Response
        if ($null -eq $webResponse) { throw }
        $status = [int]$webResponse.StatusCode
        $reader = New-Object System.IO.StreamReader($webResponse.GetResponseStream())
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose(); $webResponse.Dispose() }
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch {}
        return [pscustomobject]@{ StatusCode=$status; Data=$data }
    }
}

function Invoke-AMRForgetRequest {
    # Sends the deletion request to ONE endpoint and throws unless that server confirms ok:true.
    # Local files are removed separately, only after every configured endpoint confirmed.
    param([string]$Endpoint, [string]$InstallId, [string]$InstallSecret)
    $forgetEndpoint = $Endpoint -replace '/collect/?$', '/forget'
    $body = [ordered]@{ installId = $InstallId; installSecret = $InstallSecret } | ConvertTo-Json -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $result = Invoke-RestMethod -Method Post -Uri $forgetEndpoint -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 8 -ErrorAction Stop
    if (-not ($result -and $result.ok -eq $true)) { throw 'Server did not confirm deletion.' }
}

function Remove-AMRLocalTelemetryState {
    param([string]$ForgetPath)
    Remove-Item -LiteralPath (Join-Path $TelemetryRoot 'User count.json'), (Join-Path $TelemetryRoot 'pending-upload.json'), (Join-Path $TelemetryRoot 'device-id.txt'), (Join-Path $TelemetryRoot 'install-secret.txt'), (Join-Path $TelemetryRoot 'sync-state.json'), (Join-Path $TelemetryRoot 'sync-state-neon.json'), $ForgetPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $TelemetryRoot 'pending-uploads'), (Join-Path $TelemetryRoot 'pending-uploads-neon') -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-AMRTelemetryTargets {
    # One entry per receiving endpoint. D1 is always present; Neon only when the launcher passed its endpoint file.
    $targets = @([pscustomobject]@{ Name='D1'; LogPrefix=''; StopOnTransportError=$false; FileUrl=$EndpointFileUrl; AllowedHost=$script:D1Host; QueuePath=(Join-Path $TelemetryRoot 'pending-uploads'); SyncStatePath=(Join-Path $TelemetryRoot 'sync-state.json'); ForgetFlag='d1Done' })
    if (-not [string]::IsNullOrWhiteSpace($NeonEndpointFileUrl)) {
        $targets += [pscustomobject]@{ Name='Neon'; LogPrefix='[Neon] '; StopOnTransportError=$true; FileUrl=$NeonEndpointFileUrl; AllowedHost=$script:NeonHost; QueuePath=(Join-Path $TelemetryRoot 'pending-uploads-neon'); SyncStatePath=(Join-Path $TelemetryRoot 'sync-state-neon.json'); ForgetFlag='neonDone' }
    }
    return $targets
}

function Save-AMRForgetProgress {
    param([string]$ForgetPath, $Forget, [string]$Flag)
    $Forget | Add-Member -NotePropertyName $Flag -NotePropertyValue $true -Force
    $temp = $ForgetPath + '.tmp'
    [System.IO.File]::WriteAllText($temp, ($Forget | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $temp -Destination $ForgetPath -Force
}

function Invoke-AMRGuardedCollect {
    param([string]$Endpoint, $Payload)
    try { return Invoke-AMRCollectRequest -Endpoint $Endpoint -Payload $Payload }
    catch { $script:AMRTransportFailure = $true; throw }
}

function Send-AMRQueuedUploads {
    # Uploads one endpoint's queue with that endpoint's own Delta baseline. Never throws:
    # a failure here must not stop the other endpoint.
    param($Target, [string]$InstallId)
    try {
        $endpointText = (Invoke-WebRequest -Uri $Target.FileUrl -UseBasicParsing -TimeoutSec 8 -ErrorAction Stop).Content.Trim()
        $endpoint = Get-AMRValidatedTelemetryEndpoint -Endpoint $endpointText -AllowedHost $Target.AllowedHost
        $queuePath = $Target.QueuePath
        $syncStatePath = $Target.SyncStatePath
        $lp = $Target.LogPrefix

        $syncState = $null
        if (Test-Path -LiteralPath $syncStatePath -PathType Leaf) {
            try {
                $candidateState = Get-Content -LiteralPath $syncStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($candidateState.installId -eq $InstallId -and [int]$candidateState.revision -ge 1 -and [string]$candidateState.hash -match '^[0-9a-fA-F]{64}$' -and $candidateState.profile) { $syncState = $candidateState }
            } catch { Write-AMRTelemetryLog ($lp + "Saved Delta baseline was invalid and will be rebuilt with Full Sync: " + $_.Exception.Message) }
        }

        $queuedFiles = @(Get-ChildItem -LiteralPath $queuePath -Filter '*.json' -File -ErrorAction Stop | Sort-Object LastWriteTimeUtc)
        foreach ($queuedFile in $queuedFiles) {
            $script:AMRTransportFailure = $false
            try {
                $queuedJson = Get-Content -LiteralPath $queuedFile.FullName -Raw -Encoding UTF8
                $queuedRecord = $queuedJson | ConvertFrom-Json
                if (-not $queuedRecord.launchId) {
                    Write-AMRTelemetryLog ($lp + "Queued report has no launchId and was retained: " + $queuedFile.Name)
                    continue
                }

                $currentProfile = Get-AMRServerDeviceProfile -Device $queuedRecord.device
                $requestRecord = $queuedRecord
                $usingDelta = $false
                if ($syncState) {
                    $patch = Get-AMRMergePatch -Base $syncState.profile -Current $currentProfile
                    if ($null -eq $patch) { $patch = [ordered]@{} }
                    $requestRecord = $queuedRecord | ConvertTo-Json -Depth 20 | ConvertFrom-Json
                    $requestRecord | Add-Member -NotePropertyName sync -NotePropertyValue ([ordered]@{ mode='delta'; baseRevision=[int]$syncState.revision; baseHash=[string]$syncState.hash }) -Force
                    $requestRecord | Add-Member -NotePropertyName deviceDelta -NotePropertyValue $patch -Force
                    $usingDelta = $true
                }

                $sendResult = Invoke-AMRGuardedCollect -Endpoint $endpoint -Payload $requestRecord
                if ($usingDelta -and $sendResult.StatusCode -eq 409 -and $sendResult.Data -and $sendResult.Data.needFullSnapshot -eq $true) {
                    Write-AMRTelemetryLog ($lp + "Delta baseline conflict; retrying launch as Full Sync: " + [string]$queuedRecord.launchId)
                    $sendResult = Invoke-AMRGuardedCollect -Endpoint $endpoint -Payload $queuedRecord
                    $usingDelta = $false
                }

                $response = $sendResult.Data
                if ($response -and $response.ok -eq $true -and ($response.eventRecorded -eq $true -or $response.duplicate -eq $true)) {
                    if ($response.deviceRevision -and [string]$response.deviceHash -match '^[0-9a-fA-F]{64}$') {
                        Save-AMRSyncBaseline -Path $syncStatePath -InstallId $InstallId -Revision ([int]$response.deviceRevision) -Hash ([string]$response.deviceHash) -Profile $currentProfile
                        $syncState = [pscustomobject]@{ installId=$InstallId; revision=[int]$response.deviceRevision; hash=([string]$response.deviceHash).ToLowerInvariant(); profile=$currentProfile }
                    } elseif (-not $usingDelta) {
                        Write-AMRTelemetryLog ($lp + "Server acknowledged Full Sync but did not advertise Delta revision/hash; Delta remains disabled until the compatible Worker is active.")
                    }
                    Remove-Item -LiteralPath $queuedFile.FullName -Force -ErrorAction SilentlyContinue
                    Write-AMRTelemetryLog ((($lp + "Launch event acknowledged ({0}): ") -f $(if ($usingDelta) { 'Delta Sync' } else { 'Full Sync' })) + [string]$queuedRecord.launchId)
                } else {
                    Write-AMRTelemetryLog (($lp + "No explicit server acknowledgement (HTTP {0}); report retained: {1}") -f $sendResult.StatusCode, [string]$queuedRecord.launchId)
                }
            } catch {
                Write-AMRTelemetryLog ($lp + "Queued upload deferred for " + $queuedFile.Name + ': ' + $_.Exception.Message)
                # Neon only: when the network call itself failed (offline / endpoint down), the remaining
                # queued launches would fail the same way, so stop here and retry on the next launch.
                # Nothing is dropped. D1 keeps its original behavior of trying every queued file.
                if ($Target.StopOnTransportError -and $script:AMRTransportFailure) { break }
            }
        }
    } catch {
        Write-AMRTelemetryLog ($Target.LogPrefix + 'Upload deferred; queued reports remain locally: ' + $_.Exception.Message)
    }
}

try {
    if (-not (Test-Path -LiteralPath $TelemetryRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $TelemetryRoot -Force | Out-Null
    }

    $consentPath = Join-Path $TelemetryRoot 'consent.json'
    $installIdPath = Join-Path $TelemetryRoot 'device-id.txt'
    $secretPath = Join-Path $TelemetryRoot 'install-secret.txt'
    $localDataPath = Join-Path $TelemetryRoot 'User count.json'
    $pendingPath = Join-Path $TelemetryRoot 'pending-upload.json'
    $queuePath = Join-Path $TelemetryRoot 'pending-uploads'
    $forgetPath = Join-Path $TelemetryRoot 'forget-request.json'
    $syncStatePath = Join-Path $TelemetryRoot 'sync-state.json'
    $neonQueuePath = Join-Path $TelemetryRoot 'pending-uploads-neon'
    $neonSyncStatePath = Join-Path $TelemetryRoot 'sync-state-neon.json'

    if ($DisableTelemetry) {
        $oldInstallId = $null
        if (Test-Path -LiteralPath $installIdPath -PathType Leaf) { try { $oldInstallId = (Get-Content -LiteralPath $installIdPath -Raw).Trim() } catch {} }
        $offConsent = [ordered]@{ schemaVersion = 2; deviceDiagnostics = $false; withdrawnAtUtc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json
        [System.IO.File]::WriteAllText($consentPath, $offConsent, (New-Object System.Text.UTF8Encoding($false)))
        if ($oldInstallId) {
            $forgetRecord = [ordered]@{ installId = $oldInstallId; requestedAtUtc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json
            [System.IO.File]::WriteAllText($forgetPath, $forgetRecord, (New-Object System.Text.UTF8Encoding($false)))
        }
        Remove-Item -LiteralPath $localDataPath, $pendingPath, $syncStatePath, $neonSyncStatePath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $queuePath, $neonQueuePath -Recurse -Force -ErrorAction SilentlyContinue
    }

    $mutex = New-Object System.Threading.Mutex($false, 'Local\AMRToolPro.Telemetry.Worker')
    try { $hasMutex = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $hasMutex = $true }
    if (-not $hasMutex) { exit 0 }

    if (-not (Test-Path -LiteralPath $consentPath -PathType Leaf)) { exit 0 }
    $consent = Get-Content -LiteralPath $consentPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($consent.deviceDiagnostics -ne $true) {
        if (Test-Path -LiteralPath $forgetPath -PathType Leaf) {
            $forget = Get-Content -LiteralPath $forgetPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $forgetId = [string]$forget.installId
            if ($forgetId -match '^[0-9a-fA-F-]{36}$' -and (Test-Path -LiteralPath $secretPath)) {
                $secret = (Get-Content -LiteralPath $secretPath -Raw).Trim()
                # Each endpoint is asked independently and its confirmation is remembered in
                # forget-request.json. Local data (including the secret needed for a retry) is
                # removed only after every configured endpoint confirmed.
                $allConfirmed = $true
                foreach ($target in @(Get-AMRTelemetryTargets)) {
                    if ($forget.PSObject.Properties[$target.ForgetFlag] -and $forget.($target.ForgetFlag) -eq $true) { continue }
                    try {
                        $endpointText = (Invoke-WebRequest -Uri $target.FileUrl -UseBasicParsing -TimeoutSec 8 -ErrorAction Stop).Content.Trim()
                        $validatedEndpoint = Get-AMRValidatedTelemetryEndpoint -Endpoint $endpointText -AllowedHost $target.AllowedHost
                        Invoke-AMRForgetRequest -Endpoint $validatedEndpoint -InstallId $forgetId -InstallSecret $secret
                        Save-AMRForgetProgress -ForgetPath $forgetPath -Forget $forget -Flag $target.ForgetFlag
                        Write-AMRTelemetryLog ($target.LogPrefix + 'A previously queued diagnostics deletion was confirmed by the server.')
                    } catch {
                        $allConfirmed = $false
                        if ($target.LogPrefix) { Write-AMRTelemetryLog ($target.LogPrefix + 'Deletion not confirmed yet; it will be retried: ' + $_.Exception.Message) }
                        else { Write-AMRTelemetryLog ('Background worker failed safely: ' + $_.Exception.Message) }
                    }
                }
                if ($allConfirmed) { Remove-AMRLocalTelemetryState -ForgetPath $forgetPath }
            }
        }
        exit 0
    }

    $installId = $null
    if (Test-Path -LiteralPath $installIdPath -PathType Leaf) { try { $installId = (Get-Content -LiteralPath $installIdPath -Raw).Trim() } catch {} }
    $parsed = [Guid]::Empty
    if (-not [Guid]::TryParse([string]$installId, [ref]$parsed)) {
        $installId = [Guid]::NewGuid().ToString()
        [System.IO.File]::WriteAllText($installIdPath, $installId, (New-Object System.Text.UTF8Encoding($false)))
    }
    $installSecret = Get-AMRInstallSecret -SecretPath $secretPath

    $now = [DateTime]::UtcNow.ToString('o')
    $firstSeen = $now; $launchCount = 0
    if (Test-Path -LiteralPath $localDataPath -PathType Leaf) {
        try {
            $old = Get-Content -LiteralPath $localDataPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($old.installId -eq $installId) {
                if ($old.firstSeenUtc) { $firstSeen = [string]$old.firstSeenUtc }
                $launchCount = [Math]::Max(0, [int]$old.launchCount)
            }
        } catch { Write-AMRTelemetryLog ('Could not read previous local profile: ' + $_.Exception.Message) }
    }
    $launchCount++

    $device = Get-AMRDeviceProfile -InstallId $installId
    $record = [ordered]@{
        schemaVersion = 2
        launchId = [Guid]::NewGuid().ToString()
        installId = $installId
        installSecret = $installSecret
        firstSeenUtc = $firstSeen
        lastSeenUtc = $now
        launchCount = $launchCount
        launcherVersion = $LauncherVersion
        application = 'AMR Tool-Pro'
        device = $device
        consent = [ordered]@{ deviceDiagnostics = $true; consentedAtUtc = [string]$consent.consentedAtUtc }
    }
    $json = $record | ConvertTo-Json -Depth 12
    $localRecord = [ordered]@{}
    foreach ($entry in $record.GetEnumerator()) {
        if ($entry.Key -ne 'installSecret') { $localRecord[$entry.Key] = $entry.Value }
    }
    $localJson = $localRecord | ConvertTo-Json -Depth 12
    $tempPath = $localDataPath + '.tmp'
    [System.IO.File]::WriteAllText($tempPath, $localJson, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tempPath -Destination $localDataPath -Force

    if (-not (Test-Path -LiteralPath $queuePath -PathType Container)) {
        New-Item -ItemType Directory -Path $queuePath -Force | Out-Null
    }
    $queueFile = Join-Path $queuePath ($record['launchId'] + '.json')
    $queueTemp = $queueFile + '.tmp'
    [System.IO.File]::WriteAllText($queueTemp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $queueTemp -Destination $queueFile -Force

    # Second, independent queue for the Neon endpoint (same record and launchId). Its failures
    # never touch the D1 queue. Like the D1 queue it keeps every launch until the endpoint confirms it.
    if (-not [string]::IsNullOrWhiteSpace($NeonEndpointFileUrl)) {
        try {
            if (-not (Test-Path -LiteralPath $neonQueuePath -PathType Container)) { New-Item -ItemType Directory -Path $neonQueuePath -Force | Out-Null }
            $neonQueueFile = Join-Path $neonQueuePath ($record['launchId'] + '.json')
            $neonQueueTemp = $neonQueueFile + '.tmp'
            [System.IO.File]::WriteAllText($neonQueueTemp, $json, (New-Object System.Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $neonQueueTemp -Destination $neonQueueFile -Force
        } catch { Write-AMRTelemetryLog ('[Neon] Could not queue launch for the Neon endpoint: ' + $_.Exception.Message) }
    }

    # Migrate any report left by the previous single-file queue.
    if (Test-Path -LiteralPath $pendingPath -PathType Leaf) {
        try {
            $legacy = Get-Content -LiteralPath $pendingPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($legacy -and $legacy.installId -and $legacy.installSecret) {
                if (-not $legacy.launchId) {
                    $legacy | Add-Member -NotePropertyName launchId -NotePropertyValue ([Guid]::NewGuid().ToString()) -Force
                }
                $legacyId = [string]$legacy.launchId
                $legacyFile = Join-Path $queuePath ($legacyId + '.json')
                if (-not (Test-Path -LiteralPath $legacyFile -PathType Leaf)) {
                    $legacyJson = $legacy | ConvertTo-Json -Depth 12
                    $legacyTemp = $legacyFile + '.tmp'
                    [System.IO.File]::WriteAllText($legacyTemp, $legacyJson, (New-Object System.Text.UTF8Encoding($false)))
                    Move-Item -LiteralPath $legacyTemp -Destination $legacyFile -Force
                }
            }
            Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue
        } catch {
            Write-AMRTelemetryLog ('Legacy pending report could not be migrated: ' + $_.Exception.Message)
        }
    }

    Write-AMRTelemetryLog ("Saved sanitized profile and queued launch {0}. LaunchCount={1}." -f $record['launchId'], $launchCount)

    try {
        $latestConsent = Get-Content -LiteralPath $consentPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($latestConsent.deviceDiagnostics -ne $true) {
            Remove-Item -LiteralPath $localDataPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $queuePath, $neonQueuePath -Recurse -Force -ErrorAction SilentlyContinue
            Write-AMRTelemetryLog 'Consent was withdrawn during collection; queued reports were removed.'
            exit 0
        }

        # D1 first (existing behavior), then Neon. Each runs in its own try/catch with its own
        # queue, acknowledgements and Delta baseline, so one failing never blocks the other.
        foreach ($target in @(Get-AMRTelemetryTargets)) {
            Send-AMRQueuedUploads -Target $target -InstallId $installId
        }
    } catch {
        Write-AMRTelemetryLog ('Upload deferred; queued reports remain locally: ' + $_.Exception.Message)
    }
} catch {
    Write-AMRTelemetryLog ('Background worker failed safely: ' + $_.Exception.Message)
} finally {
    if ($mutex) {
        try { if ($hasMutex) { $mutex.ReleaseMutex() } } catch {}
        try { $mutex.Dispose() } catch {}
    }
}