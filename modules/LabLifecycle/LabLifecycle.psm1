<#
    LabLifecycle - the PURE decision layer of employee lifecycle automation.

    Nothing in this module touches Active Directory. It takes:
      * HR records (CSV rows),
      * a snapshot of the current AD state (built by the apply layer), and
      * org-config,
    and returns a PLAN: one action per employee (Create / Update / Offboard /
    NoChange / Skip / Conflict / Orphan) with the exact changes. The apply layer
    (automation/Invoke-EmployeeLifecycle.ps1) executes the plan.

    Why plan/apply separation:
      * every decision is unit-testable with plain objects (no AD, no mocks of AD)
      * -WhatIf is just "print the plan"
      * safety guards can inspect the whole plan before anything changes

    Lifecycle rules:
      * Identity key = EmployeeId (stored in AD employeeID). Names can change; IDs can't.
      * Onboard   : Active row, no account -> create in the department OU, add
                    the department and role groups (+ a separate adm-* account if the role requires one).
      * Transfer  : department/title differs -> move OU, swap MANAGED groups only.
                    Unmanaged groups (e.g. GG-Project-Atlas) are preserved.
      * Offboard  : Status=Terminated -> disable, move to the Disabled OU, remove ALL
                    group memberships, disable the adm-* account. Never deleted (audit).
      * Rehire    : Active row for a disabled account -> enable (new password), move back, regroup.
      * Orphan    : account with an employeeID that's missing from the file -> REPORTED,
                    never offboarded. Absence from a feed isn't proof of termination.
#>
Set-StrictMode -Version Latest
if (-not (Get-Command ConvertTo-LabDistinguishedName -ErrorAction SilentlyContinue)) {
    Import-Module (Join-Path $PSScriptRoot '..\LabCommon\LabCommon.psm1') -Global
}

$script:RequiredColumns = 'EmployeeId', 'FirstName', 'LastName', 'Department', 'Title', 'Status', 'StartDate'
$script:NamePattern     = "^[A-Za-z](?:[A-Za-z' -]{0,38}[A-Za-z])?$"
$script:IdPattern       = '^E\d{5}$'
$script:MaxSamLength    = 20      # sAMAccountName limit for user objects

#region Config helpers ---------------------------------------------------------

function Get-LabDepartment {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Code)
    $Config.Departments | Where-Object { $_.Code -eq $Code } | Select-Object -First 1
}

function Get-LabRole {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Department, [Parameter(Mandatory)][string]$Title)
    $Config.Roles | Where-Object { $_.Department -eq $Department -and $_.Title -eq $Title } | Select-Object -First 1
}

function Get-LabManagedGroups {
    <# Groups that lifecycle automation owns: every department group + every group any role grants. #>
    param([Parameter(Mandatory)]$Config)
    @(@($Config.Departments | ForEach-Object { $_.Group }) + @($Config.Roles | ForEach-Object { $_.Groups }) |
      Where-Object { $_ } | Sort-Object -Unique)
}

function Get-LabDesiredGroups {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Department, [Parameter(Mandatory)][string]$Title)
    $d = Get-LabDepartment -Config $Config -Code $Department
    $r = Get-LabRole -Config $Config -Department $Department -Title $Title
    @(@($d.Group) + @($r.Groups) | Where-Object { $_ } | Sort-Object -Unique)
}

#endregion

#region Validation -------------------------------------------------------------

