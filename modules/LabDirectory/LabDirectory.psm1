<#
    LabDirectory - idempotent "ensure desired state" helpers for AD, NTFS, and SMB.

    Every Set-Lab* function follows the same contract:
      1. Read the current state.
      2. Compare it with the desired state.
      3. Change only what differs (honoring -WhatIf through ShouldProcess).
      4. Log exactly one result per object: NoChange | Changed | WhatIf | Failed.
    Running a function twice therefore produces "NoChange" the second time.

    Scripts that call these functions should pass -WhatIf:$WhatIfPreference
    explicitly, because preference variables don't flow from a script into a module.
#>
Set-StrictMode -Version Latest
# Reuse an already-loaded LabCommon instead of nesting a second copy. Module
# state (RunId, component, log root) lives per loaded copy, so two copies would
# split one run's audit records across two RunIds.
if (-not (Get-Command Write-LabLog -ErrorAction SilentlyContinue)) {
    Import-Module (Join-Path $PSScriptRoot '..\LabCommon\LabCommon.psm1') -Global
}
Import-Module ActiveDirectory -Verbose:$false

#region Helpers ---------------------------------------------------------------

# ConvertTo-LabDistinguishedName and Get-LabParentDN live in LabCommon (pure,
# unit-testable without the ActiveDirectory module).

function Test-LabADObject {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DistinguishedName)
    try { [bool](Get-ADObject -Identity $DistinguishedName -ErrorAction Stop) } catch { $false }
}

function Resolve-LabSid {
    # 'GG-Finance' / 'CORP\GG-Finance' / 'BUILTIN\Administrators' -> SecurityIdentifier
    param([Parameter(Mandatory)][string]$Identity)
    $name = if ($Identity -match '\\') { $Identity } else { "$env:USERDOMAIN\$Identity" }
    (New-Object System.Security.Principal.NTAccount $name).Translate([System.Security.Principal.SecurityIdentifier])
}

#endregion

#region OUs and groups --------------------------------------------------------

