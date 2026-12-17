<#
.SYNOPSIS
    Repairs a partially provisioned ("broken") Windows MDM enrollment on a Hybrid Entra joined,
    ConfigMgr co-managed device and re-initiates MDM auto-enrollment.

.DESCRIPTION
    Intended for Microsoft Intune Remediations (remediation script) or a ConfigMgr Configuration
    Baseline (remediation script). Companion of Detect-BrokenCoManagementEnrollment.ps1; the full
    detection logic is embedded and re-evaluated first, so the script is idempotent and safe to run
    on healthy devices (no modification).

    Only when exactly one enrollment GUID is positively identified as broken (EnrollmentType=6,
    DiscoveryServiceFullURL on *.manage.microsoft.com, no OMADM account key, no EnterpriseMgmt
    scheduled tasks, no MDM device certificate, older than -MinimumEnrollmentAgeMinutes) the
    following registry artifacts of THAT GUID ONLY are exported to a backup and removed:

      HKLM\SOFTWARE\Microsoft\Enrollments\<GUID>
      HKLM\SOFTWARE\Microsoft\Enrollments\Status\<GUID>
      HKLM\SOFTWARE\Microsoft\Enrollments\Context\<GUID>
      HKLM\SOFTWARE\Microsoft\Provisioning\OMADM\Logger\<GUID>
      HKLM\SOFTWARE\Microsoft\Provisioning\OMADM\Logger!CurrentEnrollmentId  (only if it equals <GUID>)

    CloudDomainJoin / Hybrid Entra join state, ConfigMgr client identity, other enrollment GUIDs and
    Entra device certificates are never touched.

    Afterwards MDM auto-enrollment is re-initiated through supported mechanisms:
      - deviceenroller.exe /c /AutoEnrollMDMUsingAADDeviceCredential (device credential,
        same credential type ConfigMgr co-management uses; works without a user PRT).
        This only works as SYSTEM. When the script is run manually from an elevated admin session
        (service desk), it starts deviceenroller.exe through a one-time SYSTEM scheduled task
        that is removed again afterwards.
      - ConfigMgr Machine Policy Retrieval & Evaluation triggers so the CoManagementHandler
        re-runs the co-management enrollment (optionally -RestartConfigMgrClient)

    Exit codes:
      0  Success (cleanup done and re-enrollment initiated) or nothing to do / WhatIf
      1  Unexpected script error
      2  Not running with administrative privileges
      3  Ambiguous or not applicable device - nothing modified
      4  Enrollment younger than -MinimumEnrollmentAgeMinutes - nothing modified
      5  Registry backup failed - nothing modified
      6  Registry cleanup incomplete (one or more keys could not be removed)
      7  Cleanup succeeded but re-enrollment could not be initiated

.PARAMETER LogPath
    Folder for the log and transcript files. Defaults to the Intune Management Extension log folder.

.PARAMETER BackupPath
    Folder for .reg exports taken before deletion. Defaults to <LogPath>\EnrollmentBackup.

.PARAMETER MinimumEnrollmentAgeMinutes
    Enrollments younger than this are never removed. Default 60.

.PARAMETER DiscoveryHostPattern
    Regex matched against the host of DiscoveryServiceFullURL to identify Intune enrollments.

.PARAMETER ConfigMgrBaseline
    Always exit 0 and rely on the output string only. Use this when the script runs in a
    ConfigMgr Configuration Baseline (a non-zero exit code is reported there as a script error).

.PARAMETER SkipBackup
    Do not export the registry keys before deletion (not recommended).

.PARAMETER RestartConfigMgrClient
    Restart the CcmExec service after cleanup so the CoManagementHandler re-evaluates immediately.

.PARAMETER VerifyTimeoutSeconds
    How long to wait for a new OMADM account (successful re-enrollment) after triggering. Default 120.
    Not reaching the timeout is reported but not treated as a failure (enrollment is asynchronous).

.EXAMPLE
    .\Repair-BrokenCoManagementEnrollment.ps1 -WhatIf -Verbose

.EXAMPLE
    .\Repair-BrokenCoManagementEnrollment.ps1 -RestartConfigMgrClient -Debug

.EXAMPLE
    # Service desk, elevated PowerShell on the device (or Enter-PSSession):
    .\Detect-BrokenCoManagementEnrollment.ps1
    .\Repair-BrokenCoManagementEnrollment.ps1 -WhatIf -Verbose
    .\Repair-BrokenCoManagementEnrollment.ps1 -Verbose -VerifyTimeoutSeconds 300

.NOTES
    Requires Windows PowerShell 5.1 (also runs on PowerShell 7) and local administrator / SYSTEM.
    Automatically relaunches itself in 64-bit PowerShell when started from a 32-bit host.
#>
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$LogPath = (Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'),

    [Parameter()]
    [string]$BackupPath,

    [Parameter()]
    [ValidateRange(0, 10080)]
    [int]$MinimumEnrollmentAgeMinutes = 60,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$DiscoveryHostPattern = '(^|\.)manage\.microsoft\.com$',

    [Parameter()]
    [switch]$ConfigMgrBaseline,

    [Parameter()]
    [switch]$SkipBackup,

    [Parameter()]
    [switch]$RestartConfigMgrClient,

    [Parameter()]
    [ValidateRange(0, 900)]
    [int]$VerifyTimeoutSeconds = 120
)