function Test-LabEmployeeRecord {
    <#
    .SYNOPSIS Validates HR rows. Returns @{ Valid = normalized records; Invalid = rows with reasons }.
    .DESCRIPTION Throws if required columns are missing (the whole feed is malformed).
                 Duplicate EmployeeIds invalidate EVERY row with that ID: we can't know which one is right.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records, [Parameter(Mandatory)]$Config)

    if ($Records.Count -gt 0) {
        $cols = @($Records[0].PSObject.Properties.Name)
        $missing = @($script:RequiredColumns | Where-Object { $cols -notcontains $_ })
        if ($missing) { throw "Input is missing required column(s): $($missing -join ', ')" }
    }

    $valid = New-Object System.Collections.Generic.List[object]
    $invalid = New-Object System.Collections.Generic.List[object]
    $rowsById = @{}
    $normalized = for ($i = 0; $i -lt $Records.Count; $i++) {
        $r = $Records[$i]
        $n = [ordered]@{ Row = $i + 2 }     # +2: header is line 1
        foreach ($c in $script:RequiredColumns) { $n[$c] = ([string]$r.$c).Trim() }
        $n.Department = $n.Department.ToUpperInvariant()
        $n.EmployeeId = $n.EmployeeId.ToUpperInvariant()
        $key = $n.EmployeeId
        if ($key) { if (-not $rowsById.ContainsKey($key)) { $rowsById[$key] = @() }; $rowsById[$key] += $n.Row }
        [pscustomobject]$n
    }

    foreach ($n in $normalized) {
        $errors = @()
        if ($n.EmployeeId -notmatch $script:IdPattern)  { $errors += "EmployeeId '$($n.EmployeeId)' must match E + 5 digits" }
        elseif ($rowsById[$n.EmployeeId].Count -gt 1)   { $errors += "Duplicate EmployeeId $($n.EmployeeId) on rows $($rowsById[$n.EmployeeId] -join ',')" }
        if ($n.FirstName -notmatch $script:NamePattern) { $errors += "FirstName '$($n.FirstName)' invalid" }
        if ($n.LastName -notmatch $script:NamePattern)  { $errors += "LastName '$($n.LastName)' invalid" }
        $dept = if ($n.Department) { Get-LabDepartment -Config $Config -Code $n.Department }
        if (-not $dept) { $errors += "Unknown Department '$($n.Department)'" }
        elseif (-not (Get-LabRole -Config $Config -Department $n.Department -Title $n.Title)) {
            $errors += "Title '$($n.Title)' is not a role in $($n.Department)"
        }
        switch -Regex ($n.Status) {
            '^(?i)active$'     { $n.Status = 'Active' }
            '^(?i)terminated$' { $n.Status = 'Terminated' }
            default            { $errors += "Status '$($n.Status)' must be Active or Terminated" }
        }
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($n.StartDate, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$d)) {
            $errors += "StartDate '$($n.StartDate)' must be yyyy-MM-dd"
        }
        if ($errors) { $invalid.Add([pscustomobject]@{ Row = $n.Row; EmployeeId = $n.EmployeeId; Errors = $errors }) }
        else { $valid.Add($n) }
    }
    [pscustomobject]@{ Valid = $valid.ToArray(); Invalid = $invalid.ToArray() }
}

#endregion

#region Account naming ---------------------------------------------------------

function ConvertTo-LabSamBase {
    <# 'José','O''Neil' -> 'jose.oneil' (ASCII letters only, max 20 chars). #>
    param([Parameter(Mandatory)][string]$FirstName, [Parameter(Mandatory)][string]$LastName)
    $clean = {
        param($s)
        $d = $s.Normalize([Text.NormalizationForm]::FormD)
        $ascii = -join ($d.ToCharArray() | Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })
        ($ascii.ToLowerInvariant() -replace '[^a-z]', '')
    }
    $base = '{0}.{1}' -f (& $clean $FirstName), (& $clean $LastName)
    if ($base.Length -gt $script:MaxSamLength) { $base = $base.Substring(0, $script:MaxSamLength) }
    $base.TrimEnd('.')
}

function Get-LabUniqueSamAccountName {
    <# Returns Base, or Base2, Base3 ... (trimmed to fit 20 chars) not in $Taken. Adds the result to $Taken. #>
    param(
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Taken
    )
    $candidate = $Base
    $n = 1
    while ($Taken.Contains($candidate)) {
        $n++
        $suffix = "$n"
        $stem = $Base.Substring(0, [Math]::Min($Base.Length, $script:MaxSamLength - $suffix.Length)).TrimEnd('.')
        $candidate = $stem + $suffix
    }
    [void]$Taken.Add($candidate)
    $candidate
}