function Set-LabOrganizationalUnit {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$DomainDN,
        [string]$Description
    )
    $dn = ConvertTo-LabDistinguishedName -Path $Path -DomainDN $DomainDN
    if (Test-LabADObject $dn) {
        $ou = Get-ADOrganizationalUnit -Identity $dn -Properties Description, ProtectedFromAccidentalDeletion
        $fix = @{}
        if ($Description -and $ou.Description -ne $Description) { $fix.Description = $Description }
        if (-not $ou.ProtectedFromAccidentalDeletion) { $fix.ProtectedFromAccidentalDeletion = $true }
        if ($fix.Count -eq 0) { Write-LabLog -Operation 'EnsureOU' -Target $dn -Result NoChange; return }
        if ($PSCmdlet.ShouldProcess($dn, "Update OU ($($fix.Keys -join ', '))")) {
            Set-ADOrganizationalUnit -Identity $dn @fix
            Write-LabLog -Operation 'EnsureOU' -Target $dn -Result Changed -Message "Updated $($fix.Keys -join ', ')"
        } else { Write-LabLog -Operation 'EnsureOU' -Target $dn -Result WhatIf -Message "Would update $($fix.Keys -join ', ')" }
        return
    }
    if ($PSCmdlet.ShouldProcess($dn, 'Create OU')) {
        New-ADOrganizationalUnit -Name ($Path -split '/')[-1] -Path (Get-LabParentDN $dn) `
            -Description $Description -ProtectedFromAccidentalDeletion $true
        Write-LabLog -Operation 'EnsureOU' -Target $dn -Result Changed -Message 'Created'
    } else { Write-LabLog -Operation 'EnsureOU' -Target $dn -Result WhatIf -Message 'Would create' }
}

function Set-LabGroup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Global', 'DomainLocal', 'Universal')][string]$Scope,
        [Parameter(Mandatory)][string]$OuDN,
        [string]$Description
    )
    $g = Get-ADGroup -Filter "SamAccountName -eq '$Name'" -Properties Description
    if (-not $g) {
        if ($PSCmdlet.ShouldProcess($Name, "Create $Scope security group in $OuDN")) {
            New-ADGroup -Name $Name -SamAccountName $Name -GroupScope $Scope -GroupCategory Security `
                -Path $OuDN -Description $Description
            Write-LabLog -Operation 'EnsureGroup' -Target $Name -Result Changed -Message "Created ($Scope)"
        } else { Write-LabLog -Operation 'EnsureGroup' -Target $Name -Result WhatIf -Message "Would create ($Scope)" }
        return
    }

    # Scope drift is reported, not auto-fixed: converting scope can break existing nesting.
    if ([string]$g.GroupScope -ne $Scope) {
        Write-LabLog -Operation 'EnsureGroup' -Target $Name -Result Failed `
            -Message "Scope drift: is $($g.GroupScope), expected $Scope. Fix manually after reviewing nesting."
        return
    }
    $changes = @()
    if ((Get-LabParentDN $g.DistinguishedName) -ne $OuDN) {
        if ($PSCmdlet.ShouldProcess($Name, "Move to $OuDN")) { Move-ADObject -Identity $g.DistinguishedName -TargetPath $OuDN }
        $changes += 'moved'
    }
    if ($Description -and $g.Description -ne $Description) {
        if ($PSCmdlet.ShouldProcess($Name, 'Update description')) { Set-ADGroup -Identity $g.ObjectGUID -Description $Description }
        $changes += 'description'
    }
    $result = if (-not $changes) { 'NoChange' } elseif ($WhatIfPreference) { 'WhatIf' } else { 'Changed' }
    Write-LabLog -Operation 'EnsureGroup' -Target $Name -Result $result -Message ($changes -join ', ')
}

function Set-LabGroupMember {
    <#
    .SYNOPSIS Makes a group's members match a list exactly (-Mode Exact) or adds missing ones (-Mode Add).
    .DESCRIPTION Exact is for structural nesting (DL <- GG), which only automation owns.
                 Don't use Exact on groups that people also manage by hand.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Group,
        [string[]]$Members = @(),
        [ValidateSet('Exact', 'Add')][string]$Mode = 'Exact'
    )
    try {
        $current = @(Get-ADGroupMember -Identity $Group -ErrorAction Stop | ForEach-Object { $_.SamAccountName })
    } catch {
        if ($WhatIfPreference) {
            Write-LabLog -Operation 'EnsureMembers' -Target $Group -Result WhatIf -Message "Would set members: $($Members -join ', ')"
            return
        }
        throw
    }
    $toAdd    = @($Members | Where-Object { $current -notcontains $_ })
    $toRemove = if ($Mode -eq 'Exact') { @($current | Where-Object { $Members -notcontains $_ }) } else { @() }

    if (-not $toAdd -and -not $toRemove) {
        Write-LabLog -Operation 'EnsureMembers' -Target $Group -Result NoChange
        return
    }
    $msg = (@($toAdd | ForEach-Object { "+$_" }) + @($toRemove | ForEach-Object { "-$_" })) -join ' '
    if ($PSCmdlet.ShouldProcess($Group, "Membership $msg")) {
        if ($toAdd)    { Add-ADGroupMember    -Identity $Group -Members $toAdd }
        if ($toRemove) { Remove-ADGroupMember -Identity $Group -Members $toRemove -Confirm:$false }
        Write-LabLog -Operation 'EnsureMembers' -Target $Group -Result Changed -Message $msg
    } else { Write-LabLog -Operation 'EnsureMembers' -Target $Group -Result WhatIf -Message $msg }
}

function Set-LabDefaultComputerContainer {
    <# Points new computer joins at an OU (redircmp), so GPOs apply from the first boot. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$OuDN)
    $current = (Get-ADDomain).ComputersContainer
    if ($current -eq $OuDN) { Write-LabLog -Operation 'DefaultComputerOU' -Target $OuDN -Result NoChange; return }
    if ($PSCmdlet.ShouldProcess($OuDN, "Redirect default computer container (was $current)")) {
        $out = & redircmp.exe $OuDN 2>&1
        if ($LASTEXITCODE -ne 0) { throw "redircmp failed: $out" }
        Write-LabLog -Operation 'DefaultComputerOU' -Target $OuDN -Result Changed -Message "Was $current"
    } else { Write-LabLog -Operation 'DefaultComputerOU' -Target $OuDN -Result WhatIf -Message "Was $current" }
}

#endregion

#region AD delegation ---------------------------------------------------------

function Get-LabSchemaGuid {
    # Looks up GUIDs from the live schema instead of hard-coding them.
    param([Parameter(Mandatory)][string]$LdapDisplayName)
    $schemaNC = (Get-ADRootDSE).schemaNamingContext
    $o = Get-ADObject -SearchBase $schemaNC -LDAPFilter "(lDAPDisplayName=$LdapDisplayName)" -Properties schemaIDGUID
    if (-not $o) { throw "Schema object '$LdapDisplayName' not found." }
    [guid]$o.schemaIDGUID
}

function Get-LabExtendedRightGuid {
    param([Parameter(Mandatory)][string]$DisplayName)
    $configNC = (Get-ADRootDSE).configurationNamingContext
    $o = Get-ADObject -SearchBase "CN=Extended-Rights,$configNC" -LDAPFilter "(displayName=$DisplayName)" -Properties rightsGuid
    if (-not $o) { throw "Extended right '$DisplayName' not found." }
    [guid]$o.rightsGuid
}

function Get-LabDelegationRule {
    # Expands a delegation template into the exact ACEs it needs.
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][System.Security.Principal.SecurityIdentifier]$Sid)
    $AR  = [System.DirectoryServices.ActiveDirectoryRights]
    $Inh = [System.DirectoryServices.ActiveDirectorySecurityInheritance]
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    switch ($Template) {
        'HelpdeskPasswordReset' {
            # Reset password + read/write pwdLastSet (force change at next logon)
            # + read/write lockoutTime (unlock), on user objects below the OU only.
            $user = Get-LabSchemaGuid 'user'
            New-Object System.DirectoryServices.ActiveDirectoryAccessRule($Sid, $AR::ExtendedRight, $allow,
                (Get-LabExtendedRightGuid 'Reset Password'), $Inh::Descendents, $user)
            foreach ($attr in 'pwdLastSet', 'lockoutTime') {
                New-Object System.DirectoryServices.ActiveDirectoryAccessRule($Sid,
                    ($AR::ReadProperty -bor $AR::WriteProperty), $allow, (Get-LabSchemaGuid $attr), $Inh::Descendents, $user)
            }
        }
        'FullControl' {
            New-Object System.DirectoryServices.ActiveDirectoryAccessRule($Sid, $AR::GenericAll, $allow, $Inh::All)
        }
        default { throw "Unknown delegation template '$Template'." }
    }
}

function Set-LabOuDelegation {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$OuDN,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][ValidateSet('HelpdeskPasswordReset', 'FullControl')][string]$Template
    )
    try { $sid = Resolve-LabSid $Group } catch {
        if ($WhatIfPreference) { Write-LabLog -Operation 'EnsureDelegation' -Target "$Group@$OuDN" -Result WhatIf -Message "Would grant $Template"; return }
        throw
    }
    $acl = Get-Acl -Path "AD:\$OuDN"
    $existing = @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) |
        Where-Object { $_.IdentityReference -eq $sid })
    $missing = @(Get-LabDelegationRule -Template $Template -Sid $sid | Where-Object {
        $want = $_
        -not ($existing | Where-Object {
            $_.ActiveDirectoryRights -eq $want.ActiveDirectoryRights -and $_.ObjectType -eq $want.ObjectType -and
            $_.InheritedObjectType -eq $want.InheritedObjectType -and $_.InheritanceType -eq $want.InheritanceType -and
            $_.AccessControlType -eq $want.AccessControlType })
    })
    if (-not $missing) { Write-LabLog -Operation 'EnsureDelegation' -Target "$Group@$OuDN" -Result NoChange -Message $Template; return }
    if ($PSCmdlet.ShouldProcess("$Group on $OuDN", "Grant $Template ($($missing.Count) ACEs)")) {
        foreach ($rule in $missing) { $acl.AddAccessRule($rule) }
        Set-Acl -Path "AD:\$OuDN" -AclObject $acl
        Write-LabLog -Operation 'EnsureDelegation' -Target "$Group@$OuDN" -Result Changed -Message "$Template (+$($missing.Count) ACEs)"
    } else { Write-LabLog -Operation 'EnsureDelegation' -Target "$Group@$OuDN" -Result WhatIf -Message "Would grant $Template" }
}

#endregion

#region NTFS and SMB ----------------------------------------------------------

function Get-LabDesiredFolderRule {
    param([string[]]$Modify, [string[]]$Read)
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $none    = [System.Security.AccessControl.PropagationFlags]::None
    $allow   = [System.Security.AccessControl.AccessControlType]::Allow
    $rules = @(
        @{ Sid = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18';     Rights = 'FullControl' }    # SYSTEM
        @{ Sid = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544'; Rights = 'FullControl' }    # Administrators
    )
    foreach ($m in $Modify) { $rules += @{ Sid = Resolve-LabSid $m; Rights = 'Modify' } }
    foreach ($r in $Read)   { $rules += @{ Sid = Resolve-LabSid $r; Rights = 'ReadAndExecute' } }
    foreach ($r in $rules) {
        New-Object System.Security.AccessControl.FileSystemAccessRule($r.Sid,
            [System.Security.AccessControl.FileSystemRights]$r.Rights, $inherit, $none, $allow)
    }
}

function Set-LabFolderAcl {
    <#
    .SYNOPSIS Makes a folder's NTFS ACL match exactly: inheritance off, SYSTEM/Administrators full, listed groups Modify/Read.
    .DESCRIPTION Exact match matters for least privilege: anything extra (such as the
                 inherited "Users: Read" from C:\) is access nobody approved.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [string[]]$Modify = @(), [string[]]$Read = @())

    if (-not (Test-Path $Path)) {
        if ($PSCmdlet.ShouldProcess($Path, 'Create folder')) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
        else { Write-LabLog -Operation 'EnsureFolderAcl' -Target $Path -Result WhatIf -Message 'Would create folder and set ACL'; return }
    }
    try { $desired = @(Get-LabDesiredFolderRule -Modify $Modify -Read $Read) } catch {
        if ($WhatIfPreference) { Write-LabLog -Operation 'EnsureFolderAcl' -Target $Path -Result WhatIf -Message 'Would set ACL (groups not created yet)'; return }
        throw
    }

    $dir = Get-Item $Path
    $acl = $dir.GetAccessControl('Access')
    $current = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    $key = { param($r) '{0}|{1}|{2}|{3}|{4}' -f $r.IdentityReference.Value, [int]$r.FileSystemRights, [int]$r.InheritanceFlags, [int]$r.AccessControlType, $r.IsInherited }
    $currentKeys = @($current | ForEach-Object { & $key $_ } | Sort-Object)
    $desiredKeys = @($desired | ForEach-Object { & $key $_ } | Sort-Object)   # IsInherited is False for new rules

    $inSync = $acl.AreAccessRulesProtected -and (-not (Compare-Object $currentKeys $desiredKeys))
    if ($inSync) { Write-LabLog -Operation 'EnsureFolderAcl' -Target $Path -Result NoChange; return }

    if ($PSCmdlet.ShouldProcess($Path, 'Replace NTFS ACL (inheritance off)')) {
        $new = New-Object System.Security.AccessControl.DirectorySecurity
        $new.SetAccessRuleProtection($true, $false)
        foreach ($r in $desired) { $new.AddAccessRule($r) }
        $dir.SetAccessControl($new)
        Write-LabLog -Operation 'EnsureFolderAcl' -Target $Path -Result Changed `
            -Data @{ modify = $Modify; read = $Read; removedRules = @($currentKeys | Where-Object { $desiredKeys -notcontains $_ }).Count }
    } else { Write-LabLog -Operation 'EnsureFolderAcl' -Target $Path -Result WhatIf -Message 'Would replace ACL' }
}

