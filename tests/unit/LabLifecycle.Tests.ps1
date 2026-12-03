# Unit tests for the pure lifecycle decision layer. No Active Directory needed:
# the planner works on plain objects, so AD state is simulated with snapshots.
BeforeAll {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
    Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
    Import-Module (Join-Path $repo 'modules\LabLifecycle\LabLifecycle.psm1') -Force
    $script:cfg = Import-PowerShellDataFile (Join-Path $repo 'data\org-config.psd1')
    $script:dom = $cfg.DomainDN

    function New-Row {
        param($Id = 'E10001', $First = 'Ada', $Last = 'Ito', $Dept = 'ENG', $Title = 'Software Engineer', $Status = 'Active', $Start = '2026-01-05')
        [pscustomobject]@{ EmployeeId = $Id; FirstName = $First; LastName = $Last; Department = $Dept; Title = $Title; Status = $Status; StartDate = $Start }
    }
    function Get-Valid { param([object[]]$Rows) (Test-LabEmployeeRecord -Records $Rows -Config $cfg).Valid }
    function New-SnapUser {
        # A snapshot user that already matches the given HR record exactly.
        param($Row, $Sam = 'ada.ito', [bool]$Enabled = $true, $Groups, $ParentDN)
        $dept = Get-LabDepartment -Config $cfg -Code $Row.Department
        if (-not $PSBoundParameters.ContainsKey('Groups')) { $Groups = Get-LabDesiredGroups -Config $cfg -Department $Row.Department -Title $Row.Title }
        if (-not $ParentDN) { $ParentDN = ConvertTo-LabDistinguishedName -Path $dept.OU -DomainDN $dom }
        [pscustomobject]@{
            EmployeeId = $Row.EmployeeId; SamAccountName = $Sam; Enabled = $Enabled; ParentDN = $ParentDN
            GivenName = $Row.FirstName; Surname = $Row.LastName; DisplayName = "$($Row.FirstName) $($Row.LastName)"
            Title = $Row.Title; Department = $dept.Name; Company = $cfg.NetBIOS; Groups = @($Groups)
        }
    }
    function New-Snapshot { param($Users = @{}, $Admins = @{}, $Conflicts = @()) @{ Users = $Users; Admins = $Admins; Conflicts = $Conflicts } }
    function Get-Plan { param([object[]]$Rows, $Snapshot = (New-Snapshot), [string[]]$Taken = @())
        @(New-LabLifecyclePlan -Records @(Get-Valid $Rows) -Snapshot $Snapshot -Config $cfg -TakenNames $Taken) }
}

Describe 'Input validation' {
    It 'accepts a valid row and normalizes case' {
        $r = Test-LabEmployeeRecord -Records @(New-Row -Dept 'eng' -Status 'active' -Id 'e10001') -Config $cfg
        $r.Invalid | Should -HaveCount 0
        $r.Valid[0].Department | Should -Be 'ENG'
        $r.Valid[0].Status | Should -Be 'Active'
        $r.Valid[0].EmployeeId | Should -Be 'E10001'
    }
    It 'rejects <Case>' -ForEach @(
        @{ Case = 'a malformed EmployeeId'; Row = @{ Id = '10001' };       Expect = 'EmployeeId' }
        @{ Case = 'an unknown department';  Row = @{ Dept = 'SALES' };     Expect = 'Unknown Department' }
        @{ Case = 'a title from another department'; Row = @{ Title = 'Accountant' }; Expect = 'not a role in ENG' }
        @{ Case = 'an unknown status';      Row = @{ Status = 'OnLeave' }; Expect = 'Status' }
        @{ Case = 'an impossible date';     Row = @{ Start = '2026-13-01' }; Expect = 'StartDate' }
        @{ Case = 'digits in a name';       Row = @{ First = 'R2D2' };     Expect = 'FirstName' }
        @{ Case = 'an empty last name';     Row = @{ Last = '' };          Expect = 'LastName' }
    ) {
        $r = Test-LabEmployeeRecord -Records @(New-Row @Row) -Config $cfg
        $r.Valid | Should -HaveCount 0
        ($r.Invalid[0].Errors -join ' ') | Should -Match $Expect
    }
    It 'accepts apostrophes, hyphens and spaces in names' {
        $rows = @((New-Row -Id E10001 -Last "O'Neil"), (New-Row -Id E10002 -Last 'Van Dyke'), (New-Row -Id E10003 -Last 'Al-Amin'))
        (Test-LabEmployeeRecord -Records $rows -Config $cfg).Valid | Should -HaveCount 3
    }
    It 'rejects EVERY row that shares a duplicated EmployeeId' {
        $rows = @((New-Row -Id E10001), (New-Row -Id E10002), (New-Row -Id E10001 -First 'Eve'))
        $r = Test-LabEmployeeRecord -Records $rows -Config $cfg
        $r.Valid.EmployeeId | Should -Be @('E10002')
        $r.Invalid | Should -HaveCount 2
        $r.Invalid[0].Errors | Should -Match 'Duplicate EmployeeId E10001 on rows 2,4'
    }
    It 'throws when a required column is missing' {
        $bad = [pscustomobject]@{ EmployeeId = 'E10001'; FirstName = 'Ada' }
        { Test-LabEmployeeRecord -Records @($bad) -Config $cfg } | Should -Throw '*missing required column*'
    }
}