#region 64-bit relaunch (Intune may start remediations in 32-bit PowerShell)
if ($env:PROCESSOR_ARCHITEW6432) {
    $sysnativePs = Join-Path $env:windir 'sysnative\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $sysnativePs) {
        $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
        foreach ($entry in $PSBoundParameters.GetEnumerator()) {
            if ($entry.Value -is [System.Management.Automation.SwitchParameter] -or $entry.Value -is [bool]) {
                if ($entry.Value) { $relaunchArgs += "-$($entry.Key)" }
            } else {
                $relaunchArgs += "-$($entry.Key)"
                $relaunchArgs += [string]$entry.Value
            }
        }
        & $sysnativePs @relaunchArgs
        exit $LASTEXITCODE
    }
}
#endregion

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if ($PSBoundParameters.ContainsKey('Debug')) { $DebugPreference = 'Continue' }
if (-not $BackupPath) { $BackupPath = Join-Path $LogPath 'EnrollmentBackup' }

$script:ScriptName        = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
$script:LogFile           = $null
$script:TranscriptStarted = $false
$script:GuidRegex         = '^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$'
$script:EnrollmentsRoot   = 'SOFTWARE\Microsoft\Enrollments'
$script:OmaDmAccountsRoot = 'SOFTWARE\Microsoft\Provisioning\OMADM\Accounts'
$script:OmaDmLoggerRoot   = 'SOFTWARE\Microsoft\Provisioning\OMADM\Logger'
$script:MdmCertIssuer     = 'Microsoft Intune MDM Device CA'

#region Logging
function Initialize-Logging {
    param([Parameter(Mandatory)][string]$Path)

    # Logging is diagnostic and must never be suppressed by -WhatIf
    try {
        if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -ItemType Directory -Force -WhatIf:$false | Out-Null }
    } catch {
        $Path = $env:TEMP
    }

    $script:LogFile = Join-Path $Path "$script:ScriptName.log"
    $transcriptFile = Join-Path $Path "$script:ScriptName-transcript.log"

    foreach ($file in @($script:LogFile, $transcriptFile)) {
        if ((Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -gt 2MB) {
            Move-Item -LiteralPath $file -Destination "$file.old" -Force -WhatIf:$false -ErrorAction SilentlyContinue
        }
    }

    try {
        Start-Transcript -Path $transcriptFile -Append -WhatIf:$false -ErrorAction Stop | Out-Null
        $script:TranscriptStarted = $true
    } catch {
        $script:TranscriptStarted = $false
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')][string]$Level = 'INFO'
    )
    $line = '{0} [{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -WhatIf:$false -ErrorAction Stop } catch { }
    }
    switch ($Level) {
        'WARN'  { Write-Warning $Message }
        'ERROR' { Write-Warning "ERROR: $Message" }
        'DEBUG' { Write-Debug $Message }
        default { Write-Verbose $Message }
    }
}
#endregion

#region Registry helpers
function Get-RegistryKeyLastWriteTimeUtc {
    <# Returns the LastWriteTime (UTC) of an HKLM sub key via RegQueryInfoKey, or $null. #>
    param([Parameter(Mandatory)][string]$SubKey)

    if (-not ('CoMgmt.RegLastWrite' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CoMgmt {
    public static class RegLastWrite {
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern int RegOpenKeyExW(IntPtr hKey, string lpSubKey, int ulOptions, int samDesired, out IntPtr phkResult);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern int RegQueryInfoKeyW(IntPtr hKey, IntPtr lpClass, IntPtr lpcchClass, IntPtr lpReserved,
            IntPtr lpcSubKeys, IntPtr lpcbMaxSubKeyLen, IntPtr lpcbMaxClassLen, IntPtr lpcValues, IntPtr lpcbMaxValueNameLen,
            IntPtr lpcbMaxValueLen, IntPtr lpcbSecurityDescriptor, out long lpftLastWriteTime);
        [DllImport("advapi32.dll")]
        private static extern int RegCloseKey(IntPtr hKey);
        private static readonly IntPtr HKEY_LOCAL_MACHINE = new IntPtr(unchecked((int)0x80000002));
        private const int KEY_READ = 0x20019;
        private const int KEY_WOW64_64KEY = 0x0100;
        public static DateTime? GetLastWriteTimeUtc(string subKey) {
            IntPtr hKey;
            if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, subKey, 0, KEY_READ | KEY_WOW64_64KEY, out hKey) != 0) { return null; }
            try {
                long ft;
                if (RegQueryInfoKeyW(hKey, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero,
                    IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out ft) != 0) { return null; }
                return DateTime.FromFileTimeUtc(ft);
            } finally { RegCloseKey(hKey); }
        }
    }
}
'@ -ErrorAction Stop
    }
    return [CoMgmt.RegLastWrite]::GetLastWriteTimeUtc($SubKey)
}

