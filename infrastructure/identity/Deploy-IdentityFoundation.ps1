<#
.SYNOPSIS
    Builds the CORP identity foundation from data/org-config.psd1:
    OUs, security groups, AGDLP nesting, delegated admin rights, and the default
    computer OU.

.DESCRIPTION
    Run ON DC01 as a domain administrator. It's idempotent: rerun it at any time.
    The first run creates objects, and later runs report NoChange unless someone
    changed AD by hand (drift). Supports -WhatIf for a full dry run.

    Order matters, and each step depends on the one before:
      1. OUs          parents first (sorted by depth)
      2. Groups       need their OU
      3. Nesting      needs both groups (DL <- GG, GG-AllStaff <- department GGs)
      4. Delegation   needs the group (its SID goes into the OU's ACL)
      5. redircmp     needs the Workstations OU

    A failure on one object is logged and the run continues. The script exits 1
    if anything failed, so reruns are how you recover.

.EXAMPLE
    Z:\infrastructure\identity\Deploy-IdentityFoundation.ps1 -WhatIf
    Z:\infrastructure\identity\Deploy-IdentityFoundation.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param([string]$ConfigPath)

$ErrorActionPreference = 'Stop'
# .ProviderPath, not .Path: on a UNC share .Path is provider-qualified
# ('Microsoft.PowerShell.Core\FileSystem::\\...'), which external programs reject.
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module (Join-Path $repo 'modules\LabDirectory\LabDirectory.psm1') -Force

$cfg   = if ($ConfigPath) { Get-LabConfig -Path $ConfigPath } else { Get-LabConfig }
$runId = Start-LabRun -Component 'identity'
$wi    = [bool]$WhatIfPreference
$dnOf  = { param($p) ConvertTo-LabDistinguishedName -Path $p -DomainDN $cfg.DomainDN }

Write-Host "Run $runId  (WhatIf=$wi)" -ForegroundColor Cyan

function Invoke-Step {
    # Runs one ensure-call. On an exception it logs Failed and continues.
    param([string]$Operation, [string]$Target, [scriptblock]$Action)
    try { & $Action }
    catch { Write-LabLog -Operation $Operation -Target $Target -Result Failed -Message $_.Exception.Message }
}

# 1. OUs, parents before children
Write-Host "`n== 1. Organizational units" -ForegroundColor Cyan
foreach ($ou in ($cfg.OrganizationalUnits | Sort-Object { ($_.Path -split '/').Count })) {
    Invoke-Step 'EnsureOU' $ou.Path {
        Set-LabOrganizationalUnit -Path $ou.Path -DomainDN $cfg.DomainDN -Description $ou.Description -WhatIf:$wi
    }
}

# 2. Groups
Write-Host "`n== 2. Security groups" -ForegroundColor Cyan
foreach ($g in $cfg.Groups) {
    Invoke-Step 'EnsureGroup' $g.Name {
        $ouDN = & $dnOf $cfg.GroupContainers[$g.Container]
        Set-LabGroup -Name $g.Name -Scope $g.Scope -OuDN $ouDN -Description $g.Description -WhatIf:$wi
    }
}

# 3. Structural nesting (automation owns these memberships exactly)
Write-Host "`n== 3. Group nesting (AGDLP)" -ForegroundColor Cyan
foreach ($g in ($cfg.Groups | Where-Object { $_.ContainsKey('Members') })) {
    Invoke-Step 'EnsureMembers' $g.Name {
        Set-LabGroupMember -Group $g.Name -Members $g.Members -Mode Exact -WhatIf:$wi
    }
}

# 4. Delegated AD permissions
Write-Host "`n== 4. OU delegation" -ForegroundColor Cyan
foreach ($d in $cfg.Delegations) {
    Invoke-Step 'EnsureDelegation' "$($d.Group)@$($d.OU)" {
        Set-LabOuDelegation -OuDN (& $dnOf $d.OU) -Group $d.Group -Template $d.Template -WhatIf:$wi
    }
}

# 5. Default container for new computer accounts
Write-Host "`n== 5. Default computer OU" -ForegroundColor Cyan
Invoke-Step 'DefaultComputerOU' $cfg.DefaultComputerOU {
    Set-LabDefaultComputerContainer -OuDN (& $dnOf $cfg.DefaultComputerOU) -WhatIf:$wi
}

# Summary from this run's audit records
$log = Join-Path (Get-LabLogRoot) ('identity-{0:yyyyMMdd}.jsonl' -f (Get-Date))
$records = @()
if (Test-Path $log) {
    $records = @(Get-Content $log -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.runId -eq $runId })
}
if (-not $records) { Write-Warning "No audit records found for run $runId in $log. Audit logging is broken; investigate before trusting this run."; exit 1 }
Write-Host "`n== Summary (run $runId, log $log)" -ForegroundColor Cyan
$records | Group-Object result | Sort-Object Name | ForEach-Object { '{0,-9} {1}' -f $_.Name, $_.Count }

if ($records | Where-Object { $_.result -eq 'Failed' }) { exit 1 }
