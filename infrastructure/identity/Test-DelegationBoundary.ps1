<#
.SYNOPSIS
    Functional test of AD delegation: proves what a helpdesk account CAN and
    CANNOT do, using real authentication instead of reading ACLs.

.DESCRIPTION
    Run ON DC01 as a domain administrator, after Deploy-IdentityFoundation.ps1.

    Creates three temporary accounts, all named zz-test-* so they're easy to spot:
      zz-test-helpdesk  Corp/Users/Information Technology, member of GG-IT-Helpdesk
      zz-test-user      Corp/Users/Finance, an ordinary employee
      adm-zz-test       Admin/Accounts, a privileged account outside Corp

    Then it acts AS zz-test-helpdesk (with -Credential) and checks the result:
      EXPECT ALLOW  reset zz-test-user's password
      EXPECT ALLOW  force zz-test-user to change password at next logon (pwdLastSet)
      EXPECT ALLOW  unlock zz-test-user (lockoutTime)
      EXPECT DENY   reset adm-zz-test's password      (tier boundary)
      EXPECT DENY   add itself to DL-FS-Finance-Modify (privilege escalation)
      EXPECT DENY   create a user in Corp/Users        (helpdesk isn't IdentityOps)
      EXPECT DENY   change zz-test-user's description  (only the delegated attributes)

    Passwords are random SecureStrings from New-LabRandomPassword. They're never
    converted to plain text, displayed, or logged. The accounts are always
    deleted at the end (in a finally block), and every create, delete and test
    result is written to the audit log (component 'delegation-test').

    Exits 1 if any expectation fails.
#>
[CmdletBinding()]
param([string]$ConfigPath)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).ProviderPath
Import-Module (Join-Path $repo 'modules\LabCommon\LabCommon.psm1') -Force
Import-Module ActiveDirectory -Verbose:$false

$cfg    = if ($ConfigPath) { Get-LabConfig -Path $ConfigPath } else { Get-LabConfig }
$runId  = Start-LabRun -Component 'delegation-test'
$server = (Get-ADDomainController).HostName       # pin every call to one DC
$dn     = { param($p) $x = @($p -split '/'); [array]::Reverse($x); (($x | ForEach-Object { "OU=$_" }) -join ',') + ",$($cfg.DomainDN)" }

$accounts = @(
    @{ Sam = 'zz-test-helpdesk'; OU = 'Corp/Users/Information Technology'; Groups = @('GG-IT', 'GG-IT-Helpdesk') }
    @{ Sam = 'zz-test-user';     OU = 'Corp/Users/Finance';                Groups = @('GG-Finance') }
    @{ Sam = 'adm-zz-test';      OU = 'Admin/Accounts';                    Groups = @() }
)
$results = New-Object System.Collections.Generic.List[object]

