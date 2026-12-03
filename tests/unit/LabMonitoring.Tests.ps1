# Unit tests for health evaluation rules (thresholds, baselines, known issues).
BeforeAll {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
    Import-Module (Join-Path $repo 'modules\LabMonitoring\LabMonitoring.psm1') -Force
}

Describe 'Disk thresholds' {
    It 'is <Expected> at <Free>% free' -ForEach @(
        @{ Free = 50; Expected = 'Pass' }, @{ Free = 19.9; Expected = 'Warn' }, @{ Free = 9.5; Expected = 'Fail' }
    ) {
        (Get-LabDiskCheck -Drive 'C:' -FreePercent $Free).Status | Should -Be $Expected
    }
}

Describe 'Privileged group baseline' {
    BeforeAll { $script:baseline = @{ 'Domain Admins' = @('Administrator') } }
    It 'passes when membership matches the baseline' {
        (Test-LabPrivilegedGroupBaseline -Current @{ 'Domain Admins' = @('Administrator') } -Baseline $baseline).Status | Should -Be 'Pass'
    }
    It 'fails on an unexpected member (privilege escalation)' {
        $c = Test-LabPrivilegedGroupBaseline -Current @{ 'Domain Admins' = @('Administrator', 'mallory') } -Baseline $baseline
        $c.Status | Should -Be 'Fail'
        $c.Detail | Should -Match 'UNEXPECTED: mallory'
    }
    It 'warns when an expected member is missing' {
        (Test-LabPrivilegedGroupBaseline -Current @{ 'Domain Admins' = @() } -Baseline $baseline).Status | Should -Be 'Warn'
    }
}

Describe 'Known issues and overall status' {
    It 'marks a matching non-passing check as Pass but keeps the reason visible' {
        $c = New-LabHealthCheck -Category Events -Name 'Microsoft-Windows-TPM-WMI/1801' -Status Warn
        $out = @(Set-LabKnownIssue -Checks @($c) -KnownIssues @(@{ Match = 'TPM-WMI/1801'; Reason = 'legacy BIOS' }))
        $out[0].Status | Should -Be 'Pass'
        $out[0].KnownIssue | Should -Be 'legacy BIOS'
    }
    It 'leaves unrelated checks untouched' {
        $c = New-LabHealthCheck -Category Events -Name 'Disk/7' -Status Fail
        (Set-LabKnownIssue -Checks @($c) -KnownIssues @(@{ Match = 'TPM-WMI/1801'; Reason = 'x' }))[0].Status | Should -Be 'Fail'
    }
    It 'rolls up to <Expected>' -ForEach @(
        @{ Statuses = @('Pass', 'Pass'); Expected = 'Healthy' }
        @{ Statuses = @('Pass', 'Warn'); Expected = 'Degraded' }
        @{ Statuses = @('Warn', 'Fail'); Expected = 'Critical' }
    ) {
        $checks = @($Statuses | ForEach-Object { New-LabHealthCheck -Category x -Name y -Status $_ })
        Resolve-LabHealthStatus -Checks $checks | Should -Be $Expected
    }
}
