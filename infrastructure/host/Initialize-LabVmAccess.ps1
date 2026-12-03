<#
.SYNOPSIS
    Prepares a powered-off lab VM for scripted management: offline snapshot,
    Guest Additions ISO, read-only repo share, OS type label, headless start.

.DESCRIPTION
    Idempotent. Each step checks the current state first and skips work that's
    already done, so rerunning it is safe.
      1. Requires the VM to be powered off (an offline snapshot is consistent
         and small, with no saved RAM).
      2. Takes snapshot -SnapshotName unless it already exists.
      3. Sets the OS type label (cosmetic, but correct metadata matters).
      4. Inserts the VirtualBox Guest Additions ISO into the existing DVD drive
         (this replaces the Windows install ISO, which is no longer needed).
      5. Adds the repo as a READ-ONLY shared folder named 'repo'
         (guest path: \\VBoxSvr\repo). Read-only means a compromised or
         misbehaving guest can't modify host files.
      6. Checks free host RAM, then starts the VM headless (unless -NoStart).

    Supports -WhatIf.

.EXAMPLE
    .\infrastructure\host\Initialize-LabVmAccess.ps1 -VmName DC01 -SnapshotName 03-DC-Promoted -OsType Windows2025_64
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$VmName,
    [Parameter(Mandatory)][string]$SnapshotName,
    [string]$SnapshotDescription = 'Offline snapshot before Guest Additions / scripted management.',
    [string]$OsType,
    [string]$RepoPath = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [switch]$NoStart
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LabHost.psm1') -Force

$info = Get-LabVmInfo $VmName
if ($info['VMState'] -ne 'poweroff') {
    throw "$VmName is '$($info['VMState'])'. Shut it down from inside the guest first (Stop-Computer), then rerun."
}

# 1-2. Snapshot (skip if one with this name already exists)
$existing = $info.Keys | Where-Object { $_ -like 'SnapshotName*' } | ForEach-Object { $info[$_] }
if ($existing -contains $SnapshotName) {
    Write-Host "[skip] Snapshot '$SnapshotName' already exists."
} elseif ($PSCmdlet.ShouldProcess($VmName, "Take snapshot '$SnapshotName'")) {
    Invoke-VBoxManage snapshot $VmName take $SnapshotName --description $SnapshotDescription | Out-Null
    Write-Host "[done] Snapshot '$SnapshotName' taken."
}

# 3. OS type label
if ($OsType -and $info['ostype'] -ne $OsType -and $info['GuestOSType'] -ne $OsType) {
    if ($PSCmdlet.ShouldProcess($VmName, "Set OS type $OsType")) {
        Invoke-VBoxManage modifyvm $VmName --ostype $OsType | Out-Null
        Write-Host "[done] OS type set to $OsType."
    }
}

# 4. Guest Additions ISO into the existing DVD drive. Find the slot that holds
#    an .iso or an empty drive: keys look like "SATA-1-0" = controller-port-device.
$gaIso = Join-Path $env:ProgramFiles 'Oracle\VirtualBox\VBoxGuestAdditions.iso'
$dvdKey = $info.Keys | Where-Object {
    $_ -match '^(.+)-(\d+)-(\d+)$' -and ($info[$_] -match '\.iso$' -or $info[$_] -eq 'emptydrive')
} | Select-Object -First 1
if (-not $dvdKey) { throw "No DVD drive found on $VmName." }
$null = $dvdKey -match '^(?<ctl>.+)-(?<port>\d+)-(?<dev>\d+)$'
$ctl = $Matches.ctl; $port = $Matches.port; $dev = $Matches.dev
if ($info[$dvdKey] -like '*VBoxGuestAdditions*') {
    Write-Host '[skip] Guest Additions ISO already inserted.'
} elseif ($PSCmdlet.ShouldProcess($VmName, "Insert Guest Additions ISO ($ctl port $port)")) {
    Invoke-VBoxManage storageattach $VmName --storagectl $ctl --port $port --device $dev --type dvddrive --medium $gaIso | Out-Null
    Write-Host "[done] Guest Additions ISO inserted (replaced $(Split-Path $info[$dvdKey] -Leaf))."
}

# 5. Read-only repo share
$shareNames = $info.Keys | Where-Object { $_ -like 'SharedFolderNameMachineMapping*' } | ForEach-Object { $info[$_] }
if ($shareNames -contains 'repo') {
    Write-Host "[skip] Shared folder 'repo' already exists."
} elseif ($PSCmdlet.ShouldProcess($VmName, "Add read-only shared folder 'repo' -> $RepoPath")) {
    Invoke-VBoxManage sharedfolder add $VmName --name repo --hostpath $RepoPath --readonly | Out-Null
    Write-Host "[done] Read-only shared folder 'repo' added (guest: \\VBoxSvr\repo)."
}

# 6. Start headless after the RAM check
if (-not $NoStart) {
    $mem = Assert-LabHostMemory -VmName $VmName
    Write-Host "[ok]   RAM check: $($mem.FreeGB) GB free, $($mem.RequiredGB) GB required."
    if ($PSCmdlet.ShouldProcess($VmName, 'Start headless')) {
        Start-LabVm -VmName $VmName
        Write-Host "[done] $VmName started headless. Open it from the VirtualBox window (Show) to use the console."
    }
}
