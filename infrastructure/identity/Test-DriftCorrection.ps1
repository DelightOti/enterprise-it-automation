<#
.SYNOPSIS
    Proves that drift correction is limited to automation-managed groups.

.DESCRIPTION
    Run ON DC01 as a domain administrator, after Deploy-IdentityFoundation.ps1.

    Injects two manual changes (group objects only; no accounts or credentials):
      A. MANAGED drift:    GG-Managers added to DL-FS-Finance-Modify
         (that group's membership is declared in org-config, so automation owns it)
      B. UNMANAGED change: GG-IT added to GG-Project-Atlas
         (no Members list in org-config, so it's manually approved access)

    Runs Deploy-IdentityFoundation.ps1 in a separate process, then asserts:
      - A was reverted (DL-FS-Finance-Modify is back to exactly GG-Finance)
      - B was left alone (GG-Project-Atlas still contains GG-IT)
      - the deploy run logged exactly one Changed record, for DL-FS-Finance-Modify

    The finally block removes B again (and A, if the deploy didn't). Every
    injection, assertion and cleanup step is written to the audit log
    (component 'drift-test'). Exits 1 if any assertion fails.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module ActiveDirectory -Verbose:$false
$null = Get-LabConfig
$runId = Start-LabRun -Component 'drift-test'
$results = New-Object System.Collections.Generic.List[object]
function Assert-That([string]$Name, [bool]$Pass, [string]$Detail) {
    $results.Add([pscustomobject]@{ Assertion = $Name; Pass = $Pass; Detail = $Detail })
    Write-LabLog -Operation 'DriftAssert' -Target $Name -Result $(if ($Pass) { 'Success' } else { 'Failed' }) -Message $Detail
}
$members = { param($g) @(Get-ADGroupMember $g | ForEach-Object SamAccountName | Sort-Object) }

try {
    # --- Inject
    Add-ADGroupMember DL-FS-Finance-Modify -Members GG-Managers
    Write-LabLog -Operation 'InjectDrift' -Target 'DL-FS-Finance-Modify' -Result Changed -Message '+GG-Managers (managed group)'
    Add-ADGroupMember GG-Project-Atlas -Members GG-IT
    Write-LabLog -Operation 'InjectDrift' -Target 'GG-Project-Atlas' -Result Changed -Message '+GG-IT (unmanaged group)'

    # --- Act: deploy in its own process, so its run/log context is independent.
    # Native stderr must not become a terminating error here; the exit code is checked instead.
    $deploy = Join-Path $repo 'infrastructure\identity\Deploy-IdentityFoundation.ps1'
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $deploy 2>&1 | ForEach-Object { "$_" }
    $deployExit = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $deployRun = ([regex]::Match(($out -join "`n"), 'Run (\d{8}-\d{6}-[0-9a-f]{6})')).Groups[1].Value
    $out | Where-Object { $_ -match '\[(Changed|Failed)' } | ForEach-Object { Write-Host "  deploy> $_" }

    # --- Assert
    $fin = & $members 'DL-FS-Finance-Modify'
    Assert-That 'Managed drift reverted' (($fin -join ',') -eq 'GG-Finance') "DL-FS-Finance-Modify = $($fin -join ',')"
    $atlas = & $members 'GG-Project-Atlas'
    Assert-That 'Unmanaged group untouched' ($atlas -contains 'GG-IT') "GG-Project-Atlas = $($atlas -join ',')"

    $log = Join-Path (Get-LabLogRoot) ('identity-{0:yyyyMMdd}.jsonl' -f (Get-Date))
    $recs = @(Get-Content $log -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object runId -eq $deployRun)
    $changed = @($recs | Where-Object result -eq 'Changed')
    Assert-That 'Deploy changed exactly one object' ($deployRun -and $changed.Count -eq 1 -and $changed[0].target -eq 'DL-FS-Finance-Modify') `
        ("run '$deployRun' exit $deployExit; {0} records; changed: {1}" -f $recs.Count, (($changed | ForEach-Object { "$($_.target) $($_.message)" }) -join '; '))
}
finally {
    # --- Cleanup: restore the pre-test state
    foreach ($pair in @(@('GG-Project-Atlas', 'GG-IT'), @('DL-FS-Finance-Modify', 'GG-Managers'))) {
        if ((& $members $pair[0]) -contains $pair[1]) {
            Remove-ADGroupMember $pair[0] -Members $pair[1] -Confirm:$false
            Write-LabLog -Operation 'CleanupDrift' -Target $pair[0] -Result Changed -Message "-$($pair[1])"
        }
    }
}

Write-Host "`nRun $runId"
$results | Format-Table Assertion, Pass, Detail -AutoSize -Wrap | Out-String -Width 200 | Write-Host
$failed = @($results | Where-Object { -not $_.Pass }).Count
Write-Host ("{0} assertions, {1} passed, {2} failed" -f $results.Count, ($results.Count - $failed), $failed)
if ($failed) { exit 1 }