function Get-RegistryTreeNewestWriteTimeUtc {
    <# Newest LastWriteTime across a key and all of its sub keys (conservative age estimate). #>
    param([Parameter(Mandatory)][string]$SubKey)

    $root = "HKLM:\$SubKey"
    if (-not (Test-Path -LiteralPath $root)) { return $null }

    $subKeys = @($SubKey)
    $subKeys += Get-ChildItem -LiteralPath $root -Recurse -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Name -replace '^HKEY_LOCAL_MACHINE\\', '' }

    $newest = $null
    foreach ($key in $subKeys) {
        $time = Get-RegistryKeyLastWriteTimeUtc -SubKey $key
        if ($time -and ((-not $newest) -or ($time -gt $newest))) { $newest = $time }
    }
    return $newest
}

function Get-RegistryValueSafe {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    try {
        $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch {
        return $null
    }
}
#endregion

#region Device state
function Get-DeviceJoinState {
    $result = [ordered]@{ AzureAdJoined = $null; DomainJoined = $null; DeviceId = $null; MdmUrl = $null; Source = 'dsregcmd' }
    try {
        $dsreg = & "$env:windir\System32\dsregcmd.exe" /status 2>$null
        $map = @{}
        foreach ($line in $dsreg) {
            if ($line -match '^\s*([A-Za-z0-9 ]+?)\s*:\s*(.*?)\s*$') { $map[$matches[1].Trim()] = $matches[2].Trim() }
        }
        if ($map.ContainsKey('AzureAdJoined')) { $result.AzureAdJoined = ($map['AzureAdJoined'] -eq 'YES') }
        if ($map.ContainsKey('DomainJoined'))  { $result.DomainJoined  = ($map['DomainJoined']  -eq 'YES') }
        if ($map.ContainsKey('DeviceId'))      { $result.DeviceId      = $map['DeviceId'] }
        if ($map.ContainsKey('MdmUrl'))        { $result.MdmUrl        = $map['MdmUrl'] }
    } catch {
        Write-Log "dsregcmd failed: $($_.Exception.Message)" -Level DEBUG
    }

    if ($null -eq $result.AzureAdJoined) {
        $result.Source = 'registry'
        $joinInfo = 'HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo'
        $result.AzureAdJoined = (Test-Path -LiteralPath $joinInfo) -and
            (@(Get-ChildItem -LiteralPath $joinInfo -ErrorAction SilentlyContinue).Count -gt 0)
        try { $result.DomainJoined = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch { }
    }
    return [pscustomobject]$result
}

function Get-ConfigMgrState {
    $result = [ordered]@{
        ClientPresent = $false; ServiceStatus = $null; CoManagementFlags = $null; LogDirectory = $null
        ExpectedWorkloadFlags = $null; WorkloadFlags = $null; AlreadyEnrolledSeen = $false; NotProvisionedSeen = $false
    }
    $service = Get-Service -Name CcmExec -ErrorAction SilentlyContinue
    if ($service) {
        $result.ClientPresent = $true
        $result.ServiceStatus = [string]$service.Status
    }
    $result.CoManagementFlags = Get-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Microsoft\CCM' -Name 'CoManagementFlags'

    $logDir = Get-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Microsoft\CCM\Logging\@Global' -Name 'LogDirectory'
    if (-not $logDir) { $logDir = Join-Path $env:windir 'CCM\Logs' }
    $result.LogDirectory = $logDir

    $logFile = Join-Path $logDir 'CoManagementHandler.log'
    if (Test-Path -LiteralPath $logFile) {
        try {
            $tail = Get-Content -LiteralPath $logFile -Tail 600 -ErrorAction Stop
            foreach ($line in $tail) {
                if ($line -match 'ExpectedWorkloadFlags\D{0,3}(\d+)')         { $result.ExpectedWorkloadFlags = [int]$matches[1] }
                if ($line -match '(?<!Expected)WorkloadFlags\D{0,3}(\d+)')    { $result.WorkloadFlags = [int]$matches[1] }
                if ($line -match 'already enrolled')                            { $result.AlreadyEnrolledSeen = $true }
                if ($line -match 'not provisioned')                             { $result.NotProvisionedSeen = $true }
            }
        } catch {
            Write-Log "Could not read CoManagementHandler.log: $($_.Exception.Message)" -Level DEBUG
        }
    }
    return [pscustomobject]$result
}
#endregion

#region Enrollment inventory
function Get-EnterpriseMgmtTaskCount {
    <# Number of tasks in \Microsoft\Windows\EnterpriseMgmt\<GUID>. 0 = folder missing, $null = unknown. #>
    param([Parameter(Mandatory)][string]$EnrollmentId)
    try {
        $scheduler = New-Object -ComObject 'Schedule.Service'
        $scheduler.Connect()
        try {
            $folder = $scheduler.GetFolder("\Microsoft\Windows\EnterpriseMgmt\$EnrollmentId")
            return [int]$folder.GetTasks(1).Count
        } catch {
            # 0x80070002 = ERROR_FILE_NOT_FOUND -> folder does not exist
            # COM errors arrive wrapped in MethodInvocationException; message text is localized (e.g. German OS)
            $baseHr = $_.Exception.GetBaseException().HResult
            if ($baseHr -eq -2147024894 -or $_.Exception.HResult -eq -2147024894 -or $_.Exception.Message -match '0x80070002') { return 0 }
            Write-Log "Task folder query failed for $EnrollmentId : $($_.Exception.Message)" -Level DEBUG
            return $null
        }
    } catch {
        Write-Log "Task Scheduler COM unavailable: $($_.Exception.Message)" -Level DEBUG
        return $null
    }
}

function Get-HostFromUrlValue {
    <# Extracts the host from a full URL or a bare host name (DiscoveryServiceFullURL is often stored without scheme). #>
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $text = $Value.Trim()
    if ($text -notmatch '^[a-z][a-z0-9+.-]*://') { $text = "https://$text" }
    $uri = $null
    if ([Uri]::TryCreate($text, [UriKind]::Absolute, [ref]$uri) -and $uri.Host) { return $uri.Host.ToLowerInvariant() }
    return (($Value.Trim() -replace '^[a-z][a-z0-9+.-]*://', '') -split '[/:?]')[0].ToLowerInvariant()
}

function Get-MdmEnrollmentInventory {
    param([Parameter(Mandatory)][string]$HostPattern)

    $root = "HKLM:\$script:EnrollmentsRoot"
    if (-not (Test-Path -LiteralPath $root)) { return @() }

    $machineCerts = @(Get-ChildItem -Path 'Cert:\LocalMachine\My' -ErrorAction SilentlyContinue)
    $inventory = @()

    foreach ($key in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
        $id = $key.PSChildName
        if ($id -notmatch $script:GuidRegex) { continue }

        $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
        $discoveryUrl = if ($props.PSObject.Properties['DiscoveryServiceFullURL']) { [string]$props.DiscoveryServiceFullURL } else { $null }
        $discoveryHost = Get-HostFromUrlValue -Value $discoveryUrl
        $aadResource = if ($props.PSObject.Properties['AADResourceID']) { [string]$props.AADResourceID } else { $null }
        $aadResourceHost = Get-HostFromUrlValue -Value $aadResource
        $thumbprint = if ($props.PSObject.Properties['DMPCertThumbprint']) { ([string]$props.DMPCertThumbprint).Trim() } else { $null }
        $certByThumbprint = $false
        if ($thumbprint) { $certByThumbprint = [bool]($machineCerts | Where-Object { $_.Thumbprint -eq $thumbprint }) }

        $inventory += [pscustomobject]@{
            EnrollmentId        = $id
            EnrollmentType      = if ($props.PSObject.Properties['EnrollmentType']) { [int]$props.EnrollmentType } else { $null }
            EnrollmentState     = if ($props.PSObject.Properties['EnrollmentState']) { [int]$props.EnrollmentState } else { $null }
            ProviderId          = if ($props.PSObject.Properties['ProviderID']) { [string]$props.ProviderID } else { $null }
            DiscoveryUrl        = $discoveryUrl
            DiscoveryHost       = $discoveryHost
            AadResourceHost     = $aadResourceHost
            IsIntuneDiscovery   = [bool](($discoveryHost -and $discoveryHost -match $HostPattern) -or ($aadResourceHost -and $aadResourceHost -match $HostPattern))
            HasOmaDmAccount     = Test-Path -LiteralPath "HKLM:\$script:OmaDmAccountsRoot\$id"
            TaskCount           = Get-EnterpriseMgmtTaskCount -EnrollmentId $id
            CertThumbprint      = $thumbprint
            CertByThumbprint    = $certByThumbprint
        }
    }
    return $inventory
}

function Get-MdmDeviceCertificateCount {
    return @(Get-ChildItem -Path 'Cert:\LocalMachine\My' -ErrorAction SilentlyContinue |
        Where-Object { $_.Issuer -match [regex]::Escape($script:MdmCertIssuer) }).Count
}
#endregion

#region Assessment (identical to Detect-BrokenCoManagementEnrollment.ps1)
function Get-CoManagementEnrollmentAssessment {
    param(
        [Parameter(Mandatory)][int]$MinimumAgeMinutes,
        [Parameter(Mandatory)][string]$HostPattern
    )

    $assessment = [ordered]@{
        State = 'Ambiguous'; Reason = ''; BrokenEnrollmentId = $null; AgeMinutes = $null
        CurrentEnrollmentId = $null; Join = $null; ConfigMgr = $null; Enrollments = @(); MdmCertificateCount = 0
    }

    $join = Get-DeviceJoinState
    $assessment.Join = $join
    Write-Log ("Join state ({0}): AzureAdJoined={1} DomainJoined={2} DeviceId={3} MdmUrl={4}" -f $join.Source, $join.AzureAdJoined, $join.DomainJoined, $join.DeviceId, $join.MdmUrl)
    if (-not ($join.AzureAdJoined -and $join.DomainJoined)) {
        $assessment.State = 'NotApplicable'
        $assessment.Reason = 'Device is not Hybrid Entra joined'
        return [pscustomobject]$assessment
    }

    $cm = Get-ConfigMgrState
    $assessment.ConfigMgr = $cm
    Write-Log ("ConfigMgr: ClientPresent={0} Service={1} CoManagementFlags={2} ExpectedWorkloadFlags={3} WorkloadFlags={4} AlreadyEnrolledSeen={5} NotProvisionedSeen={6}" -f `
        $cm.ClientPresent, $cm.ServiceStatus, $cm.CoManagementFlags, $cm.ExpectedWorkloadFlags, $cm.WorkloadFlags, $cm.AlreadyEnrolledSeen, $cm.NotProvisionedSeen)
    if (-not $cm.ClientPresent) {
        $assessment.State = 'NotApplicable'
        $assessment.Reason = 'ConfigMgr client (CcmExec) not installed'
        return [pscustomobject]$assessment
    }
    if ($null -eq $cm.CoManagementFlags -and $null -eq $cm.ExpectedWorkloadFlags) {
        $assessment.State = 'NotApplicable'
        $assessment.Reason = 'No co-management configuration found on ConfigMgr client'
        return [pscustomobject]$assessment
    }

    $assessment.CurrentEnrollmentId = Get-RegistryValueSafe -Path "HKLM:\$script:OmaDmLoggerRoot" -Name 'CurrentEnrollmentId'
    $assessment.MdmCertificateCount = Get-MdmDeviceCertificateCount
    $inventory = @(Get-MdmEnrollmentInventory -HostPattern $HostPattern)
    $assessment.Enrollments = $inventory
    Write-Log ("CurrentEnrollmentId={0} MdmDeviceCertificates={1} EnrollmentKeys={2}" -f $assessment.CurrentEnrollmentId, $assessment.MdmCertificateCount, $inventory.Count)
    foreach ($e in $inventory) {
        Write-Log ("Enrollment {0}: Type={1} State={2} Provider='{3}' Host={4} AadHost={5} Intune={6} OmaDmAccount={7} Tasks={8} CertThumbprint={9} CertPresent={10}" -f `
            $e.EnrollmentId, $e.EnrollmentType, $e.EnrollmentState, $e.ProviderId, $e.DiscoveryHost, $e.AadResourceHost, $e.IsIntuneDiscovery, $e.HasOmaDmAccount, $e.TaskCount, $e.CertThumbprint, $e.CertByThumbprint) -Level DEBUG
    }

    $intuneEnrollments = @($inventory | Where-Object { $_.IsIntuneDiscovery })
    if ($intuneEnrollments.Count -eq 0) {
        $assessment.State = 'Compliant'
        $assessment.Reason = 'No Intune MDM enrollment artifacts present (nothing to clean up)'
        return [pscustomobject]$assessment
    }

    $healthy = @($intuneEnrollments | Where-Object { $_.HasOmaDmAccount -and $_.TaskCount -gt 0 })
    if ($healthy.Count -gt 0) {
        $assessment.State = 'Compliant'
        $assessment.Reason = "Healthy MDM enrollment present ($($healthy[0].EnrollmentId))"
        return [pscustomobject]$assessment
    }

    if ($intuneEnrollments.Count -gt 1) {
        $assessment.State = 'Ambiguous'
        $assessment.Reason = "Multiple Intune enrollment keys without a healthy enrollment ($($intuneEnrollments.EnrollmentId -join ', '))"
        return [pscustomobject]$assessment
    }

    $candidate = $intuneEnrollments[0]
    $symptoms = @()
    if ($candidate.EnrollmentType -ne 6) { $symptoms += "EnrollmentType=$($candidate.EnrollmentType) (expected 6)" }
    if ($candidate.HasOmaDmAccount)      { $symptoms += 'OMADM account key exists' }
    if ($null -eq $candidate.TaskCount)  { $symptoms += 'EnterpriseMgmt task folder state unknown' }
    elseif ($candidate.TaskCount -gt 0)  { $symptoms += "EnterpriseMgmt tasks exist ($($candidate.TaskCount))" }
    if ($candidate.CertByThumbprint)     { $symptoms += 'DMPCertThumbprint certificate present' }
    if ($assessment.MdmCertificateCount -gt 0) { $symptoms += "$($assessment.MdmCertificateCount) MDM device certificate(s) present" }

    if ($symptoms.Count -gt 0) {
        $assessment.State = 'Ambiguous'
        $assessment.Reason = "Enrollment $($candidate.EnrollmentId) is incomplete but does not match the broken pattern: $($symptoms -join '; ')"
        return [pscustomobject]$assessment
    }

    $newestWrite = $null
    foreach ($sub in @("$script:EnrollmentsRoot\$($candidate.EnrollmentId)",
                       "$script:EnrollmentsRoot\Status\$($candidate.EnrollmentId)",
                       "$script:EnrollmentsRoot\Context\$($candidate.EnrollmentId)",
                       "$script:OmaDmLoggerRoot\$($candidate.EnrollmentId)")) {
        $t = Get-RegistryTreeNewestWriteTimeUtc -SubKey $sub
        if ($t -and ((-not $newestWrite) -or ($t -gt $newestWrite))) { $newestWrite = $t }
    }
    if (-not $newestWrite) {
        $assessment.State = 'Ambiguous'
        $assessment.Reason = "Could not determine age of enrollment $($candidate.EnrollmentId)"
        return [pscustomobject]$assessment
    }
    $ageMinutes = [math]::Round(((Get-Date).ToUniversalTime() - $newestWrite).TotalMinutes, 1)
    $assessment.AgeMinutes = $ageMinutes
    Write-Log ("Enrollment {0} newest registry write {1:u} -> age {2} min" -f $candidate.EnrollmentId, $newestWrite, $ageMinutes)
    if ($ageMinutes -lt $MinimumAgeMinutes) {
        $assessment.State = 'Protected'
        $assessment.Reason = "Enrollment $($candidate.EnrollmentId) is only $ageMinutes min old (< $MinimumAgeMinutes); possibly still enrolling"
        return [pscustomobject]$assessment
    }

    $assessment.State = 'NonCompliant'
    $assessment.BrokenEnrollmentId = $candidate.EnrollmentId
    $assessment.Reason = "Broken MDM enrollment $($candidate.EnrollmentId) (Type 6, host $($candidate.DiscoveryHost), no OMADM account, no EnterpriseMgmt tasks, no MDM certificate, age $ageMinutes min)"
    return [pscustomobject]$assessment
}
#endregion

#region Repair
function Test-IsElevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-BrokenEnrollmentRegistryTargets {
    <# The only registry keys this script is allowed to remove, scoped to one GUID. #>
    param([Parameter(Mandatory)][string]$EnrollmentId)
    return @(
        "$script:EnrollmentsRoot\$EnrollmentId",
        "$script:EnrollmentsRoot\Status\$EnrollmentId",
        "$script:EnrollmentsRoot\Context\$EnrollmentId",
        "$script:OmaDmLoggerRoot\$EnrollmentId"
    )
}

function Backup-RegistryKeys {
    <# Exports each existing key with reg.exe. Returns $true only if every export succeeded. #>
    param([Parameter(Mandatory)][string[]]$SubKeys, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$EnrollmentId)

    if (-not (Test-Path -LiteralPath $Destination)) { New-Item -Path $Destination -ItemType Directory -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $allOk = $true

    foreach ($subKey in $SubKeys) {
        if (-not (Test-Path -LiteralPath "HKLM:\$subKey")) { continue }
        $fileName = '{0}_{1}_{2}.reg' -f $stamp, $EnrollmentId, (($subKey -replace '^SOFTWARE\\Microsoft\\', '') -replace '[\\:]', '-')
        $target = Join-Path $Destination $fileName
        & "$env:windir\System32\reg.exe" export "HKLM\$subKey" "$target" /y /reg:64 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $target)) {
            Write-Log "Backed up HKLM\$subKey -> $target"
        } else {
            Write-Log "Backup of HKLM\$subKey failed (reg.exe exit $LASTEXITCODE)" -Level ERROR
            $allOk = $false
        }
    }
    return $allOk
}