function Get-LabAdminSamAccountName {
    param([Parameter(Mandatory)][string]$SamAccountName)
    $stem = $SamAccountName.Substring(0, [Math]::Min($SamAccountName.Length, $script:MaxSamLength - 4))
    "adm-$($stem.TrimEnd('.'))"
}

function New-LabTakenNameSet {
    param([string[]]$Names = @())
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $Names) { if ($n) { [void]$set.Add($n) } }
    , $set
}

#endregion

#region Planning ---------------------------------------------------------------

function Get-LabDesiredAttributes {
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)]$Config)
    $dept = Get-LabDepartment -Config $Config -Code $Record.Department
    [ordered]@{
        GivenName   = $Record.FirstName
        Surname     = $Record.LastName
        DisplayName = "$($Record.FirstName) $($Record.LastName)"
        Title       = $Record.Title
        Department  = $dept.Name
        Company     = $Config.NetBIOS
    }
}

function New-LabPlanItem {
    param([string]$EmployeeId, [string]$Action, [string]$Sam)
    [pscustomobject]@{
        EmployeeId   = $EmployeeId
        Action       = $Action
        SamAccountName = $Sam
        DisplayName  = $null
        TargetOU     = $null
        Attributes   = [ordered]@{}   # Create: all attributes. Update: only the ones that differ.
        Enable       = $false
        Disable      = $false
        Move         = $false
        AddGroups    = @()
        RemoveGroups = @()
        Admin        = $null          # @{ Action; SamAccountName; Enable; Disable; AddGroups; RemoveGroups }
        Changes      = @()            # human-readable summary for logs
    }
}

function Get-LabAdminPlan {
    # Decides what happens to the separate adm-* account.
    param($Role, [bool]$Active, $CurrentAdmin, [string]$UserSam, [System.Collections.Generic.HashSet[string]]$Taken)
    $wants = $Active -and $Role -and $Role.ContainsKey('AdminAccount') -and $Role.AdminAccount
    $desiredGroups = if ($wants) { @($Role.AdminGroups) } else { @() }
    if (-not $CurrentAdmin) {
        if (-not $wants) { return $null }
        $sam = Get-LabAdminSamAccountName $UserSam
        [void]$Taken.Add($sam)
        return [pscustomobject]@{ Action = 'Create'; SamAccountName = $sam; Enable = $true; Disable = $false; AddGroups = $desiredGroups; RemoveGroups = @() }
    }
    $add = @($desiredGroups | Where-Object { $CurrentAdmin.Groups -notcontains $_ })
    $remove = if ($wants) { @($CurrentAdmin.Groups | Where-Object { $desiredGroups -notcontains $_ }) } else { @($CurrentAdmin.Groups) }
    $enable = $wants -and -not $CurrentAdmin.Enabled
    $disable = (-not $wants) -and $CurrentAdmin.Enabled
    if (-not ($add -or $remove -or $enable -or $disable)) { return $null }
    [pscustomobject]@{ Action = $(if ($disable) { 'Disable' } else { 'Update' }); SamAccountName = $CurrentAdmin.SamAccountName
                       Enable = $enable; Disable = $disable; AddGroups = $add; RemoveGroups = $remove }
}

