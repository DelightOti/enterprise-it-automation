# Desired state of the CORP organization: the single source of truth for
# OUs, groups, role-to-group mapping, file shares, and delegated permissions.
#
# Paths use "/" from the domain root: 'Corp/Users/Finance' becomes
# OU=Finance,OU=Users,OU=Corp,DC=corp,DC=test.
#
# Group naming convention:
#   GG-*  Global security groups      = WHO people are (department, role)
#   DL-*  Domain Local security groups = WHAT they can access (resource permissions)
# AGDLP: Accounts -> Global groups -> Domain Local groups -> Permissions
@{
    DomainDN   = 'DC=corp,DC=test'
    NetBIOS    = 'CORP'
    DnsDomain  = 'corp.test'
    FileServer = 'DC01'
    ShareRoot  = 'C:\Shares'

    OrganizationalUnits = @(
        @{ Path = 'Corp';                               Description = 'All managed CORP objects (non-admin)' }
        @{ Path = 'Corp/Users';                         Description = 'Employee accounts by department' }
        @{ Path = 'Corp/Users/Engineering';             Description = 'Engineering employees' }
        @{ Path = 'Corp/Users/Information Technology';  Description = 'IT employees (standard accounts)' }
        @{ Path = 'Corp/Users/Human Resources';         Description = 'HR employees' }
        @{ Path = 'Corp/Users/Finance';                 Description = 'Finance employees' }
        @{ Path = 'Corp/Users/Disabled';                Description = 'Offboarded accounts retained for audit' }
        @{ Path = 'Corp/Groups';                        Description = 'Security groups' }
        @{ Path = 'Corp/Groups/Departments';            Description = 'GG department groups (managed by lifecycle automation)' }
        @{ Path = 'Corp/Groups/Roles';                  Description = 'GG role and project groups' }
        @{ Path = 'Corp/Groups/Resources';              Description = 'DL resource-permission groups' }
        @{ Path = 'Corp/Computers';                     Description = 'Domain-joined computers' }
        @{ Path = 'Corp/Computers/Workstations';        Description = 'Employee workstations (default for new computer joins)' }
        @{ Path = 'Admin';                              Description = 'Tier-0 admin objects; outside Corp so Corp delegations cannot reach them' }
        @{ Path = 'Admin/Accounts';                     Description = 'Separate privileged accounts (adm-*)' }
        @{ Path = 'Admin/Groups';                       Description = 'Administrative role groups' }
    )

    # New computer accounts land here (redircmp) so workstation GPOs apply on join.
    DefaultComputerOU = 'Corp/Computers/Workstations'

    Departments = @(
        @{ Code = 'ENG'; Name = 'Engineering';            OU = 'Corp/Users/Engineering';            Group = 'GG-Engineering'; Share = 'Engineering' }
        @{ Code = 'IT';  Name = 'Information Technology'; OU = 'Corp/Users/Information Technology'; Group = 'GG-IT';          Share = 'IT' }
        @{ Code = 'HR';  Name = 'Human Resources';        OU = 'Corp/Users/Human Resources';        Group = 'GG-HR';          Share = 'HR' }
        @{ Code = 'FIN'; Name = 'Finance';                OU = 'Corp/Users/Finance';                Group = 'GG-Finance';     Share = 'Finance' }
    )
    DisabledOU = 'Corp/Users/Disabled'

    # Job roles. Every employee gets their department group. A role adds role
    # groups. AdminAccount = $true means onboarding also creates a SEPARATE
    # privileged account (adm-<sam>) in Admin/Accounts with AdminGroups.
    Roles = @(
        @{ Title = 'Software Engineer';        Department = 'ENG'; Groups = @() }
        @{ Title = 'Senior Software Engineer'; Department = 'ENG'; Groups = @() }
        @{ Title = 'QA Engineer';              Department = 'ENG'; Groups = @() }
        @{ Title = 'Engineering Manager';      Department = 'ENG'; Groups = @('GG-Managers') }
        @{ Title = 'Helpdesk Technician';      Department = 'IT';  Groups = @('GG-IT-Helpdesk') }
        @{ Title = 'Systems Administrator';    Department = 'IT';  Groups = @('GG-IT-Helpdesk'); AdminAccount = $true; AdminGroups = @('GG-Admin-IdentityOps') }
        @{ Title = 'IT Manager';               Department = 'IT';  Groups = @('GG-Managers') }
        @{ Title = 'HR Generalist';            Department = 'HR';  Groups = @() }
        @{ Title = 'Recruiter';                Department = 'HR';  Groups = @() }
        @{ Title = 'HR Manager';               Department = 'HR';  Groups = @('GG-Managers') }
        @{ Title = 'Accountant';               Department = 'FIN'; Groups = @() }
        @{ Title = 'Financial Analyst';        Department = 'FIN'; Groups = @() }
        @{ Title = 'Finance Manager';          Department = 'FIN'; Groups = @('GG-Managers') }
    )

    # Container keys: Departments | Roles | Resources | Admin
    GroupContainers = @{
        Departments = 'Corp/Groups/Departments'
        Roles       = 'Corp/Groups/Roles'
        Resources   = 'Corp/Groups/Resources'
        Admin       = 'Admin/Groups'
    }

    Groups = @(
        # --- WHO: department groups (membership managed by lifecycle automation)
        @{ Name = 'GG-Engineering'; Scope = 'Global'; Container = 'Departments'; Description = 'Engineering department members' }
        @{ Name = 'GG-IT';          Scope = 'Global'; Container = 'Departments'; Description = 'IT department members' }
        @{ Name = 'GG-HR';          Scope = 'Global'; Container = 'Departments'; Description = 'Human Resources department members' }
        @{ Name = 'GG-Finance';     Scope = 'Global'; Container = 'Departments'; Description = 'Finance department members' }

        # --- WHO: role groups
        @{ Name = 'GG-AllStaff';    Scope = 'Global'; Container = 'Roles'; Description = 'All employees (nests department groups)'
           Members = @('GG-Engineering', 'GG-IT', 'GG-HR', 'GG-Finance') }
        @{ Name = 'GG-Managers';    Scope = 'Global'; Container = 'Roles'; Description = 'People managers (managed by role)' }
        @{ Name = 'GG-IT-Helpdesk'; Scope = 'Global'; Container = 'Roles'; Description = 'Delegated password reset / unlock on Corp/Users' }
        # Not referenced by any role: lifecycle automation never adds or removes it.
        # Used to prove transfers preserve unrelated, approved access.
        @{ Name = 'GG-Project-Atlas'; Scope = 'Global'; Container = 'Roles'; Description = 'Cross-department project (manually approved membership)' }

        # --- WHAT: resource permission groups (members are GG groups only)
        @{ Name = 'DL-FS-Engineering-Modify'; Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\Engineering'; Members = @('GG-Engineering') }
        @{ Name = 'DL-FS-IT-Modify';          Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\IT';          Members = @('GG-IT') }
        @{ Name = 'DL-FS-HR-Modify';          Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\HR';          Members = @('GG-HR') }
        @{ Name = 'DL-FS-Finance-Modify';     Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\Finance';     Members = @('GG-Finance') }
        @{ Name = 'DL-FS-Company-Read';       Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Read \\DC01\Company';       Members = @('GG-AllStaff') }
        @{ Name = 'DL-FS-Company-Modify';     Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\Company';     Members = @('GG-Managers') }
        @{ Name = 'DL-FS-Management-Modify';  Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\Management';  Members = @('GG-Managers') }
        @{ Name = 'DL-FS-Atlas-Modify';       Scope = 'DomainLocal'; Container = 'Resources'; Description = 'Modify \\DC01\Atlas';       Members = @('GG-Project-Atlas') }

        # --- Admin tier
        @{ Name = 'GG-Admin-IdentityOps'; Scope = 'Global'; Container = 'Admin'; Description = 'Privileged adm-* accounts: full control of OU=Corp (not Admin OU, not Domain Admins)' }
    )

    Shares = @(
        @{ Name = 'Engineering'; Modify = @('DL-FS-Engineering-Modify'); Read = @() }
        @{ Name = 'IT';          Modify = @('DL-FS-IT-Modify');          Read = @() }
        @{ Name = 'HR';          Modify = @('DL-FS-HR-Modify');          Read = @() }
        @{ Name = 'Finance';     Modify = @('DL-FS-Finance-Modify');     Read = @() }
        @{ Name = 'Company';     Modify = @('DL-FS-Company-Modify');     Read = @('DL-FS-Company-Read') }
        @{ Name = 'Management';  Modify = @('DL-FS-Management-Modify');  Read = @() }
        @{ Name = 'Atlas';       Modify = @('DL-FS-Atlas-Modify');       Read = @() }
    )

    # Delegated AD permissions (least privilege instead of Domain Admins)
    Delegations = @(
        @{ Group = 'GG-IT-Helpdesk';       OU = 'Corp/Users'; Template = 'HelpdeskPasswordReset' }
        @{ Group = 'GG-Admin-IdentityOps'; OU = 'Corp';       Template = 'FullControl' }
    )

    Logging = @{
        Root = 'C:\LabData\logs'
    }

    Monitoring = @{
        ReportRoot          = 'C:\LabData\reports'
        DiskWarnFreePercent = 20
        DiskFailFreePercent = 10
        ErrorEventHours     = 24
        # Expected members of built-in privileged groups. Anything else is an alert:
        # an unexpected Domain Admin is the classic sign of privilege escalation.
        PrivilegedBaseline  = @{
            'Domain Admins'     = @('Administrator')
            'Enterprise Admins' = @('Administrator')
            'Schema Admins'     = @('Administrator')
            'Administrators'    = @('Administrator', 'Domain Admins', 'Enterprise Admins')
        }
        # Accepted, documented conditions: reported as Pass ("known issue"), not as alerts.
        KnownIssues = @(
            @{ Match = 'Microsoft-Windows-TPM-WMI/1801'; Reason = 'Secure Boot CA 2023 update cannot apply: DC01 boots legacy BIOS (no UEFI/Secure Boot). Requires a UEFI rebuild; accepted for the lab.' }
        )
    }
}
