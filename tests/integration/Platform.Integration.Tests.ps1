# Integration tests: identity foundation, delegation, drift scope and monitoring,
# reusing the standalone verification scripts. Run ON DC01.
BeforeAll {
    $script:repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
    function Invoke-Child([string]$RelPath, [string[]]$Arguments = @()) {
        # Separate process: these scripts call exit and load modules with their own state.
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $repo $RelPath) @Arguments 2>&1 | ForEach-Object { "$_" }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
    }
}

Describe 'Identity foundation' {
    It 'matches org-config (OUs, groups, nesting, delegation, privilege checks)' {
        $r = Invoke-Child 'infrastructure\identity\Test-IdentityFoundation.ps1'
        $r.Output | Where-Object { $_ -match '^\[FAIL\]' } | Should -BeNullOrEmpty
        $r.ExitCode | Should -Be 0
    }
    It 'is idempotent (a deploy rerun changes nothing)' {
        $r = Invoke-Child 'infrastructure\identity\Deploy-IdentityFoundation.ps1'
        $r.ExitCode | Should -Be 0
        ($r.Output -join "`n") | Should -Not -Match '(?m)^Changed\s+\d+'
    }
    It 'enforces the helpdesk delegation boundary with real credentials' {
        (Invoke-Child 'infrastructure\identity\Test-DelegationBoundary.ps1').ExitCode | Should -Be 0
    }
    It 'corrects drift only in automation-managed groups' {
        (Invoke-Child 'infrastructure\identity\Test-DriftCorrection.ps1').ExitCode | Should -Be 0
    }
}

Describe 'Health monitoring' {
    BeforeAll { $script:mon = Invoke-Child 'monitoring\Invoke-HealthMonitor.ps1' }
    It 'completes without a Critical status' {
        $mon.ExitCode | Should -BeIn @(0, 1)
    }
    It 'writes a machine-readable report' {
        $rep = Get-Content 'C:\LabData\reports\health-latest.json' -Raw | ConvertFrom-Json
        $rep.overall | Should -BeIn @('Healthy', 'Degraded')
        @($rep.checks).Count | Should -BeGreaterThan 20
        @($rep.checks | Where-Object Category -eq 'Security').Count | Should -BeGreaterThan 3
    }
}
