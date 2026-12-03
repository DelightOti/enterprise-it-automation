<#
.SYNOPSIS
    Stopwatch for MANUAL onboarding, so the manual-vs-automated comparison uses
    measured times, not estimates. Run interactively AT THE DC01 CONSOLE.

.DESCRIPTION
    For each of -Count employees (E85001+), it shows the HR record and the
    checklist a technician follows by hand, the same work the automation does:
      1. create the account in the right department OU with the HR attributes
      2. set a strong initial password and "must change at next logon"
      3. add the department group (and the role group, if the title needs one)

    You press Enter to START, do the work by typing commands at this console,
    and press Enter to STOP. The script then VERIFIES the account (OU, attributes,
    groups, pwdLastSet = 0). Only verified attempts count; failed ones are recorded
    as failures, which is part of the honest comparison (manual work has an error rate).

    Results go to C:\LabData\reports\benchmark-manual-<timestamp>.json. The
    E85xxx accounts are deleted at the end.

    RETRY: -EmployeeId E85003 -RetryOf <original report file name> re-times only
    the listed employees. The batch is regenerated with the same -Count and seed,
    so each ID maps to the same person as in the original run. Results go to a
    separate benchmark-manual-retry-<timestamp>.json; the original report is
    never modified. Only the retried accounts are deleted afterwards.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 10)][int]$Count = 3,
    [ValidatePattern('^E85\d{3}$')][string[]]$EmployeeId,
    [string]$RetryOf,
    [string]$ReportRoot = 'C:\LabData\reports'
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module (Join-Path $repo 'modules\LabLifecycle\LabLifecycle.psm1') -Force
Import-Module ActiveDirectory -Verbose:$false
$cfg = Get-LabConfig
$people = @(& (Join-Path $repo 'data\New-SyntheticEmployees.ps1') -Count $Count -StartId 85001 -Seed 4242)
$isRetry = [bool]$EmployeeId
if ($isRetry) {
    if (-not $RetryOf) { throw 'A retry needs -RetryOf <original benchmark-manual-*.json file name>.' }
    if (-not (Test-Path (Join-Path $ReportRoot $RetryOf))) { throw "Original report '$RetryOf' not found in $ReportRoot." }
    $unknown = @($EmployeeId | Where-Object { $people.EmployeeId -notcontains $_ })
    if ($unknown) { throw "Not in the generated batch of $Count : $($unknown -join ', ')" }
    $people = @($people | Where-Object { $EmployeeId -contains $_.EmployeeId })
}

# Pre-flight: a leftover account would let the check pass without any manual work.
$existing = @($people | ForEach-Object {
    Get-ADUser -LDAPFilter "(|(employeeID=$($_.EmployeeId))(sAMAccountName=m.$($_.EmployeeId.ToLower())))" })
if ($existing) { throw "Accounts already exist, so the timing wouldn't be fair: $($existing.SamAccountName -join ', '). Remove them first." }

$attempts = foreach ($p in $people) {
    $dept = Get-LabDepartment -Config $cfg -Code $p.Department
    $groups = Get-LabDesiredGroups -Config $cfg -Department $p.Department -Title $p.Title
    $ou = ConvertTo-LabDistinguishedName -Path $dept.OU -DomainDN $cfg.DomainDN
    $sam = "m.$($p.EmployeeId.ToLower())"
    Write-Host "`n=== Manual onboarding $($p.EmployeeId) ===" -ForegroundColor Cyan
    Write-Host "Name: $($p.FirstName) $($p.LastName)   Title: $($p.Title)   Department: $($dept.Name)"
    Write-Host "Use sAMAccountName: $sam    OU: $ou"
    Write-Host "Set: GivenName, Surname, DisplayName, Title, Department='$($dept.Name)', EmployeeID='$($p.EmployeeId)'"
    Write-Host "Password: your own strong initial password (prompt with Read-Host -AsSecureString); must change at next logon"
    Write-Host "Groups: $($groups -join ', ')"
    Read-Host 'Press Enter to START the timer' | Out-Null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Read-Host 'Do the work now (type commands in a second console or after this prompt), then press Enter to STOP' | Out-Null
    $sw.Stop()

    $u = Get-ADUser -LDAPFilter "(sAMAccountName=$sam)" -Properties memberOf, pwdLastSet, Title, Department, employeeID
    $problems = @()
    if (-not $u) { $problems += 'account not found' } else {
        if ((Get-LabParentDN $u.DistinguishedName) -ne $ou) { $problems += 'wrong OU' }
        if ($u.Title -ne $p.Title) { $problems += 'Title' }
        if ($u.Department -ne $dept.Name) { $problems += 'Department' }
        if ($u.employeeID -ne $p.EmployeeId) { $problems += 'EmployeeID' }
        if ($u.pwdLastSet -ne 0) { $problems += 'must-change-password not set' }
        $have = @($u.memberOf | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' })
        $missing = @($groups | Where-Object { $have -notcontains $_ })
        if ($missing) { $problems += "missing groups: $($missing -join ',')" }
    }
    $ok = -not $problems
    Write-Host ("{0} in {1:N1}s {2}" -f $(if ($ok) { 'VERIFIED' } else { 'NOT VERIFIED' }), $sw.Elapsed.TotalSeconds, ($problems -join '; ')) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
    [pscustomobject]@{ employeeId = $p.EmployeeId; seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1); verified = $ok; problems = $problems }
}

foreach ($p in $people) { Get-ADUser -LDAPFilter "(employeeID=$($p.EmployeeId))" | Remove-ADUser -Confirm:$false }
$good = @($attempts | Where-Object verified)
$summary = [ordered]@{
    timestamp = (Get-Date).ToUniversalTime().ToString('o')
    mode = if ($isRetry) { 'retry' } else { 'full' }
    retryOf = $RetryOf
    batch = [ordered]@{ count = $Count; seed = 4242; startId = 85001 }
    attempts = @($attempts)
    verifiedCount = $good.Count; failedCount = @($attempts).Count - $good.Count
    meanVerifiedSeconds = if ($good) { [Math]::Round(($good | Measure-Object seconds -Average).Average, 1) } else { $null }
}
New-Item -ItemType Directory -Path $ReportRoot -Force | Out-Null
$prefix = if ($isRetry) { 'benchmark-manual-retry' } else { 'benchmark-manual' }
$out = Join-Path $ReportRoot ('{0}-{1:yyyyMMdd-HHmmss}.json' -f $prefix, (Get-Date))
$summary | ConvertTo-Json -Depth 4 | Set-Content -Path $out -Encoding UTF8
Write-Host "`nVerified $($good.Count)/$(@($attempts).Count); mean $($summary.meanVerifiedSeconds)s per verified account. Saved $out"
