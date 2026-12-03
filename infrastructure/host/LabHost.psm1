<#
    LabHost.psm1 - host-side helpers for driving the lab VMs through VirtualBox.

    Runs on the HOST (Windows PowerShell 5.1+). Wraps VBoxManage so scripts can:
      - read VM state/config as a hashtable          (Get-LabVmInfo)
      - refuse to start a VM without enough free RAM  (Assert-LabHostMemory)
      - run commands/scripts inside a VM              (Invoke-LabGuestCommand / Invoke-LabGuestScript)

    Design notes
    - No network path to the VMs. Guest execution goes through VirtualBox
      Guest Additions (guestcontrol), and code arrives through a READ-ONLY
      shared folder (\\VBoxSvr\repo). The lab stays isolated from the host network.
    - Credentials: guestcontrol reads the guest password from a file the user
      creates outside the repo and OneDrive (default C:\Labs\secrets). This
      module only passes the file PATH to VBoxManage. It never reads, prints,
      or logs the password.
#>

Set-StrictMode -Version Latest

$script:DefaultSecretsDir = 'C:\Labs\secrets'
$script:GuestShareName    = 'enterprise-it-automation'
$script:GuestPowerShell   = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'

function Get-VBoxManagePath {
    [CmdletBinding()] param()
    $cmd = Get-Command VBoxManage -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $default = Join-Path $env:ProgramFiles 'Oracle\VirtualBox\VBoxManage.exe'
    if (Test-Path $default) { return $default }
    throw 'VBoxManage.exe not found. Is VirtualBox installed?'
}

function Invoke-VBoxManage {
    <#
    .SYNOPSIS Runs VBoxManage and throws with its error text on a non-zero exit.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$Arguments)
    $exe = Get-VBoxManagePath
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # VBoxManage writes progress to stderr
    try {
        $out = & $exe @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    if ($code -ne 0) {
        throw "VBoxManage $($Arguments[0]) failed (exit $code): $(($out | Select-Object -Last 5) -join ' | ')"
    }
    $out
}

function Get-LabVmInfo {
    <#
    .SYNOPSIS Returns 'showvminfo --machinereadable' as a hashtable (keys without quotes).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VmName)
    $info = @{}
    foreach ($line in (Invoke-VBoxManage showvminfo $VmName --machinereadable)) {
        if ($line -match '^"?(?<k>[^"=]+)"?="?(?<v>.*?)"?$') { $info[$Matches.k] = $Matches.v }
    }
    $info
}

function Get-LabHostFreeMemoryGB {
    [CmdletBinding()] param()
    [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1)
}

function Assert-LabHostMemory {
    <#
    .SYNOPSIS Throws unless the host has the VM's RAM plus a safety margin free.
    .DESCRIPTION Call this before every VM start. VirtualBox reserves the VM's
                 full RAM at power-on. Starting short makes the host page heavily.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [double]$MarginGB = 1
    )
    $vmGB   = [math]::Round([int](Get-LabVmInfo $VmName)['memory'] / 1024, 1)
    $freeGB = Get-LabHostFreeMemoryGB
    $need   = $vmGB + $MarginGB
    if ($freeGB -lt $need) {
        throw "Not enough free host RAM to start $VmName : $freeGB GB free, need $need GB ($vmGB GB VM + $MarginGB GB margin). Close some of your own apps and retry."
    }
    Write-Verbose "$VmName RAM check OK: $freeGB GB free, need $need GB."
    [pscustomobject]@{ VmName = $VmName; FreeGB = $freeGB; RequiredGB = $need }
}

function Start-LabVm {
    <#
    .SYNOPSIS Starts a VM headless after the RAM check. Does nothing if it's already running.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$VmName, [double]$MarginGB = 1)
    if ((Get-LabVmInfo $VmName)['VMState'] -eq 'running') { Write-Verbose "$VmName already running."; return }
    Assert-LabHostMemory -VmName $VmName -MarginGB $MarginGB | Out-Null
    if ($PSCmdlet.ShouldProcess($VmName, 'Start VM (headless)')) {
        Invoke-VBoxManage startvm $VmName --type headless | Out-Null
    }
}

