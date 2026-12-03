<#
.SYNOPSIS
    Generates a deterministic synthetic HR export (CSV) for the CORP lab.

.DESCRIPTION
    All people are fictional. Names come from small built-in lists, and the same
    -Seed always produces the same file, so test runs are reproducible.

    Department mix for 100 people: ENG 45, FIN 25, IT 16, HR 14. Each department
    gets exactly one manager. IT also gets 2 Systems Administrators (who receive a
    separate adm-* account) and 4 Helpdesk Technicians; everyone else gets a
    non-manager title from org-config.

    Two pairs of employees share a first and last name on purpose, to exercise
    sAMAccountName collision handling (alex.kim, alex.kim2).

    Employee ID ranges (so test data can never collide with "production" data):
      E10001+  the main employee file (data/employees.csv)
      E8xxxx   benchmarks
      E9xxxx   integration tests

.EXAMPLE
    .\New-SyntheticEmployees.ps1 -Count 100 -OutputPath .\employees.csv
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 9999)][int]$Count = 100,
    [ValidateRange(10000, 99999)][int]$StartId = 10001,
    [int]$Seed = 2026,
    [string]$StartDate = '2026-01-05',
    [string]$OutputPath,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'org-config.psd1')
)

$ErrorActionPreference = 'Stop'
$cfg = Import-PowerShellDataFile $ConfigPath
$rng = New-Object System.Random $Seed

$first = 'Alex','Jordan','Taylor','Morgan','Casey','Riley','Jamie','Avery','Quinn','Harper','Rowan','Emerson',
         'Sam','Drew','Reese','Parker','Skyler','Dakota','Hayden','Logan','Elliot','Sasha','Noor','Mina',
         'Priya','Diego','Lena','Omar','Yuki','Ines','Tomas','Ada','Kofi','Zara','Mateo','Leah','Ivan','Nia'
$last  = 'Kim','Patel','Garcia','Nguyen','Okafor','Smith','Lopez','Chen','Haddad','Novak','Silva','Murphy',
         'Mensah','Ito','Rossi','Schmidt','Dubois','Kowalski','Ali','Fischer','Brennan','Sato','Moreau','Lind',
         "O'Neil",'Van Dyke','Al-Amin','Price','Ward','Fox','Shah','Reyes','Kaur','Olsen','Byrne','Duarte'

$deptMix = [ordered]@{ ENG = 45; FIN = 25; IT = 16; HR = 14 }
$fixed   = @{ IT = @('IT Manager', 'Systems Administrator', 'Systems Administrator',
                     'Helpdesk Technician', 'Helpdesk Technician', 'Helpdesk Technician', 'Helpdesk Technician') }

# Spread headcount proportionally when -Count isn't 100, so departments stay mixed.
$scale = $Count / 100.0
$slots = New-Object System.Collections.Generic.List[string]
foreach ($d in $deptMix.Keys) { 1..[Math]::Max(1, [Math]::Round($deptMix[$d] * $scale)) | ForEach-Object { $slots.Add($d) } }
while ($slots.Count -gt $Count) { $slots.RemoveAt($slots.Count - 1) }
while ($slots.Count -lt $Count) { $slots.Add('ENG') }

$used = @{}
$rows = New-Object System.Collections.Generic.List[object]
$deptSeen = @{}
for ($i = 0; $i -lt $Count; $i++) {
    $dept = $slots[$i]
    $n = [int]$deptSeen[$dept]; $deptSeen[$dept] = $n + 1
    $roles = @($cfg.Roles | Where-Object Department -eq $dept)
    $title =
        if ($n -eq 0) { ($roles | Where-Object { $_.Groups -contains 'GG-Managers' } | Select-Object -First 1).Title }
        elseif ($fixed.ContainsKey($dept) -and $n -lt $fixed[$dept].Count) { $fixed[$dept][$n] }
        else {
            $base = @($roles | Where-Object { $_.Groups -notcontains 'GG-Managers' -and -not $_.ContainsKey('AdminAccount') })
            $pool = @($base | Where-Object Title -ne 'Helpdesk Technician')
            if (-not $pool) { $pool = $base }    # IT: only Helpdesk is left for the remaining staff
            $pool[$rng.Next($pool.Count)].Title
        }

    # Unique names, except the two deliberate duplicate pairs.
    do { $fn = $first[$rng.Next($first.Count)]; $ln = $last[$rng.Next($last.Count)] } while ($used.ContainsKey("$fn $ln"))
    if ($i -eq 7 -or $i -eq 52) { $fn = 'Alex'; $ln = 'Kim' }        # duplicate pair 1 (across departments)
    if ($i -eq 30 -or $i -eq 31) { $fn = 'Priya'; $ln = 'Patel' }    # duplicate pair 2 (same department)
    $used["$fn $ln"] = $true

    $rows.Add([pscustomobject][ordered]@{
        EmployeeId = 'E{0:D5}' -f ($StartId + $i)
        FirstName  = $fn
        LastName   = $ln
        Department = $dept
        Title      = $title
        Status     = 'Active'
        StartDate  = $StartDate
    })
}

if ($OutputPath) {
    $rows | Export-Csv -Path $OutputPath -NoTypeInformation -Encoding UTF8
    Write-Verbose "Wrote $($rows.Count) employees to $OutputPath"
} else { $rows }
