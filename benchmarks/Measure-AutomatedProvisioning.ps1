<#
.SYNOPSIS
    Times automated provisioning at several batch sizes. Run ON DC01.

.DESCRIPTION
    For each size N (default 10, 50, 100) it uses synthetic employees E80001+:
      1. onboard N      (lifecycle run: create accounts and groups)
      2. rerun          (idempotency: expect N x NoChange)
      3. offboard N     (Status=Terminated, -AllowMassOffboard)
      4. cleanup        (delete the E8xxxx accounts; timed separately, not a lifecycle operation)

    Each phase is timed with a Stopwatch around the real script, and the run's own
    result counts are checked, so a fast but wrong run can't produce a number.
    Results go to C:\LabData\reports\benchmark-automated-<timestamp>.json.

    Numbers depend on this environment (VirtualBox on Windows Hypervisor Platform,
    2 vCPU, 2.5 GB RAM, single DC), which the report records.
#>
[CmdletBinding()]
param([int[]]$Sizes = @(10, 50, 100), [string]$ReportRoot = 'C:\LabData\reports')

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
Import-Module ActiveDirectory -Verbose:$false
$lifecycle = Join-Path $repo 'automation\Invoke-EmployeeLifecycle.ps1'
$generator = Join-Path $repo 'data\New-SyntheticEmployees.ps1'
$work = Join-Path $env:TEMP "bench-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Path $work | Out-Null

function Remove-BenchAccounts { Get-ADUser -LDAPFilter '(employeeID=E8*)' | Remove-ADUser -Confirm:$false }
function Invoke-Timed([string]$Csv, [hashtable]$Extra = @{}) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $global:LASTEXITCODE = 0
    $s = & $lifecycle -CsvPath $Csv -PassThru @Extra 6>$null
    $sw.Stop()
    [pscustomobject]@{ Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2); Exit = $LASTEXITCODE; Summary = $s }
}
function Assert-Count($Phase, $Summary, [string]$Result, [int]$Expected) {
    $got = [int]$Summary.results[$Result]
    if ($got -ne $Expected) { throw "$Phase : expected $Expected x $Result, got $got. Benchmark aborted (result not trustworthy)." }
}

$cs = Get-CimInstance Win32_ComputerSystem
$env_ = [ordered]@{
    computer = $env:COMPUTERNAME; os = (Get-CimInstance Win32_OperatingSystem).Caption
    vCPU = $cs.NumberOfLogicalProcessors; ramGB = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    hypervisor = 'VirtualBox 7.2 on Windows Hypervisor Platform (nested under VBS)'
    existingManagedAccounts = @(Get-ADUser -LDAPFilter '(employeeID=E1*)').Count
}

Remove-BenchAccounts
$results = foreach ($n in $Sizes) {
    Write-Host "== N = $n" -ForegroundColor Cyan
    $csv = Join-Path $work "bench-$n.csv"
    & $generator -Count $n -StartId 80001 -Seed (1000 + $n) -OutputPath $csv
    $term = Join-Path $work "bench-$n-term.csv"
    Import-Csv $csv | ForEach-Object { $_.Status = 'Terminated'; $_ } | Export-Csv $term -NoTypeInformation -Encoding UTF8

    try {
        $create = Invoke-Timed $csv;                                    Assert-Count 'onboard' $create.Summary 'Changed' $n
        $rerun  = Invoke-Timed $csv;                                    Assert-Count 'rerun' $rerun.Summary 'NoChange' $n
        $off    = Invoke-Timed $term @{ AllowMassOffboard = $true };    Assert-Count 'offboard' $off.Summary 'Changed' $n
    } finally {
        $sw = [Diagnostics.Stopwatch]::StartNew(); Remove-BenchAccounts; $sw.Stop()
    }
    $row = [ordered]@{
        accounts = $n
        onboardSeconds = $create.Seconds; onboardPerAccountSeconds = [Math]::Round($create.Seconds / $n, 3)
        idempotentRerunSeconds = $rerun.Seconds
        offboardSeconds = $off.Seconds; offboardPerAccountSeconds = [Math]::Round($off.Seconds / $n, 3)
        cleanupSeconds = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        onboardRunId = $create.Summary.runId
    }
    Write-Host ("   onboard {0}s ({1}s/acct), rerun {2}s, offboard {3}s" -f $row.onboardSeconds, $row.onboardPerAccountSeconds, $row.idempotentRerunSeconds, $row.offboardSeconds)
    [pscustomobject]$row
}
Remove-Item $work -Recurse -Force

New-Item -ItemType Directory -Path $ReportRoot -Force | Out-Null
$out = Join-Path $ReportRoot ('benchmark-automated-{0:yyyyMMdd-HHmmss}.json' -f (Get-Date))
[ordered]@{ timestamp = (Get-Date).ToUniversalTime().ToString('o'); environment = $env_; results = @($results) } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $out -Encoding UTF8
$results | Format-Table -AutoSize | Out-String | Write-Host
Write-Host "Saved $out"