function New-LabLifecyclePlan {
    <#
    .SYNOPSIS Compares validated HR records with an AD snapshot and returns one plan item per employee.
    .PARAMETER Snapshot @{ Users = @{ <EmployeeId> = user }; Admins = @{ <EmployeeId> = user }; Conflicts = @(<EmployeeId>) }
               user = [pscustomobject]@{ EmployeeId; SamAccountName; Enabled; ParentDN; GivenName; Surname;
                                         DisplayName; Title; Department; Company; Groups (names) }
    .PARAMETER TakenNames Every sAMAccountName already in the domain (for collision-free naming).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records,
        [Parameter(Mandatory)]$Snapshot,
        [Parameter(Mandatory)]$Config,
        [string[]]$TakenNames = @()
    )
    $taken    = New-LabTakenNameSet $TakenNames
    $managed  = Get-LabManagedGroups $Config
    $disabled = ConvertTo-LabDistinguishedName -Path $Config.DisabledOU -DomainDN $Config.DomainDN
    $seen     = @{}
    $plan     = New-Object System.Collections.Generic.List[object]

    foreach ($r in $Records) {
        $id = $r.EmployeeId
        $seen[$id] = $true
        if ($Snapshot.Conflicts -contains $id) {
            $p = New-LabPlanItem $id 'Conflict' $null
            $p.Changes = @("More than one AD account has employeeID $id; resolve manually")
            $plan.Add($p); continue
        }
        $cur  = $Snapshot.Users[$id]
        $adm  = $Snapshot.Admins[$id]
        $role = Get-LabRole -Config $Config -Department $r.Department -Title $r.Title

        if ($r.Status -eq 'Terminated') {
            if (-not $cur) {
                $p = New-LabPlanItem $id 'Skip' $null
                $p.Changes = @('Terminated and no account exists')
                $plan.Add($p); continue
            }
            $p = New-LabPlanItem $id 'Offboard' $cur.SamAccountName
            $p.DisplayName = $cur.DisplayName
            $p.TargetOU = $disabled
            if ($cur.Enabled)                 { $p.Disable = $true; $p.Changes += 'disable' }
            if ($cur.ParentDN -ne $disabled)  { $p.Move = $true;    $p.Changes += 'move to Disabled OU' }
            $p.RemoveGroups = @($cur.Groups)
            if ($p.RemoveGroups) { $p.Changes += "remove groups: $($p.RemoveGroups -join ',')" }
            $p.Admin = Get-LabAdminPlan -Role $null -Active $false -CurrentAdmin $adm -UserSam $cur.SamAccountName -Taken $taken
            if ($p.Admin) { $p.Changes += "admin account $($p.Admin.SamAccountName): $($p.Admin.Action.ToLower())" }
            if (-not $p.Changes) { $p.Action = 'NoChange' }
            $plan.Add($p); continue
        }

        # Active
        $dept   = Get-LabDepartment -Config $Config -Code $r.Department
        $ouDN   = ConvertTo-LabDistinguishedName -Path $dept.OU -DomainDN $Config.DomainDN
        $attrs  = Get-LabDesiredAttributes -Record $r -Config $Config
        $groups = Get-LabDesiredGroups -Config $Config -Department $r.Department -Title $r.Title

        if (-not $cur) {
            $sam = Get-LabUniqueSamAccountName -Base (ConvertTo-LabSamBase $r.FirstName $r.LastName) -Taken $taken
            $p = New-LabPlanItem $id 'Create' $sam
            $p.DisplayName = $attrs.DisplayName
            $p.TargetOU = $ouDN
            $p.Attributes = $attrs
            $p.AddGroups = $groups
            $p.Changes = @("create in $($dept.Name)", "groups: $($groups -join ',')")
            $p.Admin = Get-LabAdminPlan -Role $role -Active $true -CurrentAdmin $null -UserSam $sam -Taken $taken
            if ($p.Admin) { $p.Changes += "admin account $($p.Admin.SamAccountName): create" }
            $plan.Add($p); continue
        }

        $p = New-LabPlanItem $id 'Update' $cur.SamAccountName
        $p.DisplayName = $attrs.DisplayName
        $p.TargetOU = $ouDN
        foreach ($k in $attrs.Keys) {
            if ([string]$cur.$k -cne [string]$attrs[$k]) { $p.Attributes[$k] = $attrs[$k]; $p.Changes += "$k '$($cur.$k)' -> '$($attrs[$k])'" }
        }
        if (-not $cur.Enabled)         { $p.Enable = $true; $p.Changes += 'enable (rehire)' }
        if ($cur.ParentDN -ne $ouDN)   { $p.Move = $true;   $p.Changes += "move to $($dept.Name)" }
        $p.AddGroups    = @($groups | Where-Object { $cur.Groups -notcontains $_ })
        $p.RemoveGroups = @($cur.Groups | Where-Object { $managed -contains $_ -and $groups -notcontains $_ })
        if ($p.AddGroups)    { $p.Changes += "add groups: $($p.AddGroups -join ',')" }
        if ($p.RemoveGroups) { $p.Changes += "remove groups: $($p.RemoveGroups -join ',')" }
        $p.Admin = Get-LabAdminPlan -Role $role -Active $true -CurrentAdmin $adm -UserSam $cur.SamAccountName -Taken $taken
        if ($p.Admin) { $p.Changes += "admin account $($p.Admin.SamAccountName): $($p.Admin.Action.ToLower())" }
        if (-not $p.Changes) { $p.Action = 'NoChange' }
        $plan.Add($p)
    }

    # Orphans: managed accounts whose employeeID isn't in the file. Report only.
    foreach ($id in @($Snapshot.Users.Keys | Sort-Object)) {
        if ($seen.ContainsKey($id)) { continue }
        $u = $Snapshot.Users[$id]
        if (-not $u.Enabled) { continue }   # already offboarded; nothing to report
        $p = New-LabPlanItem $id 'Orphan' $u.SamAccountName
        $p.DisplayName = $u.DisplayName
        $p.Changes = @('Active account not present in HR file (reported, not changed)')
        $plan.Add($p)
    }
    $plan.ToArray()
}

