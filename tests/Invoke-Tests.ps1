<#
.SYNOPSIS
    Runs the Pester test suites.

.DESCRIPTION
    Unit         tests\unit         pure logic, no AD; runs anywhere (host or DC01)
    Integration  tests\integration  real Active Directory + SMB; run ON DC01 only.
                                    Creates and deletes its own E9xxxx test accounts.

    Requires Pester 5+. -PesterPath loads a specific copy (e.g. one copied into the VM).
    -ResultPath writes JUnit XML for CI or for exporting evidence.
    Exits with the number of failed tests.
#>
[CmdletBinding()]
param(
    [ValidateSet('Unit', 'Integration', 'All')][string]$Type = 'Unit',
    [string]$PesterPath,
    [string]$ResultPath,
    [ValidateSet('None', 'Normal', 'Detailed')][string]$Output = 'Normal'
)
$ErrorActionPreference = 'Stop'
if ($PesterPath) { Import-Module $PesterPath -Force } else { Import-Module Pester -MinimumVersion 5.0 -Force }

$paths = switch ($Type) {
    'Unit'        { @(Join-Path $PSScriptRoot 'unit') }
    'Integration' { @(Join-Path $PSScriptRoot 'integration') }
    'All'         { @((Join-Path $PSScriptRoot 'unit'), (Join-Path $PSScriptRoot 'integration')) }
}
$c = New-PesterConfiguration
$c.Run.Path = $paths
$c.Run.PassThru = $true
$c.Output.Verbosity = $Output
if ($ResultPath) {
    $c.TestResult.Enabled = $true
    $c.TestResult.OutputFormat = 'JUnitXml'
    $c.TestResult.OutputPath = $ResultPath
}
$r = Invoke-Pester -Configuration $c
Write-Host ("{0} tests: {1} passed, {2} failed, {3} skipped ({4:N1}s)" -f $r.TotalCount, $r.PassedCount, $r.FailedCount, $r.SkippedCount, $r.Duration.TotalSeconds)
exit $r.FailedCount
