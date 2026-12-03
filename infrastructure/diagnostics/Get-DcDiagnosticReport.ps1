<#
.SYNOPSIS
    Read-only diagnostic report for a domain controller, focused on explaining
    dcdiag failures (especially the SystemLog test).

.DESCRIPTION
    Run ON the domain controller (elevated). Collects:
      - dcdiag SystemLog test output and a quiet full dcdiag (errors only)
      - Error/critical System log events from the last N hours, grouped
      - Firmware type, Secure Boot state, TPM presence
      - Windows Secure Boot certificate servicing state (2023 CA rollover)
      - Core AD service status

    WHY THE SYSTEMLOG TEST FAILS: dcdiag's SystemLog test doesn't check
    AD itself. It fails if ANY Error-level event appears in the System log in
    the recent window. So the real question is always "which event, and does it
    matter for a domain controller?" This script answers that.

    Changes nothing. Safe to run repeatedly.

.PARAMETER Hours
    How far back to look in the System log. Default 24.

.PARAMETER OutputPath
    Optional JSON output path (inside the VM, e.g. C:\LabReports\dc-diag.json).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Get-DcDiagnosticReport.ps1 -Hours 48
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 720)][int]$Hours = 24,
    [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Section {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body } catch { [pscustomobject]@{ Error = "Section '$Name' failed: $($_.Exception.Message)" } }
}

function Get-RegValue {
    # Returns a registry value or $null if the key/value doesn't exist.
    param([string]$Path, [string]$Name)
    $item = Get-ItemProperty -Path $Path -ErrorAction SilentlyContinue
    if ($item -and $item.PSObject.Properties[$Name]) { $item.$Name } else { $null }
}

# --- dcdiag -------------------------------------------------------------------
function Get-DcDiagSummary {
    # /test:SystemLog reruns just the failing test. /q prints only errors from
    # the full default suite, so empty output there means everything else passed.
    $systemLog = (& dcdiag.exe /test:SystemLog 2>&1) | ForEach-Object { "$_" }
    $quiet     = (& dcdiag.exe /q 2>&1)              | ForEach-Object { "$_" }
    [pscustomobject]@{
        SystemLogTestResult = ($systemLog | Where-Object { $_ -match 'test SystemLog' }) -join ' '
        SystemLogDetail     = ($systemLog | Where-Object { $_ -match 'error event|Event String|An error' } | Select-Object -First 20)
        FullSuiteErrorsOnly = if ($quiet) { $quiet } else { @('(none: all other default tests passed)') }
    }
}

# --- System log errors --------------------------------------------------------
function Get-SystemLogError {
    # Level 1 = Critical, 2 = Error: the levels dcdiag's SystemLog test reacts to.
    $events = Get-WinEvent -FilterHashtable @{
        LogName = 'System'; Level = 1, 2; StartTime = (Get-Date).AddHours(-$Hours)
    } -ErrorAction SilentlyContinue

    if (-not $events) { return }
    $events | Group-Object ProviderName, Id | ForEach-Object {
        $first = $_.Group | Sort-Object TimeCreated | Select-Object -First 1
        $last  = $_.Group | Sort-Object TimeCreated | Select-Object -Last 1
        [pscustomobject]@{
            Provider = $first.ProviderName
            EventId  = $first.Id
            Count    = $_.Count
            First    = $first.TimeCreated.ToString('s')
            Last     = $last.TimeCreated.ToString('s')
            Message  = (($last.Message -split "`r?`n") | Where-Object { $_ } | Select-Object -First 3) -join ' '
        }
    } | Sort-Object Count -Descending
}