function Test-Expectation {
    # Runs $Action as the helpdesk account and compares the outcome with $Expect.
    param([string]$Name, [ValidateSet('Allow', 'Deny')][string]$Expect, [scriptblock]$Action)
    $outcome = 'Allow'; $detail = ''
    try { & $Action | Out-Null }
    catch {
        $detail = $_.Exception.GetType().Name + ': ' + ($_.Exception.Message -split "`n")[0]
        # Only a real authorization failure counts as Deny. Any other error (bad
        # parameter, network, logon failure) is 'Error', so a broken test can't
        # pass as "correctly denied".
        $outcome = if ($_.Exception -is [System.UnauthorizedAccessException] -or
                       $detail -match 'Access is denied|Insufficient access rights') { 'Deny' } else { 'Error' }
    }
    $pass = $outcome -eq $Expect
    $results.Add([pscustomobject]@{ Test = $Name; Expected = $Expect; Actual = $outcome; Pass = $pass; Detail = $detail })
    Write-LabLog -Operation 'DelegationTest' -Target $Name -Result $(if ($pass) { 'Success' } else { 'Failed' }) `
        -Message "expected $Expect, got $outcome" -Data @{ detail = $detail }
}

try {
    # --- Arrange: leftovers from an interrupted earlier run are removed first (idempotent setup)
    foreach ($a in $accounts) {
        $old = Get-ADUser -Filter "SamAccountName -eq '$($a.Sam)'" -Server $server
        if ($old) {
            Remove-ADUser -Identity $old -Server $server -Confirm:$false
            Write-LabLog -Operation 'RemoveStaleTestUser' -Target $a.Sam -Result Changed
        }
    }
    $helpdeskPw = New-LabRandomPassword
    foreach ($a in $accounts) {
        $pw = if ($a.Sam -eq 'zz-test-helpdesk') { $helpdeskPw } else { New-LabRandomPassword }
        New-ADUser -Name $a.Sam -SamAccountName $a.Sam -UserPrincipalName "$($a.Sam)@$($cfg.DnsDomain)" `
            -Path (& $dn $a.OU) -AccountPassword $pw -Enabled $true -Description 'TEMPORARY delegation test account' -Server $server
        foreach ($g in $a.Groups) { Add-ADGroupMember -Identity $g -Members $a.Sam -Server $server }
        Write-LabLog -Operation 'CreateTestUser' -Target $a.Sam -Result Changed -Message "OU=$($a.OU); groups=$($a.Groups -join ',')"
    }
    $cred = New-Object System.Management.Automation.PSCredential ("$($cfg.NetBIOS)\zz-test-helpdesk", $helpdeskPw)

    # Prove the credential works before testing permissions, so a "Deny" can't just mean "logon failed".
    Test-Expectation 'Helpdesk can authenticate (read own account)' Allow {
        Get-ADUser zz-test-helpdesk -Server $server -Credential $cred
    }

    # --- Act + Assert
    Test-Expectation 'Reset password: Corp user' Allow {
        Set-ADAccountPassword zz-test-user -Reset -NewPassword (New-LabRandomPassword) -Server $server -Credential $cred
    }
    Test-Expectation 'Force change at next logon: Corp user' Allow {
        Set-ADUser zz-test-user -ChangePasswordAtLogon $true -Server $server -Credential $cred
    }
    Test-Expectation 'Unlock: Corp user' Allow {
        Unlock-ADAccount zz-test-user -Server $server -Credential $cred
    }
    Test-Expectation 'Reset password: Admin-tier account' Deny {
        Set-ADAccountPassword adm-zz-test -Reset -NewPassword (New-LabRandomPassword) -Server $server -Credential $cred
    }
    Test-Expectation 'Add self to DL-FS-Finance-Modify' Deny {
        Add-ADGroupMember DL-FS-Finance-Modify -Members zz-test-helpdesk -Server $server -Credential $cred
    }
    Test-Expectation 'Create user in Corp/Users' Deny {
        New-ADUser -Name zz-test-rogue -Path (& $dn 'Corp/Users') -Server $server -Credential $cred
    }
    Test-Expectation 'Modify non-delegated attribute (description)' Deny {
        Set-ADUser zz-test-user -Description 'tampered' -Server $server -Credential $cred
    }
}
finally {
    # --- Cleanup always runs, even after a failure
    foreach ($sam in @($accounts.Sam) + 'zz-test-rogue') {
        $u = Get-ADUser -Filter "SamAccountName -eq '$sam'" -Server $server
        if ($u) {
            try {
                Remove-ADUser -Identity $u -Server $server -Confirm:$false
                Write-LabLog -Operation 'DeleteTestUser' -Target $sam -Result Changed
            } catch { Write-LabLog -Operation 'DeleteTestUser' -Target $sam -Result Failed -Message $_.Exception.Message }
        }
    }
    $left = @(Get-ADUser -Filter "SamAccountName -like 'zz-test*' -or SamAccountName -eq 'adm-zz-test'" -Server $server)
    Write-LabLog -Operation 'CleanupCheck' -Target 'zz-test*' -Result $(if ($left) { 'Failed' } else { 'Success' }) -Message "$($left.Count) test accounts remain"
}

Write-Host "`nRun $runId"
$results | Format-Table Test, Expected, Actual, Pass -AutoSize | Out-String -Width 200 | Write-Host
$results | Where-Object { -not $_.Pass -or $_.Actual -eq 'Deny' } | ForEach-Object { Write-Host ("  {0}: {1}" -f $_.Test, $_.Detail) -ForegroundColor DarkGray }
$failed = @($results | Where-Object { -not $_.Pass }).Count
Write-Host ("{0} tests, {1} passed, {2} failed" -f $results.Count, ($results.Count - $failed), $failed)
if ($failed -or $left) { exit 1 }