function Remove-BrokenEnrollmentArtifacts {
    <# Removes the scoped registry keys and CurrentEnrollmentId (only when it equals the GUID). Returns $true if complete. #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory)][string[]]$SubKeys, [Parameter(Mandatory)][string]$EnrollmentId)

    $complete = $true
    foreach ($subKey in $SubKeys) {
        $psPath = "HKLM:\$subKey"
        if (-not (Test-Path -LiteralPath $psPath)) {
            Write-Log "Not present (skip): HKLM\$subKey" -Level DEBUG
            continue
        }
        if ($PSCmdlet.ShouldProcess("HKLM\$subKey", 'Remove registry key')) {
            try {
                Remove-Item -LiteralPath $psPath -Recurse -Force -ErrorAction Stop
                if (Test-Path -LiteralPath $psPath) { throw 'key still exists after removal' }
                Write-Log "Removed HKLM\$subKey"
            } catch {
                Write-Log "Failed to remove HKLM\$subKey : $($_.Exception.Message)" -Level ERROR
                $complete = $false
            }
        }
    }

    # CurrentEnrollmentId is a value of OMADM\Logger (not of Enrollments)
    $enrollmentsPath = "HKLM:\$script:OmaDmLoggerRoot"
    $current = Get-RegistryValueSafe -Path $enrollmentsPath -Name 'CurrentEnrollmentId'
    if ($null -ne $current) {
        if (([string]$current).Trim().Trim('{', '}') -ieq $EnrollmentId) {
            if ($PSCmdlet.ShouldProcess("HKLM\$script:OmaDmLoggerRoot!CurrentEnrollmentId", "Remove value (= $EnrollmentId)")) {
                try {
                    Remove-ItemProperty -LiteralPath $enrollmentsPath -Name 'CurrentEnrollmentId' -Force -ErrorAction Stop
                    Write-Log "Removed CurrentEnrollmentId ($current)"
                } catch {
                    Write-Log "Failed to remove CurrentEnrollmentId: $($_.Exception.Message)" -Level ERROR
                    $complete = $false
                }
            }
        } else {
            Write-Log "CurrentEnrollmentId='$current' does not equal broken GUID - left untouched"
        }
    }
    return $complete
}

