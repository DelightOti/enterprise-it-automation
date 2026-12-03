<#
.SYNOPSIS
    Read-only domain controller health check. Use it after any reboot, and
    especially after an unclean shutdown, before making changes to AD.

.DESCRIPTION
    Run ON DC01. It waits (up to -WaitSeconds) for the core AD services to start,
    then checks:
      - core services (NTDS, DNS, Netlogon, DFSR, KDC, ADWS, W32Time)
      - whether the last shutdown was unexpected (EventLog 6008)
      - AD database (ESE) crash recovery since boot: NTDS ISAM events
      - SYSVOL: SysvolReady, SYSVOL/NETLOGON shares, the DFSR replicated folder
        state (4 = Normal), and DFSR dirty-shutdown events 2212/2213 since boot
      - dcdiag core tests and the DNS test (pass/fail per test)
      - the guest clock vs a reference time (Kerberos fails beyond 5 minutes of skew)
      - Error-level events since boot in the System, Directory Service and DFS
        Replication logs

    Exits 1 if a check marked "critical" fails.
#>
[CmdletBinding()]
param([int]$WaitSeconds = 300, [datetime]$ReferenceUtc, [switch]$AsObject)

$ErrorActionPreference = 'Stop'
$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
$checks = New-Object System.Collections.Generic.List[object]
function Add-Check($Name, [bool]$Pass, $Detail, [switch]$Critical) {
    $checks.Add([pscustomobject]@{ Check = $Name; Pass = $Pass; Critical = [bool]$Critical; Detail = "$Detail" })
}
function Get-EventsSinceBoot($Log, $Ids, $Provider, [int[]]$Level) {
    $f = @{ LogName = $Log; StartTime = $boot }
    if ($Ids) { $f.Id = $Ids }
    if ($Provider) { $f.ProviderName = $Provider }
    if ($Level) { $f.Level = $Level }
    @(Get-WinEvent -FilterHashtable $f -ErrorAction SilentlyContinue)
}

# 0. Clock skew, measured FIRST so the time the other checks take doesn't count
#    as skew. Kerberos rejects tickets beyond 5 minutes; we flag anything over 120 s.
#    The result includes guest process start-up time, so a few seconds is expected.
if ($PSBoundParameters.ContainsKey('ReferenceUtc')) {
    # A string like '...Z' binds as local time; normalize both sides to UTC.
    $skew = [math]::Round(((Get-Date).ToUniversalTime() - $ReferenceUtc.ToUniversalTime()).TotalSeconds)
    Add-Check 'Clock skew < 120 s vs reference' ([math]::Abs($skew) -lt 120) "$skew s (includes launch latency)" -Critical
}

# 1. Wait for the core services
$core = 'NTDS', 'DNS', 'Netlogon', 'DFSR', 'Kdc', 'ADWS', 'W32Time'
$deadline = (Get-Date).AddSeconds($WaitSeconds)
do {
    $notRunning = @(Get-Service $core | Where-Object Status -ne 'Running')
    if (-not $notRunning) { break }
    Start-Sleep -Seconds 10
} while ((Get-Date) -lt $deadline)
foreach ($s in Get-Service $core) { Add-Check "Service $($s.Name)" ($s.Status -eq 'Running') $s.Status -Critical }

# 2. Previous shutdown
$unexpected = Get-EventsSinceBoot System 6008 'EventLog'
Add-Check 'Previous shutdown was clean' (-not $unexpected) $(if ($unexpected) { $unexpected[0].Message -replace '\s+', ' ' } else { 'no 6008 event' })

# 3. AD database crash recovery (ESE). Recovery events are informational; errors are not.
$ese = Get-EventsSinceBoot 'Directory Service' $null 'NTDS ISAM'
$eseErr = @($ese | Where-Object Level -le 2)
Add-Check 'AD database (ESE) has no errors since boot' ($eseErr.Count -eq 0) ("{0} ESE events ({1} errors); IDs: {2}" -f $ese.Count, $eseErr.Count, (($ese | Select-Object -ExpandProperty Id -Unique) -join ',')) -Critical

