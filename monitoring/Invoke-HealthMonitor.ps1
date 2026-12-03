<#
.SYNOPSIS
    Basic infrastructure health monitor for the CORP lab. Run ON DC01.

.DESCRIPTION
    Collects facts and evaluates them with LabMonitoring:
      Directory   DC services, SYSVOL/DFSR, dcdiag, DNS (reuses Test-DcHealth.ps1)
      Events      Error-level System events in the last N hours, grouped by
                  provider/ID; known issues are marked and excluded from alerting
      Capacity    C: free space vs thresholds
      FileShares  every configured share exists, points at the right path, has ABE
      Security    built-in privileged groups vs baseline; audit-log folder ACL intact
      Automation  result of the most recent lifecycle run

    Output:
      - console table
      - C:\LabData\reports\health-latest.json (+ a timestamped copy)
      - audit log component 'health': one summary record plus one per non-passing check

    Exit code: 0 Healthy, 1 Degraded, 2 Critical, so a scheduler or monitoring
    agent can alert on it.
#>
[CmdletBinding()]
param([string]$ConfigPath, [switch]$SkipDirectoryChecks, [switch]$PassThru)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module (Join-Path $repo 'modules\LabMonitoring\LabMonitoring.psm1') -Force
Import-Module ActiveDirectory -Verbose:$false
$cfg = if ($ConfigPath) { Get-LabConfig -Path $ConfigPath } else { Get-LabConfig }
$mon = $cfg.Monitoring
$runId = Start-LabRun -Component 'health'
$checks = New-Object System.Collections.Generic.List[object]
function Add-Checks($items) { foreach ($i in @($items)) { if ($i) { $checks.Add($i) } } }
function Invoke-Collector([string]$Category, [string]$Name, [scriptblock]$Body) {
    # A collector that crashes is itself a finding, not a reason to stop monitoring.
    try { Add-Checks (& $Body) }
    catch { Add-Checks (New-LabHealthCheck -Category $Category -Name $Name -Status Fail -Detail "collector error: $($_.Exception.Message)") }
}

# Directory (reuse the DC health gate)
if (-not $SkipDirectoryChecks) {
    Invoke-Collector 'Directory' 'DC health' {
        $dc = & (Join-Path $repo 'infrastructure\diagnostics\Test-DcHealth.ps1') -AsObject -WaitSeconds 60
        foreach ($c in $dc.Checks) {
            $status = if ($c.Pass) { 'Pass' } elseif ($c.Critical) { 'Fail' } else { 'Warn' }
            New-LabHealthCheck -Category 'Directory' -Name $c.Check -Status $status -Detail $c.Detail
        }
    }
}

# Error-level System events
Invoke-Collector 'Events' 'System error events' {
    $since = (Get-Date).AddHours(-$mon.ErrorEventHours)
    $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = $since } -ErrorAction SilentlyContinue)
    if (-not $ev) { return New-LabHealthCheck -Category 'Events' -Name "System errors (last $($mon.ErrorEventHours)h)" -Status Pass -Detail 'none' }
    foreach ($g in ($ev | Group-Object ProviderName, Id)) {
        $first = $g.Group[0]
        New-LabHealthCheck -Category 'Events' -Name "$($first.ProviderName)/$($first.Id)" -Status Warn `
            -Detail ("{0} event(s), last {1:yyyy-MM-dd HH:mm}" -f $g.Count, ($g.Group | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated)
    }
}

# Capacity
Invoke-Collector 'Capacity' 'Disk' {
    $v = Get-Volume -DriveLetter C
    Get-LabDiskCheck -Drive 'C:' -FreePercent (100.0 * $v.SizeRemaining / $v.Size) -WarnBelow $mon.DiskWarnFreePercent -FailBelow $mon.DiskFailFreePercent
}

# File shares
Invoke-Collector 'FileShares' 'Shares' {
    foreach ($s in $cfg.Shares) {
        $want = Join-Path $cfg.ShareRoot $s.Name
        $sh = Get-SmbShare -Name $s.Name -ErrorAction SilentlyContinue
        $status = if (-not $sh) { 'Fail' } elseif ($sh.Path -ne $want -or [string]$sh.FolderEnumerationMode -ne 'AccessBased') { 'Warn' } else { 'Pass' }
        $detail = if ($sh) { "$($sh.Path), ABE=$($sh.FolderEnumerationMode)" } else { 'missing' }
        New-LabHealthCheck -Category 'FileShares' -Name "Share $($s.Name)" -Status $status -Detail $detail
    }
}

# Security: privileged groups vs baseline, audit-log ACL
Invoke-Collector 'Security' 'Privileged groups' {
    $current = @{}
    foreach ($g in $mon.PrivilegedBaseline.Keys) { $current[$g] = @(Get-ADGroupMember -Identity $g | ForEach-Object SamAccountName) }
    Test-LabPrivilegedGroupBaseline -Current $current -Baseline $mon.PrivilegedBaseline
}
Invoke-Collector 'Security' 'Audit log ACL' {
    $acl = Get-Acl (Get-LabLogRoot)
    $ids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
    $ok = $acl.AreAccessRulesProtected -and -not (Compare-Object $ids @('S-1-5-18', 'S-1-5-32-544'))
    New-LabHealthCheck -Category 'Security' -Name 'Audit log folder restricted to SYSTEM + Administrators' `
        -Status $(if ($ok) { 'Pass' } else { 'Fail' }) -Detail ($acl.Access.IdentityReference -join ', ')
}

