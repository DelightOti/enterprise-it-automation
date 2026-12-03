<#
.SYNOPSIS
    Reconciles Active Directory with an HR employee CSV: onboarding, transfers,
    offboarding and rehires in one idempotent run.

.DESCRIPTION
    Run ON DC01 as a domain administrator (or an account in GG-Admin-IdentityOps).

      1. VALIDATE   every row (schema, ID format, names, department/title, status,
                    date, duplicate IDs). Invalid rows are logged and skipped.
      2. SNAPSHOT   managed accounts (employeeID set) under OU=Corp and OU=Admin.
      3. PLAN       the pure LabLifecycle module decides one action per employee.
      4. SAFETY     circuit breakers: too many invalid rows, or too many new
                    terminations, stop the run before ANY change (exit 2).
      5. APPLY      each employee in its own try/catch. One failure doesn't stop
                    the rest; a rerun picks up whatever is left (each step is "ensure").

    Every decision and change is written to C:\LabData\logs\lifecycle-*.jsonl
    with the run ID. Initial passwords are random SecureStrings that nobody sees.
    Accounts must change their password at first logon, and the helpdesk issues
    the first credential through its delegated reset right.

    Exit codes: 0 success, 1 one or more employees failed, 2 blocked (validation/safety).

.EXAMPLE
    .\Invoke-EmployeeLifecycle.ps1 -WhatIf                 # dry run: print the plan
    .\Invoke-EmployeeLifecycle.ps1                         # apply data\employees.csv
    .\Invoke-EmployeeLifecycle.ps1 -CsvPath .\hr.csv -AllowMassOffboard
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvPath,
    [string]$ConfigPath,
    [ValidateRange(0, 100)][int]$MaxInvalidPercent = 10,
    [int]$MaxOffboardCount = -1,
    [switch]$AllowMassOffboard,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module (Join-Path $repo 'modules\LabLifecycle\LabLifecycle.psm1') -Force
Import-Module ActiveDirectory -Verbose:$false
if (-not $CsvPath) { $CsvPath = Join-Path $repo 'data\employees.csv' }

$cfg   = if ($ConfigPath) { Get-LabConfig -Path $ConfigPath } else { Get-LabConfig }
$runId = Start-LabRun -Component 'lifecycle'
$wi    = [bool]$WhatIfPreference
$dn    = { param($p) ConvertTo-LabDistinguishedName -Path $p -DomainDN $cfg.DomainDN }
$corpDN  = & $dn 'Corp'
$adminDN = & $dn 'Admin/Accounts'
$sw = [Diagnostics.Stopwatch]::StartNew()

Write-Host "Lifecycle run $runId  (WhatIf=$wi)  input: $CsvPath" -ForegroundColor Cyan
Write-LabLog -Operation 'RunStart' -Target $CsvPath -Result Info -Quiet -Data @{
    whatIf = $wi; csvSha256 = (Get-FileHash $CsvPath -Algorithm SHA256).Hash }

