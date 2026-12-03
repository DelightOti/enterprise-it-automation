<#
.SYNOPSIS
    Read-only verification of the identity foundation against data/org-config.psd1.

.DESCRIPTION
    Run ON DC01. It deliberately does NOT use LabDirectory: these checks query AD
    directly, so a bug in the deploy code can't hide itself.

    Prints one PASS/FAIL line per check and exits 1 if any check fails.
    -AsObject returns the results instead (for exporting test evidence).
#>
[CmdletBinding()]
param([string]$ConfigPath, [switch]$AsObject)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory -Verbose:$false
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'data\org-config.psd1' }
$cfg = Import-PowerShellDataFile $ConfigPath

$results = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$Area, [string]$Name, [bool]$Pass, [string]$Detail = '') {
    $results.Add([pscustomobject]@{ Area = $Area; Check = $Name; Pass = $Pass; Detail = $Detail })
}
function ConvertTo-DN([string]$Path) {
    $p = @($Path -split '/'); [array]::Reverse($p)
    (($p | ForEach-Object { "OU=$_" }) -join ',') + ",$($cfg.DomainDN)"
}

# OUs exist and are protected from accidental deletion
foreach ($ou in $cfg.OrganizationalUnits) {
    $dn = ConvertTo-DN $ou.Path
    $o = Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$dn'" -Properties ProtectedFromAccidentalDeletion
    Add-Check 'OU' $ou.Path ([bool]$o -and $o.ProtectedFromAccidentalDeletion) $(if (-not $o) { 'missing' } elseif (-not $o.ProtectedFromAccidentalDeletion) { 'not protected' })
}

# Groups exist with the right scope, category and location
foreach ($g in $cfg.Groups) {
    $ad = Get-ADGroup -Filter "SamAccountName -eq '$($g.Name)'"
    $wantOU = ConvertTo-DN $cfg.GroupContainers[$g.Container]
    $ok = $ad -and [string]$ad.GroupScope -eq $g.Scope -and [string]$ad.GroupCategory -eq 'Security' -and
          $ad.DistinguishedName.EndsWith(",$wantOU")
    $detail = if ($ad) { "$($ad.GroupScope)/$($ad.GroupCategory) in $($ad.DistinguishedName.Substring($ad.DistinguishedName.IndexOf(',')+1))" } else { 'missing' }
    Add-Check 'Group' $g.Name $ok $detail
}

# Nesting matches exactly
foreach ($g in ($cfg.Groups | Where-Object { $_.ContainsKey('Members') })) {
    $actual = @(Get-ADGroupMember $g.Name -ErrorAction SilentlyContinue | ForEach-Object SamAccountName | Sort-Object)
    $want   = @($g.Members | Sort-Object)
    Add-Check 'Nesting' "$($g.Name) <- $($want -join ',')" (-not (Compare-Object $actual $want)) "actual: $($actual -join ',')"
}

# AGDLP rule: DL groups contain only groups, never users
foreach ($g in ($cfg.Groups | Where-Object { $_.Scope -eq 'DomainLocal' })) {
    $users = @(Get-ADGroupMember $g.Name -ErrorAction SilentlyContinue | Where-Object objectClass -ne 'group')
    Add-Check 'AGDLP' "$($g.Name) has no direct user members" ($users.Count -eq 0) ($users.SamAccountName -join ',')
}

# Delegations: the group has explicit Allow ACEs on the OU
foreach ($d in $cfg.Delegations) {
    $dn  = ConvertTo-DN $d.OU
    $aces = @((Get-Acl "AD:\$dn").Access | Where-Object { -not $_.IsInherited -and $_.IdentityReference -eq "$($cfg.NetBIOS)\$($d.Group)" })
    $ok = switch ($d.Template) {
        'FullControl'           { [bool]($aces | Where-Object { $_.ActiveDirectoryRights -match 'GenericAll' }) }
        'HelpdeskPasswordReset' { ($aces | Where-Object { $_.ActiveDirectoryRights -match 'ExtendedRight' }).Count -ge 1 -and
                                  ($aces | Where-Object { $_.ActiveDirectoryRights -match 'WriteProperty' }).Count -ge 2 }
    }
    Add-Check 'Delegation' "$($d.Group) $($d.Template) on $($d.OU)" $ok "$($aces.Count) explicit ACEs"
}

# Least privilege: no lab-managed group is nested in a built-in admin group
foreach ($priv in 'Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators', 'Account Operators') {
    $bad = @(Get-ADGroupMember $priv -Recursive -ErrorAction SilentlyContinue |
             Where-Object { $_.distinguishedName -like "*OU=Corp,$($cfg.DomainDN)" })
    Add-Check 'Privilege' "No Corp objects in $priv" ($bad.Count -eq 0) ($bad.SamAccountName -join ',')
}

# Default computer container
$cc = (Get-ADDomain).ComputersContainer
Add-Check 'Computers' 'Default computer container' ($cc -eq (ConvertTo-DN $cfg.DefaultComputerOU)) $cc

if ($AsObject) { return $results }
foreach ($r in $results) {
    $tag = if ($r.Pass) { 'PASS' } else { 'FAIL' }
    $color = if ($r.Pass) { 'Green' } else { 'Red' }
    Write-Host ('[{0}] {1,-10} {2}' -f $tag, $r.Area, $r.Check) -ForegroundColor $color -NoNewline
    if (-not $r.Pass -and $r.Detail) { Write-Host "  ($($r.Detail))" -ForegroundColor DarkGray } else { Write-Host '' }
}
$failed = @($results | Where-Object { -not $_.Pass }).Count
Write-Host ("`n{0} checks, {1} passed, {2} failed" -f $results.Count, ($results.Count - $failed), $failed)
if ($failed) { exit 1 }
