<#
    LabMonitoring - pure health-evaluation logic (no AD or OS calls, so it's unit-testable).

    The collector (monitoring/Invoke-HealthMonitor.ps1) gathers raw facts and turns
    them into check objects with these functions. This module decides what the
    facts MEAN:
      * thresholds          (disk)
      * baseline drift      (privileged group membership)
      * known issues        (accepted conditions that shouldn't page anyone)
      * overall status      Healthy / Degraded / Critical
#>
Set-StrictMode -Version Latest

function New-LabHealthCheck {
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Pass', 'Warn', 'Fail')][string]$Status,
        [string]$Detail = ''
    )
    [pscustomobject]@{ Category = $Category; Name = $Name; Status = $Status; Detail = $Detail; KnownIssue = $null }
}

function Get-LabDiskCheck {
    param([Parameter(Mandatory)][string]$Drive, [Parameter(Mandatory)][double]$FreePercent,
          [double]$WarnBelow = 20, [double]$FailBelow = 10)
    $status = if ($FreePercent -lt $FailBelow) { 'Fail' } elseif ($FreePercent -lt $WarnBelow) { 'Warn' } else { 'Pass' }
    New-LabHealthCheck -Category 'Capacity' -Name "Disk $Drive free space" -Status $status -Detail ('{0:N1}% free' -f $FreePercent)
}

function Test-LabPrivilegedGroupBaseline {
    <#
    .SYNOPSIS One check per group: Fail on any member that isn't in the baseline,
              Warn if an expected member is missing.
    .PARAMETER Current  @{ 'Domain Admins' = @('Administrator', ...) }
    .PARAMETER Baseline same shape, from org-config Monitoring.PrivilegedBaseline
    #>
    param([Parameter(Mandatory)][hashtable]$Current, [Parameter(Mandatory)][hashtable]$Baseline)
    foreach ($g in ($Baseline.Keys | Sort-Object)) {
        $have = @($Current[$g])
        $want = @($Baseline[$g])
        $unexpected = @($have | Where-Object { $want -notcontains $_ })
        $missing    = @($want | Where-Object { $have -notcontains $_ })
        $status = if ($unexpected) { 'Fail' } elseif ($missing) { 'Warn' } else { 'Pass' }
        $detail = @()
        if ($unexpected) { $detail += "UNEXPECTED: $($unexpected -join ', ')" }
        if ($missing)    { $detail += "missing: $($missing -join ', ')" }
        New-LabHealthCheck -Category 'Security' -Name "Privileged group baseline: $g" -Status $status -Detail ($detail -join '; ')
    }
}

function Set-LabKnownIssue {
    <#
    .SYNOPSIS Marks non-passing checks that match a known issue as Pass, keeping the reason.
    .DESCRIPTION A known issue is still visible in the report (KnownIssue = reason), but it
                 no longer drives the overall status. That avoids alert fatigue without hiding
                 the condition.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Checks, [object[]]$KnownIssues = @())
    foreach ($c in $Checks) {
        if ($c.Status -ne 'Pass') {
            $hit = $KnownIssues | Where-Object { "$($c.Name) $($c.Detail)" -like "*$($_.Match)*" } | Select-Object -First 1
            if ($hit) { $c.Status = 'Pass'; $c.KnownIssue = $hit.Reason }
        }
        $c
    }
}

function Resolve-LabHealthStatus {
    <# Any Fail -> Critical; any Warn -> Degraded; otherwise Healthy. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Checks)
    if (@($Checks | Where-Object Status -eq 'Fail').Count) { 'Critical' }
    elseif (@($Checks | Where-Object Status -eq 'Warn').Count) { 'Degraded' }
    else { 'Healthy' }
}

Export-ModuleMember -Function New-LabHealthCheck, Get-LabDiskCheck, Test-LabPrivilegedGroupBaseline,
    Set-LabKnownIssue, Resolve-LabHealthStatus