function Exit-Run([int]$Code, $Summary) {
    Write-LabLog -Operation 'RunEnd' -Result $(if ($Code -eq 0) { 'Success' } else { 'Failed' }) -Quiet `
        -Message "exit $Code" -Data $Summary
    if ($PassThru) { [pscustomobject]$Summary }
    exit $Code
}

# --- 1. Validate --------------------------------------------------------------
try {
    $rows = @(Import-Csv -Path $CsvPath)
    $v = Test-LabEmployeeRecord -Records $rows -Config $cfg
} catch {
    Write-LabLog -Operation 'ValidateInput' -Target $CsvPath -Result Failed -Message $_.Exception.Message
    Exit-Run 2 @{ runId = $runId; blocked = $true; reason = $_.Exception.Message }
}
foreach ($bad in $v.Invalid) {
    Write-LabLog -Operation 'ValidateRecord' -Target "row $($bad.Row) $($bad.EmployeeId)" -Result Failed -Message ($bad.Errors -join '; ')
}

# --- 2. Snapshot --------------------------------------------------------------
$props = 'employeeID', 'memberOf', 'givenName', 'sn', 'displayName', 'title', 'department', 'company'
function ConvertTo-SnapshotUser($u) {
    [pscustomobject]@{
        EmployeeId = $u.employeeID; SamAccountName = $u.SamAccountName; Enabled = $u.Enabled
        ParentDN = Get-LabParentDN $u.DistinguishedName
        GivenName = $u.GivenName; Surname = $u.Surname; DisplayName = $u.DisplayName
        Title = $u.Title; Department = $u.Department; Company = $u.Company
        Groups = @($u.memberOf | ForEach-Object { if ($_ -match '^CN=((?:[^,\\]|\\.)+),') { $Matches[1] -replace '\\(.)', '$1' } } | Sort-Object)
    }
}
$snapshot = @{ Users = @{}; Admins = @{}; Conflicts = @() }
foreach ($scope in @(@{ Base = $corpDN; Key = 'Users' }, @{ Base = $adminDN; Key = 'Admins' })) {
    $found = @(Get-ADUser -LDAPFilter '(employeeID=*)' -SearchBase $scope.Base -Properties $props)
    foreach ($grp in ($found | Group-Object employeeID)) {
        if ($grp.Count -gt 1) { $snapshot.Conflicts += $grp.Name; continue }
        $snapshot[$scope.Key][$grp.Name] = ConvertTo-SnapshotUser $grp.Group[0]
    }
}
# sAMAccountName is unique across users, groups and computers, so collect all of them.
$taken = @(Get-ADObject -LDAPFilter '(sAMAccountName=*)' -Properties sAMAccountName | ForEach-Object sAMAccountName)

# --- 3. Plan + 4. Safety ------------------------------------------------------
$plan = @(New-LabLifecyclePlan -Records $v.Valid -Snapshot $snapshot -Config $cfg -TakenNames $taken)
$activeCount = @($snapshot.Users.Values | Where-Object Enabled).Count
$safety = Test-LabPlanSafety -Plan $plan -InvalidCount $v.Invalid.Count -TotalRows $rows.Count `
    -ActiveAccountCount $activeCount -MaxInvalidPercent $MaxInvalidPercent -MaxOffboardCount $MaxOffboardCount `
    -AllowMassOffboard:$AllowMassOffboard

$planCounts = [ordered]@{}
$plan | Group-Object Action | Sort-Object Name | ForEach-Object { $planCounts[$_.Name] = $_.Count }
Write-Host ("Rows {0}: valid {1}, invalid {2}.  Plan: {3}" -f $rows.Count, $v.Valid.Count, $v.Invalid.Count,
    (($planCounts.GetEnumerator() | ForEach-Object { "$($_.Key) $($_.Value)" }) -join ', '))

if (-not $safety.Safe) {
    foreach ($r in $safety.Reasons) { Write-LabLog -Operation 'SafetyCheck' -Target $CsvPath -Result Failed -Message $r }
    Write-Host 'BLOCKED: no changes were made.' -ForegroundColor Red
    Exit-Run 2 @{ runId = $runId; blocked = $true; reason = ($safety.Reasons -join '; '); plan = $planCounts }
}

# --- 5. Apply -----------------------------------------------------------------
function Set-Groups([string]$Sam, [string[]]$Add, [string[]]$Remove) {
    foreach ($g in $Add)    { Add-ADGroupMember -Identity $g -Members $Sam }
    foreach ($g in $Remove) { Remove-ADGroupMember -Identity $g -Members $Sam -Confirm:$false }
}

function Invoke-AdminPlan($a, $p) {
    if (-not $a) { return }
    if ($a.Action -eq 'Create') {
        New-ADUser -Name $a.SamAccountName -SamAccountName $a.SamAccountName -UserPrincipalName "$($a.SamAccountName)@$($cfg.DnsDomain)" `
            -Path $adminDN -DisplayName "$($p.DisplayName) (admin)" -EmployeeID $p.EmployeeId `
            -Description "Privileged account of $($p.SamAccountName)" -AccountPassword (New-LabRandomPassword) `
            -Enabled $true -ChangePasswordAtLogon $true
    } else {
        if ($a.Disable) { Disable-ADAccount -Identity $a.SamAccountName }
        if ($a.Enable) {
            Set-ADAccountPassword -Identity $a.SamAccountName -Reset -NewPassword (New-LabRandomPassword)
            Enable-ADAccount -Identity $a.SamAccountName
            Set-ADUser -Identity $a.SamAccountName -ChangePasswordAtLogon $true
        }
    }
    Set-Groups $a.SamAccountName $a.AddGroups $a.RemoveGroups
}