Describe 'Account naming' {
    It 'normalizes accents and punctuation' {
        # "Jos" + e-acute, written as an escape so the test file stays ASCII (PowerShell 5.1
        # reads BOM-less UTF-8 files as ANSI and would mangle a literal accent).
        ConvertTo-LabSamBase -FirstName "Jos$([char]0x00E9)" -LastName "O'Neil" | Should -Be 'jose.oneil'
        ConvertTo-LabSamBase -FirstName 'Ana' -LastName 'Van Dyke' | Should -Be 'ana.vandyke'
    }
    It 'truncates to the 20-character sAMAccountName limit' {
        $s = ConvertTo-LabSamBase -FirstName 'Maximiliana' -LastName 'Vanderberghe'
        $s.Length | Should -BeLessOrEqual 20
        $s | Should -Be 'maximiliana.vanderbe'
    }
    It 'adds a numeric suffix on collision (case-insensitive)' {
        $taken = New-LabTakenNameSet @('ALEX.KIM')
        Get-LabUniqueSamAccountName -Base 'alex.kim' -Taken $taken | Should -Be 'alex.kim2'
        Get-LabUniqueSamAccountName -Base 'alex.kim' -Taken $taken | Should -Be 'alex.kim3'
    }
    It 'keeps suffixed names within 20 characters' {
        $taken = New-LabTakenNameSet @('maximiliana.vanderbe')
        $n = Get-LabUniqueSamAccountName -Base 'maximiliana.vanderbe' -Taken $taken
        $n | Should -Be 'maximiliana.vanderb2'
        $n.Length | Should -Be 20
    }
    It 'derives admin account names with the adm- prefix within 20 characters' {
        Get-LabAdminSamAccountName 'ada.ito' | Should -Be 'adm-ada.ito'
        (Get-LabAdminSamAccountName 'maximiliana.vanderbe').Length | Should -BeLessOrEqual 20
    }
}

Describe 'Role to group mapping' {
    It 'gives a manager the department group plus GG-Managers' {
        Get-LabDesiredGroups -Config $cfg -Department 'FIN' -Title 'Finance Manager' | Should -Be @('GG-Finance', 'GG-Managers')
    }
    It 'never treats manually approved project groups as managed' {
        Get-LabManagedGroups $cfg | Should -Not -Contain 'GG-Project-Atlas'
        Get-LabManagedGroups $cfg | Should -Contain 'GG-IT-Helpdesk'
    }
}

