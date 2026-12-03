<#
.SYNOPSIS
    Pre-commit scan for secrets and private host information in files Git would commit.

.DESCRIPTION
    Scans tracked files plus untracked files that aren't ignored (what `git add -A`
    would stage). It reports each finding as file:line plus the rule name, and
    masks the matched text, so the report itself never re-exposes a secret.

    Rules cover private keys, cloud and API tokens, literal passwords
    (ConvertTo-SecureString -AsPlainText "...", password = "..."), the current
    Windows user name and profile path, e-mail addresses, MAC addresses, and IPv4
    addresses outside the lab ranges.

    To allow a line on purpose, add the marker  secretscan:allow  to it.
    Exits 1 if anything is found.
#>
[CmdletBinding()]
param([string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath)

$ErrorActionPreference = 'Stop'
Push-Location $RepoRoot
try {
    $files = @(git ls-files) + @(git ls-files --others --exclude-standard) | Sort-Object -Unique
} finally { Pop-Location }

$user = [regex]::Escape($env:USERNAME)
$rules = [ordered]@{
    'PrivateKey'        = '-----BEGIN (RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----'
    'AwsAccessKey'      = '\bAKIA[0-9A-Z]{16}\b'
    'GitHubToken'       = '\bgh[pousr]_[A-Za-z0-9]{36,}\b'
    'GenericApiKey'     = '(?i)\b(api[_-]?key|client[_-]?secret|access[_-]?token)\s*[:=]\s*[''"][^''"\s]{12,}[''"]'
    'PlainTextSecure'   = '(?i)ConvertTo-SecureString\s+(-String\s+)?[''"][^''"]+[''"]\s+-AsPlainText'
    'PasswordLiteral'   = '(?i)\b(password|passwd|pwd)\s*[:=]\s*[''"][^''"\s$]{4,}[''"]'
    'ConnectionString'  = '(?i)(Password|Pwd)=[^;''"\s]{4,};'
    'HostUserName'      = "(?i)\b$user\b"
    'UserProfilePath'   = '(?i)C:\\Users\\(?!Public\b|Default\b|<)[^\\\s''"]+'   # <placeholder> names are fine
    'EmailAddress'      = '\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.(com|net|org|edu|io|gov|uk|ca)\b'
    'MacAddress'        = '\b([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b'
    'NonLabIPv4'        = '\b(?!10\.10\.10\.|10\.0\.2\.|127\.0\.0\.|0\.0\.0\.0|255\.)(\d{1,3}\.){3}\d{1,3}\b'
}

$findings = foreach ($f in $files) {
    $path = Join-Path $RepoRoot $f
    if (-not (Test-Path $path -PathType Leaf)) { continue }
    if ((Get-Item $path).Length -gt 2MB) { [pscustomobject]@{ File = $f; Line = 0; Rule = 'LargeFile'; Match = '(>2 MB, review manually)' }; continue }
    $n = 0
    foreach ($line in [IO.File]::ReadLines($path)) {
        $n++
        if ($line -match 'secretscan:allow') { continue }
        foreach ($r in $rules.GetEnumerator()) {
            $m = [regex]::Match($line, $r.Value)
            if ($m.Success) {
                $v = $m.Value
                $masked = if ($v.Length -le 4) { '****' } else { $v.Substring(0, 2) + ('*' * [Math]::Min(12, $v.Length - 4)) + $v.Substring($v.Length - 2) }
                [pscustomobject]@{ File = $f; Line = $n; Rule = $r.Key; Match = $masked }
            }
        }
    }
}

if ($findings) {
    $findings | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
    Write-Host "$(@($findings).Count) finding(s) in $($files.Count) files. Fix them, or mark intentional lines with 'secretscan:allow'." -ForegroundColor Red
    exit 1
}
Write-Host "Secret scan clean: $($files.Count) files checked." -ForegroundColor Green