# Automation: last lifecycle run
Invoke-Collector 'Automation' 'Lifecycle' {
    $logs = @(Get-ChildItem (Join-Path (Get-LabLogRoot) 'lifecycle-*.jsonl') -ErrorAction SilentlyContinue | Sort-Object Name)
    $last = if ($logs) { Get-Content $logs[-1].FullName -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object operation -eq 'RunEnd' | Select-Object -Last 1 }
    if (-not $last) { return New-LabHealthCheck -Category 'Automation' -Name 'Last lifecycle run' -Status Warn -Detail 'no completed run found' }
    $status = if ($last.result -eq 'Success') { 'Pass' } else { 'Warn' }
    New-LabHealthCheck -Category 'Automation' -Name 'Last lifecycle run' -Status $status -Detail "$($last.runId): $($last.result) ($($last.message))"
}

# Evaluate
$final = @(Set-LabKnownIssue -Checks $checks.ToArray() -KnownIssues $mon.KnownIssues)
$overall = Resolve-LabHealthStatus -Checks $final
$report = [ordered]@{
    timestamp = (Get-Date).ToUniversalTime().ToString('o'); runId = $runId; computer = $env:COMPUTERNAME
    overall = $overall
    counts = [ordered]@{ pass = @($final | Where-Object Status -eq 'Pass').Count; warn = @($final | Where-Object Status -eq 'Warn').Count
                         fail = @($final | Where-Object Status -eq 'Fail').Count; knownIssues = @($final | Where-Object KnownIssue).Count }
    checks = $final
}

# Outputs
New-Item -ItemType Directory -Path $mon.ReportRoot -Force | Out-Null
$json = $report | ConvertTo-Json -Depth 5
Set-Content -Path (Join-Path $mon.ReportRoot 'health-latest.json') -Value $json -Encoding UTF8
Set-Content -Path (Join-Path $mon.ReportRoot ('health-{0:yyyyMMdd-HHmmss}.json' -f (Get-Date))) -Value $json -Encoding UTF8
foreach ($c in ($final | Where-Object { $_.Status -ne 'Pass' })) {
    Write-LabLog -Operation 'HealthCheck' -Target $c.Name -Result $(if ($c.Status -eq 'Fail') { 'Failed' } else { 'Warning' }) -Message "$($c.Status): $($c.Detail)" -Quiet
}
Write-LabLog -Operation 'HealthSummary' -Target $env:COMPUTERNAME -Result $(if ($overall -eq 'Healthy') { 'Success' } else { 'Failed' }) `
    -Message $overall -Data $report.counts -Quiet

$final | Sort-Object Category, Name | Format-Table Category, Name, Status, @{ n = 'Detail'; e = { if ($_.KnownIssue) { "KNOWN ISSUE: $($_.Detail)" } else { $_.Detail } } } -AutoSize |
    Out-String -Width 220 | Write-Host
Write-Host ("Overall: {0}  (pass {1}, warn {2}, fail {3}, known issues {4})" -f $overall, $report.counts.pass, $report.counts.warn, $report.counts.fail, $report.counts.knownIssues)
if ($PassThru) { [pscustomobject]$report }
exit $(switch ($overall) { 'Healthy' { 0 } 'Degraded' { 1 } default { 2 } })
