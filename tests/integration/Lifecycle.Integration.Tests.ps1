# Integration tests: the lifecycle engine against REAL Active Directory.
# Run ON DC01 as a domain administrator. Uses employee IDs E90001-E90009 only,
# and deletes those accounts before and after the run.
BeforeAll {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
    Import-Module ActiveDirectory -Verbose:$false
    $script:Lifecycle = Join-Path $repo 'automation\Invoke-EmployeeLifecycle.ps1'
    $script:Dom = (Get-ADDomain).DistinguishedName
    $script:Csv = Join-Path $TestDrive 'hr.csv'

    function Remove-TestAccounts {
        # Clear deletion protection first: the failure-recovery test sets it on purpose.
        Get-ADUser -LDAPFilter '(employeeID=E9*)' | ForEach-Object {
            Set-ADObject $_.DistinguishedName -ProtectedFromAccidentalDeletion $false
            Remove-ADUser $_ -Confirm:$false
        }
    }
    function Invoke-Lifecycle {
        # Writes the rows as the HR file and runs the real script in-process.
        param([object[]]$Rows, [hashtable]$Extra = @{})
        $Rows | Export-Csv -Path $Csv -NoTypeInformation -Encoding UTF8
        $global:LASTEXITCODE = 0
        $r = & $Lifecycle -CsvPath $Csv -PassThru @Extra 6>$null
        [pscustomobject]@{ Summary = $r; ExitCode = $LASTEXITCODE }
    }
    function Get-TestUser([string]$Id, [string]$Base = "OU=Corp,$Dom") {
        Get-ADUser -LDAPFilter "(employeeID=$Id)" -SearchBase $Base -Properties memberOf, pwdLastSet, Department, Title, Company, Description, DisplayName
    }
    function Get-GroupNames($u) { @($u.memberOf | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' } | Sort-Object) }
    function New-Row($Id, $First, $Last, $Dept, $Title, $Status = 'Active') {
        [pscustomobject]@{ EmployeeId = $Id; FirstName = $First; LastName = $Last; Department = $Dept; Title = $Title; Status = $Status; StartDate = '2026-02-02' }
    }

    Remove-TestAccounts
    $script:Base = @(
        (New-Row E90001 Itest Alpha ENG 'Software Engineer'),
        (New-Row E90002 Itest Bravo FIN 'Finance Manager'),
        (New-Row E90003 Itest Dup HR Recruiter),
        (New-Row E90004 Itest Dup HR Recruiter),
        (New-Row E90005 Itest Admin IT 'Systems Administrator')
    )
}

AfterAll { Remove-TestAccounts }

Describe 'Employee lifecycle against Active Directory' {

    Context 'Onboarding' {
        BeforeAll { $script:first = Invoke-Lifecycle $Base }

        It 'creates all five employees and exits cleanly' {
            $first.ExitCode | Should -Be 0
            $first.Summary.results.Changed | Should -Be 5
        }
        It 'places the account in the department OU with HR attributes' {
            $u = Get-TestUser E90001
            $u.DistinguishedName | Should -BeLike "*,OU=Engineering,OU=Users,OU=Corp,$Dom"
            $u.Enabled | Should -BeTrue
            $u.Department | Should -Be 'Engineering'
            $u.Title | Should -Be 'Software Engineer'
            $u.Company | Should -Be 'CORP'
        }
        It 'forces a password change at first logon' {
            (Get-TestUser E90001).pwdLastSet | Should -Be 0
        }
        It 'grants birthright and role groups' {
            Get-GroupNames (Get-TestUser E90002) | Should -Be @('GG-Finance', 'GG-Managers')
        }
        It 'resolves nested AGDLP access for a manager' {
            (Get-ADGroupMember DL-FS-Management-Modify -Recursive).SamAccountName | Should -Contain (Get-TestUser E90002).SamAccountName
        }
        It 'gives same-name employees distinct accounts' {
            (Get-TestUser E90003).SamAccountName | Should -Be 'itest.dup'
            (Get-TestUser E90004).SamAccountName | Should -Be 'itest.dup2'
        }
        It 'creates a separate admin account outside Corp and outside Domain Admins' {
            $adm = Get-TestUser E90005 "OU=Accounts,OU=Admin,$Dom"
            $adm.SamAccountName | Should -Be 'adm-itest.admin'
            Get-GroupNames $adm | Should -Be @('GG-Admin-IdentityOps')
            (Get-ADGroupMember 'Domain Admins' -Recursive).SamAccountName | Should -Not -Contain 'adm-itest.admin'
        }
    }

    Context 'Idempotency' {
        It 'reports NoChange for every employee on a rerun' {
            $r = Invoke-Lifecycle $Base
            $r.ExitCode | Should -Be 0
            $r.Summary.results.NoChange | Should -Be 5
            $r.Summary.results.Contains('Changed') | Should -BeFalse
        }
    }

    Context 'Transfer' {
        It 'moves OU and swaps department groups but keeps approved project access' {
            Add-ADGroupMember GG-Project-Atlas -Members (Get-TestUser E90001).SamAccountName
            $rows = @($Base | ForEach-Object { $_.PSObject.Copy() })
            $rows[0].Department = 'FIN'; $rows[0].Title = 'Accountant'
            $r = Invoke-Lifecycle $rows
            $r.Summary.results.Changed | Should -Be 1
            $u = Get-TestUser E90001
            $u.DistinguishedName | Should -BeLike "*,OU=Finance,OU=Users,OU=Corp,$Dom"
            $u.Department | Should -Be 'Finance'
            Get-GroupNames $u | Should -Be @('GG-Finance', 'GG-Project-Atlas')
            $script:Base = $rows
        }
    }

    Context 'Offboarding and rehire' {
        It 'disables, moves, strips every group and disables the admin account' {
            $rows = @($Base | ForEach-Object { $_.PSObject.Copy() })
            $rows[4].Status = 'Terminated'
            (Invoke-Lifecycle $rows).ExitCode | Should -Be 0
            $u = Get-TestUser E90005
            $u.Enabled | Should -BeFalse
            $u.DistinguishedName | Should -BeLike "*,OU=Disabled,OU=Users,OU=Corp,$Dom"
            Get-GroupNames $u | Should -HaveCount 0
            $u.Description | Should -Match '^Offboarded \d{4}-\d{2}-\d{2} by lifecycle run'
            $adm = Get-TestUser E90005 "OU=Accounts,OU=Admin,$Dom"
            $adm.Enabled | Should -BeFalse
            Get-GroupNames $adm | Should -HaveCount 0
        }
        It 'treats a repeated termination as NoChange' {
            $rows = @($Base | ForEach-Object { $_.PSObject.Copy() }); $rows[4].Status = 'Terminated'
            (Invoke-Lifecycle $rows).Summary.results.NoChange | Should -Be 5
        }
        It 'rehires: re-enables, moves back and restores groups and admin access' {
            (Invoke-Lifecycle $Base).ExitCode | Should -Be 0
            $u = Get-TestUser E90005
            $u.Enabled | Should -BeTrue
            $u.DistinguishedName | Should -BeLike "*,OU=Information Technology,OU=Users,OU=Corp,$Dom"
            Get-GroupNames $u | Should -Be @('GG-IT', 'GG-IT-Helpdesk')
            (Get-TestUser E90005 "OU=Accounts,OU=Admin,$Dom").Enabled | Should -BeTrue
        }
    }

    Context 'Failure recovery' {
        It 'completes an interrupted onboarding without creating a duplicate account' {
            # Simulates a crash after New-ADUser but before attributes and groups were applied.
            New-ADUser -Name itest.partial -SamAccountName itest.partial -EmployeeID E90009 -Path "OU=Engineering,OU=Users,OU=Corp,$Dom"
            $rows = @($Base) + @(New-Row E90009 Itest Partial ENG 'Software Engineer')
            $r = Invoke-Lifecycle $rows
            $script:Base = $rows
            $r.ExitCode | Should -Be 0
            $r.Summary.results.Changed | Should -Be 1
            @(Get-ADUser -LDAPFilter '(employeeID=E90009)') | Should -HaveCount 1
            $u = Get-TestUser E90009
            $u.SamAccountName | Should -Be 'itest.partial'
            $u.Title | Should -Be 'Software Engineer'
            Get-GroupNames $u | Should -Be @('GG-Engineering')
        }
        It 'isolates a failing employee, logs the error, and converges on rerun' {
            # Deletion protection also blocks moving the object, so this transfer genuinely fails.
            Set-ADObject (Get-TestUser E90003).DistinguishedName -ProtectedFromAccidentalDeletion $true
            $rows = @($Base | ForEach-Object { $_.PSObject.Copy() })
            $rows[2].Department = 'FIN'; $rows[2].Title = 'Accountant'      # E90003: will fail
            $rows[3].Title = 'HR Generalist'                                 # E90004: must still succeed
            $r = Invoke-Lifecycle $rows
            $r.ExitCode | Should -Be 1
            $r.Summary.results.Failed | Should -Be 1
            $r.Summary.results.Changed | Should -Be 1
            (Get-TestUser E90004).Title | Should -Be 'HR Generalist'
            (Get-TestUser E90003).DistinguishedName | Should -BeLike '*,OU=Human Resources,*'

            $log = Get-ChildItem 'C:\LabData\logs\lifecycle-*.jsonl' | Sort-Object Name | Select-Object -Last 1
            $failed = @(Get-Content $log.FullName | ForEach-Object { $_ | ConvertFrom-Json } |
                        Where-Object { $_.runId -eq $r.Summary.runId -and $_.result -eq 'Failed' -and $_.operation -ne 'RunEnd' })
            $failed | Should -HaveCount 1
            $failed[0].target | Should -BeLike 'E90003*'
            $failed[0].message | Should -Match 'ERROR'

            Set-ADObject (Get-TestUser E90003).DistinguishedName -ProtectedFromAccidentalDeletion $false
            $r2 = Invoke-Lifecycle $rows
            $r2.ExitCode | Should -Be 0
            $r2.Summary.results.Changed | Should -Be 1
            $u = Get-TestUser E90003
            $u.DistinguishedName | Should -BeLike "*,OU=Finance,OU=Users,OU=Corp,$Dom"
            Get-GroupNames $u | Should -Be @('GG-Finance')
            $script:Base = $rows
        }
    }

    Context 'Validation and safety' {
        It 'rejects invalid and duplicate rows without creating accounts, and exits 1' {
            $rows = @($Base) + @((New-Row E90006 Itest Bad SALES 'Software Engineer'), (New-Row E90007 Itest One ENG 'QA Engineer'), (New-Row E90007 Itest Two ENG 'QA Engineer'))
            $r = Invoke-Lifecycle $rows @{ MaxInvalidPercent = 50 }
            $r.ExitCode | Should -Be 1
            $r.Summary.invalid | Should -Be 3
            Get-ADUser -LDAPFilter '(|(employeeID=E90006)(employeeID=E90007))' | Should -BeNullOrEmpty
        }
        It 'blocks the whole run when too many rows are invalid' {
            $rows = @($Base) + @((New-Row E90008 Itest Bad SALES 'Software Engineer'))
            $rows[0] = $rows[0].PSObject.Copy(); $rows[0].Title = 'Finance Manager'      # a change that must NOT happen
            $r = Invoke-Lifecycle $rows @{ MaxInvalidPercent = 10 }
            $r.ExitCode | Should -Be 2
            $r.Summary.blocked | Should -BeTrue
            (Get-TestUser E90001).Title | Should -Be 'Accountant'
        }
        It 'blocks mass termination before disabling anyone' {
            $rows = @($Base | ForEach-Object { $c = $_.PSObject.Copy(); $c.Status = 'Terminated'; $c })
            $r = Invoke-Lifecycle $rows @{ MaxOffboardCount = 2 }
            $r.ExitCode | Should -Be 2
            @(Get-ADUser -LDAPFilter '(employeeID=E9*)' -SearchBase "OU=Corp,$Dom" | Where-Object Enabled).Count | Should -Be $Base.Count
        }
        It 'reports but never disables an employee missing from the file' {
            $r = Invoke-Lifecycle @($Base | Select-Object -Skip 1)
            $r.ExitCode | Should -Be 0
            (Get-TestUser E90001).Enabled | Should -BeTrue
        }
    }
}