# 4. SYSVOL
$ready = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters').SysvolReady
Add-Check 'SysvolReady = 1' ($ready -eq 1) $ready -Critical
$shares = @(Get-SmbShare -Name SYSVOL, NETLOGON -ErrorAction SilentlyContinue).Name
Add-Check 'SYSVOL and NETLOGON shared' ($shares.Count -eq 2) ($shares -join ',') -Critical
$rf = Get-CimInstance -Namespace root\microsoftdfs -ClassName DfsrReplicatedFolderInfo -ErrorAction SilentlyContinue |
      Where-Object ReplicatedFolderName -eq 'SYSVOL Share'
Add-Check 'DFSR SYSVOL state = 4 (Normal)' ($rf -and $rf.State -eq 4) $(if ($rf) { "State=$($rf.State)" } else { 'not found' }) -Critical
$dirty = Get-EventsSinceBoot 'DFS Replication' 2212, 2213
Add-Check 'No DFSR dirty-shutdown events (2212/2213)' (-not $dirty) $(if ($dirty) { ($dirty | ForEach-Object { "$($_.Id)@$($_.TimeCreated)" }) -join '; ' } else { 'none' })
if ($dirty) {
    # 2212 = dirty shutdown detected; 2214 = recovery completed. 2213 = replication
    # stopped and waiting for a manual resume (critical if it's present without a later 2214).
    $recovered = Get-EventsSinceBoot 'DFS Replication' 2214
    Add-Check 'DFSR recovered from dirty shutdown (2214)' ([bool]$recovered) $(if ($recovered) { "2214@$($recovered[0].TimeCreated)" } else { 'no 2214 yet' }) -Critical
}

# 5. dcdiag
$tests = 'Services', 'Advertising', 'NetLogons', 'SysVolCheck', 'KnowsOfRoleHolders', 'RidManager', 'Replications', 'MachineAccount'
$out = (& dcdiag.exe /s:$env:COMPUTERNAME ($tests | ForEach-Object { "/test:$_" })) -join "`n"
foreach ($t in $tests) {
    $m = [regex]::Match($out, "(passed|failed) test $t", 'IgnoreCase')
    Add-Check "dcdiag $t" ($m.Success -and $m.Groups[1].Value -eq 'passed') $(if ($m.Success) { $m.Groups[1].Value } else { 'no result' }) -Critical
}
$dns = (& dcdiag.exe /s:$env:COMPUTERNAME /test:DNS /DnsBasic) -join "`n"
$m = [regex]::Match($dns, '(passed|failed) test DNS', 'IgnoreCase')
Add-Check 'dcdiag DNS (basic)' ($m.Success -and $m.Groups[1].Value -eq 'passed') $(if ($m.Success) { $m.Groups[1].Value } else { 'no result' }) -Critical

# 7. Error-level events since boot (informational: listed, not judged)
$errs = foreach ($log in 'System', 'Directory Service', 'DFS Replication') { Get-EventsSinceBoot $log $null $null 1, 2 }
$summary = @($errs | Group-Object ProviderName, Id | ForEach-Object { "$($_.Name) x$($_.Count)" })

if ($AsObject) { return [pscustomobject]@{ Boot = $boot; Checks = $checks.ToArray(); ErrorEvents = $summary } }

"DC health  (booted $boot)"
foreach ($c in $checks) { '[{0}] {1,-45} {2}' -f $(if ($c.Pass) { 'PASS' } elseif ($c.Critical) { 'FAIL' } else { 'WARN' }), $c.Check, $c.Detail }
"Error-level events since boot: $(if ($summary) { $summary -join '; ' } else { 'none' })"
$bad = @($checks | Where-Object { -not $_.Pass -and $_.Critical })
"{0} checks, {1} critical failures" -f $checks.Count, $bad.Count
if ($bad) { exit 1 }