function Test-IsSystem {
    return [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
}

function Invoke-DeviceEnrollerAsSystem {
    <#
        Runs deviceenroller.exe /c /AutoEnrollMDMUsingAADDeviceCredential as SYSTEM and returns its exit code
        ($null on timeout). Device-credential enrollment only works as SYSTEM: started from an admin session
        it fails with "access denied" (event 78) but still exits 0. When the script itself is not SYSTEM
        (manual run by the service desk), a one-time SYSTEM scheduled task is used and removed afterwards.
    #>
    param([Parameter(Mandatory)][string]$EnrollerPath, [int]$TimeoutSeconds = 180)

    $arguments = '/c /AutoEnrollMDMUsingAADDeviceCredential'

    if (Test-IsSystem) {
        Write-Log 'Running as SYSTEM - starting deviceenroller.exe directly'
        $proc = Start-Process -FilePath $EnrollerPath -ArgumentList $arguments -PassThru -WindowStyle Hidden -ErrorAction Stop
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) { return $null }
        return $proc.ExitCode
    }

    $taskName = 'CoMgmtMdmEnrollOnce-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0, 8))
    Write-Log "Not running as SYSTEM ($([Environment]::UserName)) - starting deviceenroller.exe via one-time SYSTEM task '$taskName'"
    $action    = New-ScheduledTaskAction -Execute $EnrollerPath -Argument $arguments
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Principal $principal -Force -ErrorAction Stop | Out-Null
    try {
        Start-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        do {
            Start-Sleep -Seconds 3
            $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' -ErrorAction Stop
            # 267009 (0x41301) = still running, 267011 (0x41303) = not yet run
            $finished = ($info.LastTaskResult -ne 267009) -and ($info.LastTaskResult -ne 267011)
        } while (-not $finished -and (Get-Date) -lt $deadline)
        if (-not $finished) { return $null }
        # LastTaskResult can come back unsigned (e.g. 2149056522) - normalize to a signed Int32 HRESULT
        $value = [int64]$info.LastTaskResult
        if ($value -gt [int]::MaxValue) { $value -= 4294967296 }
        return [int]$value
    } finally {
        Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
    }
}