function Set-LabSmbShare {
    <#
    .SYNOPSIS Ensures an SMB share exists with Access-Based Enumeration and the standard share permissions.
    .DESCRIPTION Share permissions are deliberately broad (Authenticated Users: Change,
                 Administrators: Full). NTFS is the single place where access is decided.
                 Two overlapping permission layers that both restrict access are hard to
                 reason about. The effective right is the most restrictive of the two.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Path, [string]$Description)

    $desiredAccess = @(
        @{ Account = 'BUILTIN\Administrators';           Right = 'Full' }
        @{ Account = 'NT AUTHORITY\Authenticated Users'; Right = 'Change' }
    )
    $share = Get-SmbShare -Name $Name -ErrorAction SilentlyContinue
    if (-not $share) {
        if ($PSCmdlet.ShouldProcess("\\$env:COMPUTERNAME\$Name", "Create share -> $Path")) {
            New-SmbShare -Name $Name -Path $Path -Description $Description -FolderEnumerationMode AccessBased `
                -FullAccess 'BUILTIN\Administrators' -ChangeAccess 'NT AUTHORITY\Authenticated Users' | Out-Null
            Write-LabLog -Operation 'EnsureShare' -Target $Name -Result Changed -Message "Created -> $Path"
        } else { Write-LabLog -Operation 'EnsureShare' -Target $Name -Result WhatIf -Message "Would create -> $Path" }
        return
    }
    if ($share.Path -ne $Path) {
        # Never silently repoint a share. That could expose a different folder.
        Write-LabLog -Operation 'EnsureShare' -Target $Name -Result Failed -Message "Path drift: $($share.Path) (expected $Path). Not changed."
        return
    }
    $changes = @()
    if ([string]$share.FolderEnumerationMode -ne 'AccessBased') {
        if ($PSCmdlet.ShouldProcess($Name, 'Enable Access-Based Enumeration')) { Set-SmbShare -Name $Name -FolderEnumerationMode AccessBased -Force }
        $changes += 'ABE'
    }
    $current = @(Get-SmbShareAccess -Name $Name)
    foreach ($d in $desiredAccess) {
        if (-not ($current | Where-Object { $_.AccountName -eq $d.Account -and [string]$_.AccessRight -eq $d.Right -and [string]$_.AccessControlType -eq 'Allow' })) {
            if ($PSCmdlet.ShouldProcess($Name, "Grant $($d.Account) $($d.Right)")) {
                Grant-SmbShareAccess -Name $Name -AccountName $d.Account -AccessRight $d.Right -Force | Out-Null
            }
            $changes += "+$($d.Account)"
        }
    }
    foreach ($c in $current) {
        if (-not ($desiredAccess | Where-Object { $_.Account -eq $c.AccountName })) {
            if ($PSCmdlet.ShouldProcess($Name, "Revoke $($c.AccountName)")) {
                Revoke-SmbShareAccess -Name $Name -AccountName $c.AccountName -Force | Out-Null
            }
            $changes += "-$($c.AccountName)"
        }
    }
    $result = if (-not $changes) { 'NoChange' } elseif ($WhatIfPreference) { 'WhatIf' } else { 'Changed' }
    Write-LabLog -Operation 'EnsureShare' -Target $Name -Result $result -Message ($changes -join ', ')
}

#endregion

Export-ModuleMember -Function Test-LabADObject, Resolve-LabSid,
    Set-LabOrganizationalUnit, Set-LabGroup, Set-LabGroupMember, Set-LabDefaultComputerContainer,
    Set-LabOuDelegation, Set-LabFolderAcl, Set-LabSmbShare