# --- Firmware / Secure Boot / TPM --------------------------------------------
function Get-FirmwareSecurityState {
    # Windows sets %firmware_type% at boot: 'Legacy' (BIOS) or 'UEFI'.
    # Secure Boot only exists on UEFI.
    $firmware = if ($env:firmware_type) { $env:firmware_type } else { 'Unknown' }

    # Confirm-SecureBootUEFI throws "not supported on this platform" on BIOS systems.
    $secureBoot = try { if (Confirm-SecureBootUEFI) { 'On' } else { 'Off (UEFI, disabled)' } }
                  catch { "Not available: $($_.Exception.Message)" }

    $tpm = try { $t = Get-Tpm; "Present=$($t.TpmPresent) Ready=$($t.TpmReady)" }
           catch { "Unknown: $($_.Exception.Message)" }

    # Microsoft is replacing the 2011 Secure Boot certificates (which expire in
    # 2026) with 2023 CA certificates. Windows servicing tracks progress here and
    # logs TPM-WMI events (IDs ~1795-1808) when the update can't be applied.
    $svc = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\Servicing'
    [pscustomobject]@{
        Firmware                 = $firmware
        SecureBoot               = $secureBoot
        Tpm                      = $tpm
        SecureBootAvailableUpdates = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot' 'AvailableUpdates'
        UEFICA2023Status         = Get-RegValue $svc 'UEFICA2023Status'
        UEFICA2023Error          = Get-RegValue $svc 'UEFICA2023Error'
    }
}

function Get-SecureBootServicingEvent {
    # Events from the component that applies Secure Boot certificate/DBX updates.
    $events = Get-WinEvent -FilterHashtable @{
        LogName = 'System'; ProviderName = 'Microsoft-Windows-TPM-WMI'; StartTime = (Get-Date).AddDays(-30)
    } -ErrorAction SilentlyContinue
    if (-not $events) { return }
    $events | Group-Object Id | ForEach-Object {
        $last = $_.Group | Sort-Object TimeCreated | Select-Object -Last 1
        [pscustomobject]@{
            EventId = [int]$_.Name
            Level   = $last.LevelDisplayName
            Count   = $_.Count
            Last    = $last.TimeCreated.ToString('s')
            Message = (($last.Message -split "`r?`n") | Where-Object { $_ } | Select-Object -First 2) -join ' '
        }
    }
}

function Get-SecureBootTask {
    # The scheduled task that applies Secure Boot updates at startup/periodically.
    Get-ScheduledTask -TaskPath '\Microsoft\Windows\PI\' -ErrorAction SilentlyContinue |
        Where-Object TaskName -like '*Secure*Boot*' |
        ForEach-Object {
            $info = $_ | Get-ScheduledTaskInfo
            [pscustomobject]@{
                Task           = $_.TaskName
                State          = [string]$_.State
                LastRunTime    = $info.LastRunTime
                LastTaskResult = '0x{0:X8}' -f $info.LastTaskResult
            }
        }
}

# --- Core DC services ---------------------------------------------------------
function Get-DcServiceState {
    'NTDS', 'DNS', 'Kdc', 'Netlogon', 'W32Time', 'DFSR', 'LanmanServer' | ForEach-Object {
        $s = Get-Service -Name $_ -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Service   = $_
            Status    = if ($s) { [string]$s.Status } else { 'Not installed' }
            StartType = if ($s) { [string]$s.StartType } else { '' }
        }
    }
}

# --- Main ---------------------------------------------------------------------
$report = [ordered]@{
    CollectedAt           = (Get-Date).ToString('s')
    Computer              = $env:COMPUTERNAME
    DcDiag                = Invoke-Section 'DcDiag'                { Get-DcDiagSummary }
    SystemLogErrors       = Invoke-Section 'SystemLogErrors'       { Get-SystemLogError }
    FirmwareSecurity      = Invoke-Section 'FirmwareSecurity'      { Get-FirmwareSecurityState }
    SecureBootEvents      = Invoke-Section 'SecureBootEvents'      { Get-SecureBootServicingEvent }
    SecureBootTask        = Invoke-Section 'SecureBootTask'        { Get-SecureBootTask }
    Services              = Invoke-Section 'Services'              { Get-DcServiceState }
}

foreach ($key in $report.Keys) {
    if ($key -in 'CollectedAt', 'Computer') { continue }
    "`n=== $key ==="
    $v = @($report[$key])
    if ($v.Count -eq 0 -or $null -eq $v[0]) { '  (none)'; continue }
    if ($v.Count -gt 1) { $v | Format-Table -AutoSize -Wrap | Out-String -Width 220 }
    else { $v[0] | Format-List | Out-String -Width 220 }
}

if ($OutputPath) {
    $dir = Split-Path $OutputPath -Parent
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $report | ConvertTo-Json -Depth 6 | Set-Content -Path $OutputPath -Encoding UTF8
    "Saved report to $OutputPath"
}