function Start-MdmAutoEnrollment {
    <# Re-initiates MDM auto-enrollment. Returns $true if at least one mechanism was started successfully. #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([switch]$RestartCcmExec)

    $started = $false

    $policyAuto = Get-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\MDM' -Name 'AutoEnrollMDM'
    $pmAuto     = Get-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\MDM' -Name 'AutoEnrollMDM'
    Write-Log "MDM auto-enrollment policy: GPO AutoEnrollMDM=$policyAuto PolicyManager AutoEnrollMDM=$pmAuto" -Level DEBUG

    $enroller = Join-Path $env:windir 'System32\deviceenroller.exe'
    if (Test-Path -LiteralPath $enroller) {
        if ($PSCmdlet.ShouldProcess('deviceenroller.exe /c /AutoEnrollMDMUsingAADDeviceCredential', 'Start MDM auto-enrollment')) {
            try {
                $result = Invoke-DeviceEnrollerAsSystem -EnrollerPath $enroller -TimeoutSeconds 180
                if ($null -eq $result) {
                    Write-Log 'deviceenroller.exe still running after 180 s - continuing' -Level WARN
                } else {
                    Write-Log ("deviceenroller.exe exited with 0x{0:X8}" -f $result)
                    if ($result -eq -2145910774) { Write-Log 'deviceenroller reports 0x8018000A (already enrolled) - another enrollment record still exists' -Level WARN }
                }
                $started = $true
            } catch {
                Write-Log "deviceenroller.exe failed to start: $($_.Exception.Message)" -Level ERROR
            }
        } else {
            $started = $true
        }
    } else {
        Write-Log 'deviceenroller.exe not found' -Level WARN
    }

    if (Get-Service -Name CcmExec -ErrorAction SilentlyContinue) {
        if ($RestartCcmExec) {
            if ($PSCmdlet.ShouldProcess('CcmExec', 'Restart ConfigMgr client service')) {
                try {
                    Restart-Service -Name CcmExec -Force -ErrorAction Stop
                    Write-Log 'Restarted CcmExec'
                    $started = $true
                } catch {
                    Write-Log "Restart of CcmExec failed: $($_.Exception.Message)" -Level ERROR
                }
            } else { $started = $true }
        } else {
            # Machine Policy Retrieval (0021) + Evaluation (0022) make the CoManagementHandler re-evaluate enrollment
            foreach ($schedule in @('{00000000-0000-0000-0000-000000000021}', '{00000000-0000-0000-0000-000000000022}')) {
                if ($PSCmdlet.ShouldProcess("SMS_Client.TriggerSchedule $schedule", 'Trigger ConfigMgr schedule')) {
                    try {
                        Invoke-CimMethod -Namespace 'root\ccm' -ClassName 'SMS_Client' -MethodName 'TriggerSchedule' -Arguments @{ sScheduleID = $schedule } -ErrorAction Stop | Out-Null
                        Write-Log "Triggered ConfigMgr schedule $schedule"
                        $started = $true
                    } catch {
                        Write-Log "TriggerSchedule $schedule failed: $($_.Exception.Message)" -Level WARN
                    }
                } else { $started = $true }
            }
        }
    }
    return $started
}