function Invoke-PlanItem($p) {
    $sam = $p.SamAccountName
    switch ($p.Action) {
        'Create' {
            $a = $p.Attributes
            New-ADUser -Name $sam -SamAccountName $sam -UserPrincipalName "$sam@$($cfg.DnsDomain)" -Path $p.TargetOU `
                -GivenName $a.GivenName -Surname $a.Surname -DisplayName $a.DisplayName -Title $a.Title `
                -Department $a.Department -Company $a.Company -EmployeeID $p.EmployeeId `
                -AccountPassword (New-LabRandomPassword) -Enabled $true -ChangePasswordAtLogon $true
            Set-Groups $sam $p.AddGroups @()
        }
        'Update' {
            if ($p.Attributes.Count) {
                $attrs = @{}; foreach ($k in $p.Attributes.Keys) { $attrs[$k] = $p.Attributes[$k] }
                Set-ADUser -Identity $sam @attrs
            }
            if ($p.Enable) {
                # Rehire: never revive the old credential.
                Set-ADAccountPassword -Identity $sam -Reset -NewPassword (New-LabRandomPassword)
                Enable-ADAccount -Identity $sam
                Set-ADUser -Identity $sam -ChangePasswordAtLogon $true -Clear description
            }
            if ($p.Move) { Move-ADObject -Identity (Get-ADUser $sam).DistinguishedName -TargetPath $p.TargetOU }
            Set-Groups $sam $p.AddGroups $p.RemoveGroups
        }
        'Offboard' {
            # Cut access first, then clean up.
            if ($p.Disable) {
                Disable-ADAccount -Identity $sam
                Set-ADAccountPassword -Identity $sam -Reset -NewPassword (New-LabRandomPassword)
                Set-ADUser -Identity $sam -Description ("Offboarded {0:yyyy-MM-dd} by lifecycle run {1}" -f (Get-Date), $runId)
            }
            Set-Groups $sam @() $p.RemoveGroups
            if ($p.Move) { Move-ADObject -Identity (Get-ADUser $sam).DistinguishedName -TargetPath $p.TargetOU }
        }
    }
    Invoke-AdminPlan $p.Admin $p
}

$results = New-Object System.Collections.Generic.List[object]
foreach ($p in $plan) {
    $target = "$($p.EmployeeId) $($p.SamAccountName)".Trim()
    $msg = $p.Changes -join '; '
    $result = switch ($p.Action) {
        'NoChange' { 'NoChange' }
        'Skip'     { 'Skipped' }
        'Orphan'   { 'Skipped' }
        'Conflict' { 'Failed' }
        default {
            if ($PSCmdlet.ShouldProcess($target, "$($p.Action): $msg")) {
                try { Invoke-PlanItem $p; 'Changed' }
                catch { $msg = "$msg | ERROR: $($_.Exception.Message)"; 'Failed' }
            } else { 'WhatIf' }
        }
    }
    Write-LabLog -Operation $p.Action -Target $target -Result $result -Message $msg -Quiet:($result -eq 'NoChange')
    $results.Add([pscustomobject]@{ EmployeeId = $p.EmployeeId; Action = $p.Action; Result = $result })
}

$sw.Stop()
$resultCounts = [ordered]@{}
$results | Group-Object Result | Sort-Object Name | ForEach-Object { $resultCounts[$_.Name] = $_.Count }
Write-Host ("Done in {0:N1}s. Results: {1}" -f $sw.Elapsed.TotalSeconds,
    (($resultCounts.GetEnumerator() | ForEach-Object { "$($_.Key) $($_.Value)" }) -join ', ')) -ForegroundColor Cyan

$failed = [int]$resultCounts['Failed'] + $v.Invalid.Count
# Invalid input rows also exit 1, so a scheduler or CI notices bad HR data.
Exit-Run $(if ($failed -gt 0) { 1 } else { 0 }) ([ordered]@{
    runId = $runId; whatIf = $wi; seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
    rows = $rows.Count; valid = $v.Valid.Count; invalid = $v.Invalid.Count
    plan = $planCounts; results = $resultCounts; failedTotal = $failed; blocked = $false
})
