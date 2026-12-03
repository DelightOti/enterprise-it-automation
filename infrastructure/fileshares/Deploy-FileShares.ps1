<#
.SYNOPSIS
    Creates the departmental file shares from org-config: folders, exact NTFS
    ACLs, and SMB shares with Access-Based Enumeration. Idempotent; supports -WhatIf.

.DESCRIPTION
    Run ON DC01 (elevated), after Deploy-IdentityFoundation.ps1 (it needs the DL groups).

    Permission model (AGDLP ends here):
      SMB share permission  Administrators: Full, Authenticated Users: Change  (deliberately broad)
      NTFS on each share    inheritance OFF; SYSTEM + Administrators Full;
                            DL-FS-<Share>-Modify : Modify; DL-FS-<Share>-Read : Read & Execute
      Share root C:\Shares  inheritance OFF; SYSTEM + Administrators only

    NTFS is the single place access is decided. The effective network access is
    the more restrictive of share and NTFS, and Change at the share layer means
    no user can alter permissions or take ownership over the network.

    Lab trade-off: the shares live on the domain controller because the lab has
    one server. In production, file services run on a separate member server:
    every extra service on a DC widens the attack surface of the most critical host.
#>
[CmdletBinding(SupportsShouldProcess)]
param([string]$ConfigPath)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module (Join-Path $repo 'modules\LabDirectory\LabDirectory.psm1') -Force

$cfg   = if ($ConfigPath) { Get-LabConfig -Path $ConfigPath } else { Get-LabConfig }
$runId = Start-LabRun -Component 'fileshares'
$wi    = [bool]$WhatIfPreference
Write-Host "File shares run $runId  (WhatIf=$wi)" -ForegroundColor Cyan

function Invoke-Step([string]$Operation, [string]$Target, [scriptblock]$Action) {
    try { & $Action } catch { Write-LabLog -Operation $Operation -Target $Target -Result Failed -Message $_.Exception.Message }
}

# Root: administrators only (users reach the data through the shares, never through C:\Shares itself)
Invoke-Step 'EnsureFolderAcl' $cfg.ShareRoot { Set-LabFolderAcl -Path $cfg.ShareRoot -WhatIf:$wi }

foreach ($s in $cfg.Shares) {
    $path = Join-Path $cfg.ShareRoot $s.Name
    Invoke-Step 'EnsureFolderAcl' $path { Set-LabFolderAcl -Path $path -Modify $s.Modify -Read $s.Read -WhatIf:$wi }
    Invoke-Step 'EnsureShare' $s.Name {
        if ($wi -and -not (Test-Path $path)) {
            Write-LabLog -Operation 'EnsureShare' -Target $s.Name -Result WhatIf -Message "Would create -> $path"
        } else {
            Set-LabSmbShare -Name $s.Name -Path $path -Description "CORP $($s.Name) department share" -WhatIf:$wi
        }
    }
}

$log = Join-Path (Get-LabLogRoot) ('fileshares-{0:yyyyMMdd}.jsonl' -f (Get-Date))
$records = @(Get-Content $log -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object runId -eq $runId)
Write-Host "`n== Summary (run $runId)" -ForegroundColor Cyan
$records | Group-Object result | Sort-Object Name | ForEach-Object { '{0,-9} {1}' -f $_.Name, $_.Count }
if ($records | Where-Object result -eq 'Failed') { exit 1 }
