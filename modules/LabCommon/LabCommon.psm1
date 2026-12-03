<#
    LabCommon - shared plumbing for all lab automation (runs inside the VMs).

    - Get-LabConfig        : loads data/org-config.psd1
    - Start-LabRun         : starts a run (RunId + component) for log correlation
    - Write-LabLog         : structured audit log (JSON Lines) + console line
    - New-LabRandomPassword: random initial password as a SecureString (never a plain string)

    Logging rules:
      * One JSON object per line in <LogRoot>\<component>-yyyyMMdd.jsonl
        (easy to grep, parse, and ship to a SIEM).
      * Any data field whose NAME looks sensitive (password, secret, token,
        credential) is replaced with [REDACTED] before writing.
      * Log writes ignore -WhatIf: a dry run still records what it WOULD do.
      * The log folder is restricted to Administrators + SYSTEM.
#>
Set-StrictMode -Version Latest

# .ProviderPath, not .Path: on a UNC share .Path is provider-qualified
# ('Microsoft.PowerShell.Core\FileSystem::\\...'), which external programs reject.
$script:RepoRoot   = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
$script:LogRoot    = 'C:\LabData\logs'
$script:RunId      = $null
$script:Component  = 'lab'
$script:Sensitive  = '(?i)(pass(word|phrase)?|pwd|secret|token|credential)'

function Get-LabRepoRoot { $script:RepoRoot }

function Get-LabConfig {
    [CmdletBinding()]
    param([string]$Path = (Join-Path $script:RepoRoot 'data\org-config.psd1'))
    $cfg = Import-PowerShellDataFile -Path $Path
    if ($cfg.ContainsKey('Logging') -and $cfg.Logging.Root) { $script:LogRoot = $cfg.Logging.Root }
    $cfg
}

function ConvertTo-LabDistinguishedName {
    <# 'Corp/Users/Finance' + 'DC=corp,DC=test' -> 'OU=Finance,OU=Users,OU=Corp,DC=corp,DC=test' #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$DomainDN)
    $parts = @($Path -split '/' | Where-Object { $_ })
    [array]::Reverse($parts)
    (($parts | ForEach-Object { "OU=$_" }) -join ',') + ",$DomainDN"
}

function Get-LabParentDN {
    param([Parameter(Mandatory)][string]$DistinguishedName)
    $DistinguishedName.Substring($DistinguishedName.IndexOf(',') + 1)
}

function Set-LabLogRoot {
    # Lets tests redirect logs to a temp folder.
    param([Parameter(Mandatory)][string]$Path)
    $script:LogRoot = $Path
}

function Get-LabLogRoot { $script:LogRoot }

function Start-LabRun {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Component)
    $script:Component = $Component
    $script:RunId = '{0:yyyyMMdd-HHmmss}-{1}' -f (Get-Date), ([guid]::NewGuid().ToString('N').Substring(0, 6))
    Initialize-LabLogStore
    $script:RunId
}

function Get-LabRunId { $script:RunId }

function Initialize-LabLogStore {
    if (Test-Path $script:LogRoot) { return }
    New-Item -ItemType Directory -Path $script:LogRoot -Force -WhatIf:$false | Out-Null
    # Restrict to Administrators + SYSTEM (audit logs are sensitive operational data).
    # Skipped when the path is not local (e.g. a test temp folder still gets inherited ACLs).
    try {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in 'S-1-5-32-544', 'S-1-5-18') {   # BUILTIN\Administrators, SYSTEM
            $id = New-Object System.Security.Principal.SecurityIdentifier $sid
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $id, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        }
        (Get-Item $script:LogRoot).SetAccessControl($acl)
    } catch {
        Write-Warning "Could not restrict log folder ACL: $($_.Exception.Message)"
    }
}

