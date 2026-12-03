# Integration tests: departmental SMB + NTFS permissions, tested with REAL logons.
# Run ON DC01 after Deploy-FileShares.ps1. Creates three temporary users
# (employeeID E9xxxx) with random passwords held only in memory, connects to
# each share AS those users, then deletes them.
BeforeAll {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
    Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
    Import-Module ActiveDirectory -Verbose:$false
    $script:cfg = Import-PowerShellDataFile (Join-Path $repo 'data\org-config.psd1')
    $dom = (Get-ADDomain).DistinguishedName

    $script:people = @{}
    # Each identity connects through a different server alias: Windows allows only one
    # set of credentials per server name per logon session (error 1219).
    $defs = @(
        @{ Key = 'fin'; Sam = 'zz-share-fin'; Id = 'E90101'; OU = 'Finance'; Groups = @('GG-Finance'); Server = "$env:COMPUTERNAME.$env:USERDNSDOMAIN" }
        @{ Key = 'hr';  Sam = 'zz-share-hr';  Id = 'E90102'; OU = 'Human Resources'; Groups = @('GG-HR'); Server = $env:COMPUTERNAME }
        @{ Key = 'mgr'; Sam = 'zz-share-mgr'; Id = 'E90103'; OU = 'Finance'; Groups = @('GG-Finance', 'GG-Managers'); Server = '10.10.10.10' }
    )
    Get-ADUser -LDAPFilter '(employeeID=E901*)' | Remove-ADUser -Confirm:$false
    foreach ($d in $defs) {
        $pw = New-LabRandomPassword
        New-ADUser -Name $d.Sam -SamAccountName $d.Sam -UserPrincipalName "$($d.Sam)@$($cfg.DnsDomain)" -EmployeeID $d.Id `
            -Path "OU=$($d.OU),OU=Users,OU=Corp,$dom" -AccountPassword $pw -Enabled $true -Description 'TEMPORARY share access test'
        foreach ($g in $d.Groups) { Add-ADGroupMember $g -Members $d.Sam }
        $people[$d.Key] = @{ Cred = New-Object System.Management.Automation.PSCredential ("$($cfg.NetBIOS)\$($d.Sam)", $pw); Server = $d.Server }
    }

    function Test-ShareAccess {
        <# Connects to \\server\share as the person and tries to read or write. Returns Allow / Deny / Error. #>
        param([string]$Who, [string]$Share, [ValidateSet('Read', 'Write')][string]$Mode)
        $p = $people[$Who]
        $drive = 'zzt' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        $unc = "\\$($p.Server)\$Share"
        try {
            # The PSDrive opens the SMB connection with the person's credentials. The I/O
            # then goes through .NET on the UNC path, which reuses that connection.
            # (PowerShell 5.1's Set-Content mis-resolves paths on credentialed UNC drives.)
            New-PSDrive -Name $drive -PSProvider FileSystem -Root $unc -Credential $p.Cred -ErrorAction Stop | Out-Null
            if ($Mode -eq 'Read') { [IO.Directory]::GetFileSystemEntries($unc) | Out-Null }
            else {
                $f = Join-Path $unc "zz-write-test-$Who.txt"
                [IO.File]::WriteAllText($f, 'test')
                [IO.File]::Delete($f)
            }
            'Allow'
        } catch {
            if ($_.Exception.Message -match 'denied|unauthori' -or $_.Exception -is [UnauthorizedAccessException]) { 'Deny' }
            else { "Error: $($_.Exception.Message)" }
        } finally {
            Remove-PSDrive -Name $drive -Force -ErrorAction SilentlyContinue
        }
    }
}

AfterAll {
    Get-ADUser -LDAPFilter '(employeeID=E901*)' | Remove-ADUser -Confirm:$false
}

Describe 'Share configuration' {
    It 'share <Name>: ABE on, broad share permissions, exact NTFS ACL with inheritance off' -ForEach @(
        @{ Name = 'Engineering' }, @{ Name = 'IT' }, @{ Name = 'HR' }, @{ Name = 'Finance' },
        @{ Name = 'Company' }, @{ Name = 'Management' }, @{ Name = 'Atlas' }
    ) {
        $sh = Get-SmbShare -Name $Name
        [string]$sh.FolderEnumerationMode | Should -Be 'AccessBased'
        @(Get-SmbShareAccess -Name $Name | ForEach-Object { "$($_.AccountName)=$($_.AccessRight)" } | Sort-Object) |
            Should -Be @('BUILTIN\Administrators=Full', 'NT AUTHORITY\Authenticated Users=Change')
        $acl = Get-Acl $sh.Path
        $acl.AreAccessRulesProtected | Should -BeTrue
        $ids = @($acl.Access.IdentityReference.Value)
        $ids | Should -Not -Contain 'BUILTIN\Users'
        $ids | Should -Not -Contain 'Everyone'
        $ids | Should -Not -Contain 'NT AUTHORITY\Authenticated Users'
    }
}

Describe 'Effective access with real logons' {
    It '<Who> <Mode> \\DC01\<Share> -> <Expect>' -ForEach @(
        @{ Who = 'fin'; Share = 'Finance';    Mode = 'Write'; Expect = 'Allow' }
        @{ Who = 'fin'; Share = 'HR';         Mode = 'Read';  Expect = 'Deny'  }
        @{ Who = 'fin'; Share = 'Engineering'; Mode = 'Read'; Expect = 'Deny'  }
        @{ Who = 'fin'; Share = 'Company';    Mode = 'Read';  Expect = 'Allow' }
        @{ Who = 'fin'; Share = 'Company';    Mode = 'Write'; Expect = 'Deny'  }
        @{ Who = 'fin'; Share = 'Management'; Mode = 'Read';  Expect = 'Deny'  }
        @{ Who = 'hr';  Share = 'HR';         Mode = 'Write'; Expect = 'Allow' }
        @{ Who = 'hr';  Share = 'Finance';    Mode = 'Read';  Expect = 'Deny'  }
        @{ Who = 'mgr'; Share = 'Management'; Mode = 'Write'; Expect = 'Allow' }
        @{ Who = 'mgr'; Share = 'Company';    Mode = 'Write'; Expect = 'Allow' }
        @{ Who = 'mgr'; Share = 'Atlas';      Mode = 'Read';  Expect = 'Deny'  }
    ) {
        Test-ShareAccess -Who $Who -Share $Share -Mode $Mode | Should -Be $Expect
    }
}