function Wait-ForHealthyEnrollment {
    <# Polls for a new OMADM account that belongs to an Intune enrollment key. Returns the GUID or $null. #>
    param([Parameter(Mandatory)][int]$TimeoutSeconds, [Parameter(Mandatory)][string]$HostPattern)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $accounts = Get-ChildItem -LiteralPath "HKLM:\$script:OmaDmAccountsRoot" -ErrorAction SilentlyContinue
        foreach ($account in $accounts) {
            $id = $account.PSChildName
            if ($id -notmatch $script:GuidRegex) { continue }
            $url = Get-RegistryValueSafe -Path "HKLM:\$script:EnrollmentsRoot\$id" -Name 'DiscoveryServiceFullURL'
            $aad = Get-RegistryValueSafe -Path "HKLM:\$script:EnrollmentsRoot\$id" -Name 'AADResourceID'
            foreach ($candidateHost in @((Get-HostFromUrlValue -Value $url), (Get-HostFromUrlValue -Value $aad))) {
                if ($candidateHost -and $candidateHost -match $HostPattern) { return $id }
            }
        }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Seconds 10
    } while ($true)
    return $null
}
#endregion

#region Main
$exitCode = 1
try {
    Initialize-Logging -Path $LogPath
    Write-Log "===== $script:ScriptName start (PID $PID, 64-bit=$([Environment]::Is64BitProcess), User=$([Environment]::UserName), Host=$env:COMPUTERNAME, WhatIf=$WhatIfPreference)"
    Write-Log "Parameters: MinimumEnrollmentAgeMinutes=$MinimumEnrollmentAgeMinutes DiscoveryHostPattern='$DiscoveryHostPattern' BackupPath='$BackupPath' SkipBackup=$SkipBackup RestartConfigMgrClient=$RestartConfigMgrClient VerifyTimeoutSeconds=$VerifyTimeoutSeconds" -Level DEBUG

    if (-not (Test-IsElevated)) {
        Write-Log 'Script must run elevated (SYSTEM or local administrator)' -Level ERROR
        Write-Output 'Error: not elevated'
        $exitCode = 2
    } else {
        $assessment = Get-CoManagementEnrollmentAssessment -MinimumAgeMinutes $MinimumEnrollmentAgeMinutes -HostPattern $DiscoveryHostPattern
        Write-Log "Assessment: $($assessment.State): $($assessment.Reason)"

        switch ($assessment.State) {
            'NonCompliant' {
                $guid = $assessment.BrokenEnrollmentId
                $targets = Get-BrokenEnrollmentRegistryTargets -EnrollmentId $guid
                Write-Log "Remediating broken enrollment $guid (scope: $($targets -join ' | '))" -Level WARN

                $backupOk = $true
                if ($SkipBackup) {
                    Write-Log 'Registry backup skipped (-SkipBackup)' -Level WARN
                } elseif ($WhatIfPreference) {
                    Write-Log "WhatIf: would export registry keys to $BackupPath"
                } else {
                    $backupOk = Backup-RegistryKeys -SubKeys $targets -Destination $BackupPath -EnrollmentId $guid
                }

                if (-not $backupOk) {
                    Write-Output "Error: registry backup failed for $guid - no changes made"
                    $exitCode = 5
                } else {
                    $cleanupOk = Remove-BrokenEnrollmentArtifacts -SubKeys $targets -EnrollmentId $guid
                    if (-not $cleanupOk) {
                        Write-Output "Error: cleanup of enrollment $guid incomplete - see $script:LogFile"
                        $exitCode = 6
                    } else {
                        $triggered = Start-MdmAutoEnrollment -RestartCcmExec:$RestartConfigMgrClient
                        if (-not $triggered) {
                            Write-Output "Warning: enrollment $guid removed but MDM auto-enrollment could not be initiated"
                            $exitCode = 7
                        } elseif ($WhatIfPreference) {
                            Write-Output "WhatIf: would remove broken enrollment $guid and re-initiate MDM auto-enrollment"
                            $exitCode = 0
                        } else {
                            $newId = $null
                            if ($VerifyTimeoutSeconds -gt 0) {
                                Write-Log "Waiting up to $VerifyTimeoutSeconds s for a new MDM enrollment..."
                                $newId = Wait-ForHealthyEnrollment -TimeoutSeconds $VerifyTimeoutSeconds -HostPattern $DiscoveryHostPattern
                            }
                            if ($newId) {
                                Write-Log "New MDM enrollment detected: $newId"
                                Write-Output "Remediated: removed broken enrollment $guid; new enrollment $newId provisioned"
                            } else {
                                Write-Log 'No new enrollment yet - auto-enrollment is asynchronous; detection will re-evaluate on next cycle'
                                Write-Output "Remediated: removed broken enrollment $guid; MDM auto-enrollment initiated (pending)"
                            }
                            $exitCode = 0
                        }
                    }
                }
            }
            'Protected' {
                Write-Output "Skipped: $($assessment.Reason)"
                $exitCode = 4
            }
            'Compliant' {
                Write-Output "$($assessment.State): $($assessment.Reason) - nothing to do"
                $exitCode = 0
            }
            default {
                # Ambiguous / NotApplicable: never modify
                Write-Output "Skipped ($($assessment.State)): $($assessment.Reason)"
                $exitCode = 3
            }
        }
    }
} catch {
    $errorText = "Error: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
    Write-Log $errorText -Level ERROR
    Write-Output $errorText
    $exitCode = 1
} finally {
    Write-Log "===== $script:ScriptName end (exit $exitCode)"
    if ($script:TranscriptStarted) { try { Stop-Transcript | Out-Null } catch { } }
}
if ($ConfigMgrBaseline) { exit 0 }  # ConfigMgr treats non-zero exit as script failure, not non-compliance
exit $exitCode
#endregion