Describe 'Lifecycle planning' {
    It 'onboards a new employee into the department OU with birthright groups' {
        $p = Get-Plan @(New-Row)
        $p[0].Action | Should -Be 'Create'
        $p[0].SamAccountName | Should -Be 'ada.ito'
        $p[0].TargetOU | Should -Be "OU=Engineering,OU=Users,OU=Corp,$dom"
        $p[0].AddGroups | Should -Be @('GG-Engineering')
        $p[0].Attributes.Department | Should -Be 'Engineering'
        $p[0].Admin | Should -BeNullOrEmpty
    }
    It 'gives two new people with the same name distinct accounts in one run' {
        $p = Get-Plan @((New-Row -Id E10001 -First Alex -Last Kim), (New-Row -Id E10002 -First Alex -Last Kim -Dept FIN -Title Accountant)) -Taken @('alex.kim')
        $p.SamAccountName | Should -Be @('alex.kim2', 'alex.kim3')
    }
    It 'creates a separate admin account for a Systems Administrator' {
        $p = Get-Plan @(New-Row -Dept IT -Title 'Systems Administrator')
        $p[0].AddGroups | Should -Be @('GG-IT', 'GG-IT-Helpdesk')
        $p[0].Admin.Action | Should -Be 'Create'
        $p[0].Admin.SamAccountName | Should -Be 'adm-ada.ito'
        $p[0].Admin.AddGroups | Should -Be @('GG-Admin-IdentityOps')
    }
    It 'is idempotent: an account that matches the record produces NoChange' {
        $row = New-Row
        $p = Get-Plan @($row) (New-Snapshot -Users @{ E10001 = (New-SnapUser $row) })
        $p[0].Action | Should -Be 'NoChange'
    }
    It 'transfers departments: moves OU, swaps managed groups, preserves unmanaged access' {
        $old = New-Row
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser $old -Groups @('GG-Engineering', 'GG-Project-Atlas')) }
        $p = Get-Plan @(New-Row -Dept FIN -Title 'Accountant') $snap
        $p[0].Action | Should -Be 'Update'
        $p[0].Move | Should -BeTrue
        $p[0].TargetOU | Should -Be "OU=Finance,OU=Users,OU=Corp,$dom"
        $p[0].AddGroups | Should -Be @('GG-Finance')
        $p[0].RemoveGroups | Should -Be @('GG-Engineering')
        $p[0].RemoveGroups | Should -Not -Contain 'GG-Project-Atlas'
        $p[0].Attributes.Department | Should -Be 'Finance'
    }
    It 'promotes within a department: adds GG-Managers without moving' {
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser (New-Row)) }
        $p = Get-Plan @(New-Row -Title 'Engineering Manager') $snap
        $p[0].Move | Should -BeFalse
        $p[0].AddGroups | Should -Be @('GG-Managers')
        $p[0].Attributes.Title | Should -Be 'Engineering Manager'
    }
    It 'updates a name change without renaming the account' {
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser (New-Row)) }
        $p = Get-Plan @(New-Row -Last 'Ito-Garcia') $snap
        $p[0].SamAccountName | Should -Be 'ada.ito'
        $p[0].Attributes.Keys | Should -Be @('Surname', 'DisplayName')
    }
    It 'offboards: disable, move to Disabled, remove ALL groups, disable the admin account' {
        $row = New-Row -Dept IT -Title 'Systems Administrator'
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser $row -Groups @('GG-IT', 'GG-IT-Helpdesk', 'GG-Project-Atlas')) } `
                             -Admins @{ E10001 = [pscustomobject]@{ SamAccountName = 'adm-ada.ito'; Enabled = $true; Groups = @('GG-Admin-IdentityOps') } }
        $p = Get-Plan @(New-Row -Dept IT -Title 'Systems Administrator' -Status Terminated) $snap
        $p[0].Action | Should -Be 'Offboard'
        $p[0].Disable | Should -BeTrue
        $p[0].Move | Should -BeTrue
        $p[0].TargetOU | Should -Be "OU=Disabled,OU=Users,OU=Corp,$dom"
        $p[0].RemoveGroups | Should -Be @('GG-IT', 'GG-IT-Helpdesk', 'GG-Project-Atlas')
        $p[0].Admin.Action | Should -Be 'Disable'
        $p[0].Admin.RemoveGroups | Should -Be @('GG-Admin-IdentityOps')
    }
    It 'reports a completed offboarding as NoChange on rerun' {
        $row = New-Row -Status Terminated
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser (New-Row) -Enabled $false -Groups @() -ParentDN "OU=Disabled,OU=Users,OU=Corp,$dom") }
        (Get-Plan @($row) $snap)[0].Action | Should -Be 'NoChange'
    }
    It 'skips a terminated employee who never had an account' {
        (Get-Plan @(New-Row -Status Terminated))[0].Action | Should -Be 'Skip'
    }
    It 'rehires: enables, moves back and restores birthright groups' {
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser (New-Row) -Enabled $false -Groups @() -ParentDN "OU=Disabled,OU=Users,OU=Corp,$dom") }
        $p = Get-Plan @(New-Row) $snap
        $p[0].Action | Should -Be 'Update'
        $p[0].Enable | Should -BeTrue
        $p[0].Move | Should -BeTrue
        $p[0].AddGroups | Should -Be @('GG-Engineering')
    }
    It 'disables the admin account when a Systems Administrator changes role' {
        $old = New-Row -Dept IT -Title 'Systems Administrator'
        $snap = New-Snapshot -Users @{ E10001 = (New-SnapUser $old) } `
                             -Admins @{ E10001 = [pscustomobject]@{ SamAccountName = 'adm-ada.ito'; Enabled = $true; Groups = @('GG-Admin-IdentityOps') } }
        $p = Get-Plan @(New-Row -Dept IT -Title 'Helpdesk Technician') $snap
        $p[0].Admin.Action | Should -Be 'Disable'
    }
    It 'reports, but never offboards, an active account missing from the file' {
        $snap = New-Snapshot -Users @{ E10099 = (New-SnapUser (New-Row -Id E10099) -Sam 'gone.user') }
        $p = Get-Plan @() $snap
        $p[0].Action | Should -Be 'Orphan'
        $p[0].Disable | Should -BeFalse
    }
    It 'refuses to act when two AD accounts share an employeeID' {
        (Get-Plan @(New-Row) (New-Snapshot -Conflicts @('E10001')))[0].Action | Should -Be 'Conflict'
    }
}

