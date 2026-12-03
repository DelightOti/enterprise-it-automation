<#
.SYNOPSIS
    Creates a lab credential file for VBoxManage guestcontrol, outside the repo
    and OneDrive, readable only by you.

.DESCRIPTION
    VBoxManage guestcontrol --passwordfile needs the guest password as plain text
    in a file. This script:
      - prompts for the password without echoing it (Read-Host -AsSecureString)
      - writes it to C:\Labs\secrets\<Name>.txt, with no trailing newline
      - removes inherited permissions so only your account and SYSTEM can read it
    It never prints the password.

    TRADE-OFF (documented in docs/security-design.md): a plaintext file is
    acceptable for an isolated lab with synthetic data and a lab-only password.
    In production you'd use a vault (e.g. SecretManagement + a secret store,
    or gMSA/managed identities) and no reusable plaintext secret.

    Run this yourself in an interactive PowerShell window. It is not meant to be
    run by automation.

.EXAMPLE
    .\infrastructure\host\New-LabCredentialFile.ps1 -Name dc01-admin
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]+$')][string]$Name,
    [string]$SecretsDir = 'C:\Labs\secrets'
)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path $SecretsDir)) { New-Item -ItemType Directory -Path $SecretsDir | Out-Null }
$path = Join-Path $SecretsDir "$Name.txt"
if (Test-Path $path) {
    $answer = Read-Host "$path already exists. Overwrite? (y/N)"
    if ($answer -ne 'y') { Write-Host 'Unchanged.'; return }
}

$secure = Read-Host "Password for '$Name'" -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try {
    $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    [IO.File]::WriteAllText($path, $plain)   # no newline; guestcontrol reads the first line
} finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    Remove-Variable plain -ErrorAction SilentlyContinue
}

# Lock the folder and file down to the current user + SYSTEM (remove inherited ACEs).
foreach ($target in $SecretsDir, $path) {
    & icacls.exe $target /inheritance:r /grant:r "$($env:USERNAME):(F)" 'SYSTEM:(F)' | Out-Null
}
Write-Host "Created $path (readable only by $env:USERNAME and SYSTEM)."