function Test-LabPlanSafety {
    <#
    .SYNOPSIS Blocks dangerous runs before anything changes.
    .DESCRIPTION Two circuit breakers:
      1. Too many invalid rows (default > 10%): the feed is probably corrupt.
      2. Too many NEW terminations (default > max(5, 10% of active accounts)): a bad
         export could otherwise disable half the company. Override with -AllowMassOffboard.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [int]$InvalidCount = 0,
        [int]$TotalRows = 0,
        [int]$ActiveAccountCount = 0,
        [int]$MaxInvalidPercent = 10,
        [int]$MaxOffboardCount = -1,
        [switch]$AllowMassOffboard
    )
    $reasons = @()
    $pct = if ($TotalRows) { [Math]::Round(100.0 * $InvalidCount / $TotalRows, 1) } else { 0 }
    if ($pct -gt $MaxInvalidPercent) { $reasons += "Invalid rows $InvalidCount/$TotalRows ($pct%) exceed $MaxInvalidPercent%" }

    $limit = if ($MaxOffboardCount -ge 0) { $MaxOffboardCount } else { [Math]::Max(5, [Math]::Ceiling($ActiveAccountCount * 0.10)) }
    $newTerminations = @($Plan | Where-Object { $_.Action -eq 'Offboard' -and $_.Disable }).Count
    if ($newTerminations -gt $limit -and -not $AllowMassOffboard) {
        $reasons += "$newTerminations new terminations exceed the limit of $limit (use -AllowMassOffboard if intended)"
    }
    [pscustomobject]@{ Safe = -not $reasons; Reasons = $reasons; InvalidPercent = $pct; NewTerminations = $newTerminations; OffboardLimit = $limit }
}

#endregion

Export-ModuleMember -Function Get-LabDepartment, Get-LabRole, Get-LabManagedGroups, Get-LabDesiredGroups,
    Test-LabEmployeeRecord, ConvertTo-LabSamBase, Get-LabUniqueSamAccountName, Get-LabAdminSamAccountName,
    New-LabTakenNameSet, Get-LabDesiredAttributes, New-LabLifecyclePlan, Test-LabPlanSafety