function Wait-LabGuestReady {
    <#
    .SYNOPSIS Waits until Guest Additions report the OS is fully started (run level 3 = Desktop/userland).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VmName, [int]$TimeoutSeconds = 600)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $info = Get-LabVmInfo $VmName
        if ([int]$info['GuestAdditionsRunLevel'] -ge 2) { return $true }
        Start-Sleep -Seconds 5
    }
    throw "$VmName Guest Additions not ready after $TimeoutSeconds s."
}

function Wait-LabGuestLogon {
    <#
    .SYNOPSIS Waits until guestcontrol can log on with the lab credential.
    .DESCRIPTION Guest Additions report "ready" when Windows reaches userland, but on a
                 DC a domain logon also needs NTDS, KDC and Netlogon running, which can
                 take minutes after boot (longer after a crash). Use this after Wait-LabGuestReady.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [string]$UserName = 'Administrator', [string]$Domain = 'CORP', [string]$SecretName = 'dc01-admin',
        [int]$TimeoutSeconds = 600
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $attempt = 0
    while ((Get-Date) -lt $deadline) {
        $attempt++
        $r = Invoke-LabGuestProcess -VmName $VmName -UserName $UserName -Domain $Domain -SecretName $SecretName `
                -PowerShellArgs @('-NoProfile', '-NonInteractive', '-Command', 'exit 0') -TimeoutSeconds 60
        if ($r.ExitCode -eq 0) { Write-Verbose "$VmName logon OK after $attempt attempt(s)."; return $true }
        Start-Sleep -Seconds 15
    }
    throw "$VmName did not accept a logon within $TimeoutSeconds s (last error: $(($r.Output | Select-Object -First 1)))."
}

function Resolve-LabSecretFile {
    param([Parameter(Mandatory)][string]$Name)
    $path = Join-Path $script:DefaultSecretsDir "$Name.txt"
    if (-not (Test-Path $path)) {
        throw "Credential file '$path' not found. Create it with infrastructure\host\New-LabCredentialFile.ps1 -Name $Name"
    }
    $path
}

function Invoke-LabGuestProcess {
    # Internal: runs powershell.exe in the guest with the given argument list.
    param(
        [string]$VmName, [string]$UserName, [string]$Domain, [string]$SecretName,
        [string[]]$PowerShellArgs, [int]$TimeoutSeconds
    )
    $pwFile = Resolve-LabSecretFile $SecretName
    $vbArgs = @(
        'guestcontrol', $VmName, 'run',
        '--exe', $script:GuestPowerShell,
        '--username', $UserName,
        '--domain', $Domain,          # 'CORP\user' in --username fails to log on; the domain must be passed separately
        '--passwordfile', $pwFile,
        '--timeout', ($TimeoutSeconds * 1000),
        '--wait-stdout', '--wait-stderr',
        '--'                          # VirtualBox 7.2: everything after '--' is passed as arguments (argv[0] comes from --exe)
    ) + $PowerShellArgs

    $exe = Get-VBoxManagePath
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $exe @vbArgs 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }

    # VBoxManage reports a non-zero guest exit code as 32 + code (observed: 33 = 1, 34 = 2, 50 = 18).
    $guestCode = if ($code -gt 32) { $code - 32 } else { $code }
    [pscustomobject]@{ ExitCode = $code; GuestExitCode = $guestCode; Output = $out }
}

function Copy-LabGuestFile {
    <#
    .SYNOPSIS Copies files between host and guest through Guest Additions (no network path).
    .EXAMPLE Copy-LabGuestFile -VmName DC01 -Direction ToGuest -Source C:\x\Pester -Destination C:\LabData\tools -Recurse
    .EXAMPLE Copy-LabGuestFile -VmName DC01 -Direction FromGuest -Source C:\LabData\reports\a.json -Destination C:\Labs\evidence
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][ValidateSet('ToGuest', 'FromGuest')][string]$Direction,
        [Parameter(Mandatory)][string[]]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [switch]$Recurse,
        [string]$UserName = 'Administrator', [string]$Domain = 'CORP', [string]$SecretName = 'dc01-admin'
    )
    $verb = if ($Direction -eq 'ToGuest') { 'copyto' } else { 'copyfrom' }
    # VirtualBox 7.2 treats a destination without a trailing separator as a FILE name.
    if (-not $Destination.EndsWith('\')) { $Destination += '\' }
    $a = @('guestcontrol', $VmName, $verb, '--username', $UserName, '--domain', $Domain,
           '--passwordfile', (Resolve-LabSecretFile $SecretName), '--target-directory', $Destination)
    if ($Recurse) { $a += '--recursive' }
    $all = $a + $Source          # splat a variable: '@(expr)' would pass ONE joined argument
    Invoke-VBoxManage @all
}

function Invoke-LabGuestCommand {
    <#
    .SYNOPSIS Runs a PowerShell script block inside a VM through Guest Additions.
    .DESCRIPTION The script block is sent with -EncodedCommand (Base64 UTF-16LE),
                 so no quoting is lost between the host shell, VBoxManage, and the guest.
    .EXAMPLE Invoke-LabGuestCommand -VmName DC01 -ScriptBlock { Get-Service NTDS }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [string]$UserName = 'Administrator',
        [string]$Domain = 'CORP',
        [string]$SecretName = 'dc01-admin',
        [int]$TimeoutSeconds = 600,
        [switch]$PassThruResult
    )
    $body = "`$ProgressPreference='SilentlyContinue'; `$ErrorActionPreference='Stop'; " + $ScriptBlock.ToString()
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))
    $r = Invoke-LabGuestProcess -VmName $VmName -UserName $UserName -Domain $Domain -SecretName $SecretName `
            -PowerShellArgs @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) `
            -TimeoutSeconds $TimeoutSeconds
    if ($PassThruResult) { return $r }
    $r.Output
    if ($r.ExitCode -ne 0) { throw "Guest command on $VmName exited with code $($r.ExitCode)." }
}

function Invoke-LabGuestScript {
    <#
    .SYNOPSIS Runs a repo script inside a VM from the read-only \\VBoxSvr\<share> folder.
    .EXAMPLE Invoke-LabGuestScript -VmName DC01 -RepoRelativePath infrastructure\diagnostics\Get-DcDiagnosticReport.ps1 -Arguments '-Hours','48'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$RepoRelativePath,
        [string[]]$Arguments = @(),
        [string]$UserName = 'Administrator',
        [string]$Domain = 'CORP',
        [string]$SecretName = 'dc01-admin',
        [int]$TimeoutSeconds = 1800,
        [switch]$PassThruResult
    )
    $guestPath = '\\VBoxSvr\{0}\{1}' -f $script:GuestShareName, ($RepoRelativePath -replace '/', '\')
    $psArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $guestPath) + $Arguments
    $r = Invoke-LabGuestProcess -VmName $VmName -UserName $UserName -Domain $Domain -SecretName $SecretName `
            -PowerShellArgs $psArgs -TimeoutSeconds $TimeoutSeconds
    if ($PassThruResult) { return $r }
    $r.Output
    if ($r.ExitCode -ne 0) { throw "Guest script $RepoRelativePath on $VmName exited with code $($r.ExitCode)." }
}

Export-ModuleMember -Function Get-VBoxManagePath, Invoke-VBoxManage, Get-LabVmInfo, Get-LabHostFreeMemoryGB,
    Assert-LabHostMemory, Start-LabVm, Wait-LabGuestReady, Wait-LabGuestLogon, Copy-LabGuestFile,
    Invoke-LabGuestCommand, Invoke-LabGuestScript
