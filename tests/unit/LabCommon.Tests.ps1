# Unit tests for shared plumbing: DN conversion, secret redaction, password
# generation and structured audit logging.
BeforeAll {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
    Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
}

Describe 'Distinguished names' {
    It 'converts a slash path to an OU distinguished name' {
        ConvertTo-LabDistinguishedName -Path 'Corp/Users/Finance' -DomainDN 'DC=corp,DC=test' |
            Should -Be 'OU=Finance,OU=Users,OU=Corp,DC=corp,DC=test'
    }
    It 'returns the parent container of a DN' {
        Get-LabParentDN 'CN=ada.ito,OU=Engineering,OU=Users,OU=Corp,DC=corp,DC=test' |
            Should -Be 'OU=Engineering,OU=Users,OU=Corp,DC=corp,DC=test'
    }
}

Describe 'Secret redaction' {
    It 'redacts sensitive keys at any depth and keeps other data' {
        $out = Protect-LabLogData @{ user = 'ada'; Password = 'x'; nested = @{ apiToken = 'y'; ok = 1 } }
        $out.user | Should -Be 'ada'
        $out.Password | Should -Be '[REDACTED]'
        $out.nested.apiToken | Should -Be '[REDACTED]'
        $out.nested.ok | Should -Be 1
    }
    It 'redacts SecureString and PSCredential values whatever the key' {
        $ss = New-LabRandomPassword
        $cred = New-Object System.Management.Automation.PSCredential ('u', $ss)
        $out = Protect-LabLogData @{ a = $ss; b = $cred }
        $out.a | Should -Be '[REDACTED]'
        $out.b | Should -Be '[REDACTED]'
    }
}

Describe 'Random passwords' {
    BeforeAll {
        # Decoding here is test-only, to inspect composition; the module never does this.
        function ConvertFrom-Secure($s) { [System.Net.NetworkCredential]::new('', $s).Password }
    }
    It 'returns a read-only SecureString of the requested length' {
        $p = New-LabRandomPassword -Length 20
        $p | Should -BeOfType [System.Security.SecureString]
        $p.IsReadOnly() | Should -BeTrue
        $p.Length | Should -Be 20
    }
    It 'always contains upper, lower, digit and symbol characters' {
        1..25 | ForEach-Object {
            $s = ConvertFrom-Secure (New-LabRandomPassword -Length 14)
            $s | Should -MatchExactly '[A-Z]'
            $s | Should -MatchExactly '[a-z]'
            $s | Should -Match '\d'
            $s | Should -Match '[^A-Za-z0-9]'
        }
    }
    It 'does not repeat across 200 generations' {
        $set = @(1..200 | ForEach-Object { ConvertFrom-Secure (New-LabRandomPassword) }) | Sort-Object -Unique
        $set | Should -HaveCount 200
    }
    It 'rejects lengths below 14' {
        { New-LabRandomPassword -Length 8 } | Should -Throw
    }
}

Describe 'Structured audit log' {
    BeforeEach {
        # Pre-create the folder: the log store only locks down (Administrators + SYSTEM)
        # a folder it creates itself, which a non-elevated test run couldn't clean up.
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $root | Out-Null
        Set-LabLogRoot -Path $root
        $script:run = Start-LabRun -Component 'unittest'
        $script:file = Join-Path (Get-LabLogRoot) ('unittest-{0:yyyyMMdd}.jsonl' -f (Get-Date))
    }
    It 'writes one JSON object per line with correlation fields' {
        Write-LabLog -Operation 'Op1' -Target 't1' -Result Changed -Message 'm' -Quiet
        Write-LabLog -Operation 'Op2' -Target 't2' -Result NoChange -Quiet
        $lines = @(Get-Content $file)
        $lines | Should -HaveCount 2
        $rec = $lines[0] | ConvertFrom-Json
        $rec.runId | Should -Be $run
        $rec.component | Should -Be 'unittest'
        $rec.operation | Should -Be 'Op1'
        $rec.result | Should -Be 'Changed'
        $rec.timestamp | Should -Match '^\d{4}-\d{2}-\d{2}T'
    }
    It 'never writes a secret value to disk' {
        Write-LabLog -Operation 'Op' -Result Info -Data @{ password = 'S3cret-Value!'; note = 'ok' } -Quiet   # fake test value; secretscan:allow
        Get-Content $file -Raw | Should -Not -Match 'S3cret-Value'
        (Get-Content $file | ConvertFrom-Json).data.password | Should -Be '[REDACTED]'
    }
    It 'still records during a -WhatIf dry run' {
        & { [CmdletBinding(SupportsShouldProcess)] param() Write-LabLog -Operation 'Dry' -Result WhatIf -Quiet } -WhatIf
        (Get-Content $file | ConvertFrom-Json).result | Should -Be 'WhatIf'
    }
    It 'rejects an unknown result value' {
        { Write-LabLog -Operation 'Op' -Result 'Maybe' -Quiet } | Should -Throw
    }
}
