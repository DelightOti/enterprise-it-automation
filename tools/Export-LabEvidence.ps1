<#
.SYNOPSIS
    Pulls test and benchmark evidence out of DC01 into docs\evidence (run on the HOST).

.DESCRIPTION
    Copies ONLY report files from C:\LabData\reports (benchmark JSON, latest health
    report, JUnit test results). Audit logs stay inside the VM: they hold
    operational detail that doesn't belong in a public repository.

    After copying, it runs the secret/privacy scanner over the repository, so
    anything sensitive is caught before a commit.
#>
[CmdletBinding()]
param([string]$VmName = 'DC01', [string[]]$Patterns = @('benchmark-*.json', 'health-latest.json', 'test-results-*.xml'))

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
Import-Module (Join-Path $repo 'infrastructure\host\LabHost.psm1') -Force
$dest = Join-Path $repo 'docs\evidence'
New-Item -ItemType Directory -Path $dest -Force | Out-Null

$names = Invoke-LabGuestCommand -VmName $VmName -ScriptBlock ([scriptblock]::Create(
    "Get-ChildItem C:\LabData\reports -File -Include $((($Patterns | ForEach-Object { "'$_'" }) -join ',')) -Recurse | ForEach-Object FullName"))
$names = @($names | Where-Object { $_ -like 'C:\LabData\reports\*' })
if (-not $names) { Write-Warning 'No report files found in the VM.'; return }
Copy-LabGuestFile -VmName $VmName -Direction FromGuest -Source $names -Destination $dest | Out-Null
Write-Host "Copied $($names.Count) file(s) to $dest"
& (Join-Path $repo 'tools\Invoke-SecretScan.ps1')