Describe 'Safety circuit breakers' {
    BeforeAll {
        function New-OffboardItem([bool]$Disable = $true) { [pscustomobject]@{ Action = 'Offboard'; Disable = $Disable } }
    }
    It 'blocks a feed with more than 10% invalid rows' {
        (Test-LabPlanSafety -Plan @() -InvalidCount 11 -TotalRows 100).Safe | Should -BeFalse
        (Test-LabPlanSafety -Plan @() -InvalidCount 10 -TotalRows 100).Safe | Should -BeTrue
    }
    It 'blocks mass terminations above max(5, 10% of active accounts)' {
        $plan = @(1..11 | ForEach-Object { New-OffboardItem })
        $r = Test-LabPlanSafety -Plan $plan -ActiveAccountCount 100
        $r.Safe | Should -BeFalse
        $r.OffboardLimit | Should -Be 10
        (Test-LabPlanSafety -Plan $plan -ActiveAccountCount 100 -AllowMassOffboard).Safe | Should -BeTrue
    }
    It 'uses a floor of 5 for small organizations' {
        (Test-LabPlanSafety -Plan @(1..5 | ForEach-Object { New-OffboardItem }) -ActiveAccountCount 10).Safe | Should -BeTrue
        (Test-LabPlanSafety -Plan @(1..6 | ForEach-Object { New-OffboardItem }) -ActiveAccountCount 10).Safe | Should -BeFalse
    }
    It 'does not count already-disabled accounts as new terminations' {
        $plan = @(1..20 | ForEach-Object { New-OffboardItem -Disable $false })
        (Test-LabPlanSafety -Plan $plan -ActiveAccountCount 100).NewTerminations | Should -Be 0
    }
}