function Protect-LabLogData {
    # Recursively replaces values of sensitive-looking keys with [REDACTED].
    param($Data)
    if ($null -eq $Data) { return $null }
    if ($Data -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $Data.Keys) {
            $out[$k] = if ("$k" -match $script:Sensitive) { '[REDACTED]' } else { Protect-LabLogData $Data[$k] }
        }
        return $out
    }
    if ($Data -is [System.Security.SecureString] -or $Data -is [System.Management.Automation.PSCredential]) { return '[REDACTED]' }
    if ($Data -is [System.Collections.IEnumerable] -and $Data -isnot [string]) {
        return @($Data | ForEach-Object { Protect-LabLogData $_ })
    }
    $Data
}

function Write-LabLog {
    <#
    .SYNOPSIS Writes one structured audit record.
    .PARAMETER Result Success | Changed | NoChange | WhatIf | Skipped | Failed | Info
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Operation,
        [string]$Target,
        [ValidateSet('Success', 'Changed', 'NoChange', 'WhatIf', 'Skipped', 'Warning', 'Failed', 'Info')]
        [string]$Result = 'Info',
        [string]$Message,
        [System.Collections.IDictionary]$Data,
        [switch]$Quiet
    )
    if (-not $script:RunId) { Start-LabRun -Component $script:Component | Out-Null }

    $entry = [ordered]@{
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
        runId     = $script:RunId
        component = $script:Component
        operation = $Operation
        target    = $Target
        result    = $Result
        message   = $Message
        actor     = "$env:USERDOMAIN\$env:USERNAME"
        computer  = $env:COMPUTERNAME
        data      = Protect-LabLogData $Data
    }
    $file = Join-Path $script:LogRoot ('{0}-{1:yyyyMMdd}.jsonl' -f $script:Component, (Get-Date))
    try {
        Add-Content -Path $file -Value ($entry | ConvertTo-Json -Compress -Depth 6) -Encoding UTF8 -WhatIf:$false
    } catch {
        Write-Warning "Audit log write failed ($file): $($_.Exception.Message)"
    }

    if (-not $Quiet) {
        $color = switch ($Result) {
            'Changed' { 'Green' } 'Success' { 'Green' } 'WhatIf' { 'Cyan' }
            'Failed' { 'Red' } 'Skipped' { 'Yellow' } 'Warning' { 'Yellow' } default { 'Gray' }
        }
        $line = '[{0,-8}] {1,-22} {2}' -f $Result, $Operation, $Target
        if ($Message) { $line += "  - $Message" }
        Write-Host $line -ForegroundColor $color
    }
}

function New-LabRandomPassword {
    <#
    .SYNOPSIS Returns a random password as a SecureString. It never exists as a [string].
    .DESCRIPTION Uses a cryptographic RNG and guarantees upper, lower, digit, and
                 symbol characters, so it satisfies AD complexity rules.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([ValidateRange(14, 128)][int]$Length = 24)

    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ'.ToCharArray(),
        'abcdefghijkmnopqrstuvwxyz'.ToCharArray(),
        '23456789'.ToCharArray(),
        '!@#$%^&*-_=+?'.ToCharArray()
    )
    $all = $sets | ForEach-Object { $_ }
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 4
    $next = {
        param($max)
        $rng.GetBytes($bytes)
        [BitConverter]::ToUInt32($bytes, 0) % $max
    }

    # One char from each set, the rest from all sets, then a Fisher-Yates shuffle.
    $chars = New-Object 'System.Collections.Generic.List[char]'
    foreach ($s in $sets) { $chars.Add($s[(& $next $s.Length)]) }
    while ($chars.Count -lt $Length) { $chars.Add($all[(& $next $all.Length)]) }
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = & $next ($i + 1)
        $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
    }

    $secure = New-Object System.Security.SecureString
    foreach ($c in $chars) { $secure.AppendChar($c) }
    $chars.Clear()
    $rng.Dispose()
    $secure.MakeReadOnly()
    $secure
}

Export-ModuleMember -Function Get-LabRepoRoot, Get-LabConfig, ConvertTo-LabDistinguishedName, Get-LabParentDN, Set-LabLogRoot, Get-LabLogRoot, Start-LabRun,
    Get-LabRunId, Write-LabLog, Protect-LabLogData, New-LabRandomPassword
