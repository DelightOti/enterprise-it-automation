<#
.SYNOPSIS
    Read-only inventory of a Windows host, to check whether it can run the
    enterprise lab VMs (DC01, and CLIENT01 when needed).

.DESCRIPTION
    Collects OS edition, CPU, memory, storage, virtualization state, installed
    hypervisors, PowerShell versions and modules, development tools, and network
    adapter names. It then prints a short readiness assessment for the lab,
    including whether there is enough free RAM right now to start DC01 alone or
    both VMs.

    The script changes nothing on the host. It only reads CIM/WMI classes, the
    registry, and file metadata. It does not need administrator rights. The one
    check that does (Windows optional features) is skipped with a note when the
    session is not elevated.

    PRIVACY: the output describes your personal hardware. It is printed to the
    console by default. If you save it with -OutputPath, the script refuses any
    location inside a Git repository unless Git ignores that path (the repo
    ignores local/ and *.inventory.json). Paths under your user profile are
    shortened to "~", and the script never collects your computer name, user
    name, IP addresses, or MAC addresses.

.PARAMETER OutputPath
    Optional. Also saves the inventory as JSON at this path. Use the repo's
    ignored local/ folder or a location outside the repository.

.PARAMETER PassThru
    Also returns the inventory as an object, for use in other scripts.

.EXAMPLE
    .\infrastructure\Get-HostInventory.ps1

.EXAMPLE
    .\infrastructure\Get-HostInventory.ps1 -OutputPath .\local\host.inventory.json

.NOTES
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
    GUI equivalents for every check: docs/host-inventory.md
#>
[CmdletBinding()]
param(
    [string]$OutputPath,
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Lab sizing assumptions used by the readiness assessment (see the Phase 0 plan).
$Dc01RamGB          = 2.5  # Windows Server 2025 Core domain controller
$Client01RamGB      = 4    # Windows 11 Enterprise client (Windows 11 minimum)
$FreeRamMarginGB    = 1    # headroom so the host doesn't start paging when a VM boots
$HostReserveRamGB   = 6    # what Windows + editor + browser realistically need
$LabDiskRecommendGB = 100  # VM disks (~45 GB used) + ISOs (~12 GB) + snapshots

#region Helpers ---------------------------------------------------------------

function Invoke-Section {
    # Runs one inventory section. If it fails, returns an error object, so one
    # broken check (e.g. a missing WMI class) doesn't stop the whole inventory.
    param([string]$Name, [scriptblock]$Body)
    try { & $Body }
    catch { [pscustomobject]@{ Error = "Section '$Name' failed: $($_.Exception.Message)" } }
}

function Get-Prop {
    # Safe property read under Set-StrictMode: returns $null instead of throwing
    # when a property doesn't exist (registry values vary across Windows builds).
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $null }
}

function Protect-Path {
    # Replaces your user profile path (C:\Users\<you>) with "~" so your user
    # name doesn't end up in saved output.
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    $profileDir = [regex]::Escape($env:USERPROFILE)
    $Path -replace "^$profileDir", '~'
}

function Test-IsElevated {
    # True when this PowerShell session is running "as Administrator".
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-GB { param([double]$Bytes) [math]::Round($Bytes / 1GB, 1) }

#endregion

#region Inventory sections ----------------------------------------------------

function Get-OsInfo {
    # Win32_OperatingSystem is the CIM class that describes the installed OS.
    # WHY IT MATTERS: the edition decides which hypervisor you can use. Home
    # editions don't include Hyper-V; Pro, Enterprise, and Education do.
    $os = Get-CimInstance -ClassName Win32_OperatingSystem

    # Marketing version (e.g. 25H2) and EditionID aren't exposed by CIM, so
    # read them from the registry. EditionID "Core*" means a Home edition.
    $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $editionId = Get-Prop $cv 'EditionID'

    [pscustomobject]@{
        Edition         = $os.Caption
        EditionId       = $editionId
        DisplayVersion  = Get-Prop $cv 'DisplayVersion'
        Version         = $os.Version
        Build           = $os.BuildNumber
        Architecture    = $os.OSArchitecture
        HyperVAvailable = -not ($editionId -like 'Core*')
    }
}

function Get-CpuInfo {
    # Win32_Processor describes the CPU(s): cores, logical processors (threads),
    # and virtualization extensions.
    # WHY IT MATTERS: each VM needs vCPUs. Plan to give all VMs together no more
    # than about half your logical processors, so the host stays responsive.
    $cpus = @(Get-CimInstance -ClassName Win32_Processor)

    # VirtualizationFirmwareEnabled = AMD-V / Intel VT-x is switched on in the
    # BIOS/UEFI. Without it, no hypervisor can run 64-bit VMs.
    # NOTE: when the Windows hypervisor is already running (Hyper-V, WSL2,
    # memory integrity), Windows hides the VM extensions from this class, so
    # VMMonitorModeExtensions and SLAT report False even though they work.
    # In that case trust HypervisorPresent in the Virtualization section.
    [pscustomobject]@{
        Name                          = $cpus[0].Name.Trim()
        Sockets                       = $cpus.Count
        Cores                         = ($cpus | Measure-Object NumberOfCores -Sum).Sum
        LogicalProcessors             = ($cpus | Measure-Object NumberOfLogicalProcessors -Sum).Sum
        VirtualizationFirmwareEnabled = $cpus[0].VirtualizationFirmwareEnabled
        VMMonitorModeExtensions       = $cpus[0].VMMonitorModeExtensions
        SecondLevelAddressTranslation = $cpus[0].SecondLevelAddressTranslationExtensions
    }
}

function Get-MemoryInfo {
    # WHY IT MATTERS: RAM is usually the biggest limit for a home lab. VirtualBox
    # reserves each VM's full RAM while it runs, so the host needs enough left over.
    $cs  = Get-CimInstance -ClassName Win32_ComputerSystem   # installed RAM (bytes)
    $os  = Get-CimInstance -ClassName Win32_OperatingSystem  # free RAM (KB)
    # Performance counters for the commit charge. When "committed" is close to
    # the commit limit, Windows is relying on the page file and will slow down.
    $perf = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Memory

    $total = ConvertTo-GB $cs.TotalPhysicalMemory
    $free  = [math]::Round($os.FreePhysicalMemory / 1MB, 1)   # KB -> GB
    [pscustomobject]@{
        TotalGB       = $total
        FreeNowGB     = $free
        InUsePct      = [math]::Round(100 * ($total - $free) / $total)
        CommittedGB   = ConvertTo-GB $perf.CommittedBytes
        CommitLimitGB = ConvertTo-GB $perf.CommitLimit
    }
}

function Get-TopMemoryProcess {
    # Groups processes by name and adds up their working sets (RAM in use).
    # Apps like VS Code, Edge, and Chrome run many processes, so the per-app
    # total is more useful than individual processes.
    # WHY IT MATTERS: shows which of YOUR apps you could close before starting
    # VMs. Never end Windows system processes to free memory.
    Get-Process |
        Group-Object Name |
        ForEach-Object {
            [pscustomobject]@{
                Process   = $_.Name
                Instances = $_.Count
                MB        = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum) / 1MB)
            }
        } |
        Sort-Object MB -Descending |
        Select-Object -First 10
}

function Get-LogicalDiskInfo {
    # Win32_LogicalDisk with DriveType=3 = local fixed drives (C:, D:, ...).
    # WHY IT MATTERS: VM disks, ISOs, and snapshots need space. Dynamic VM disks
    # start small but grow. Snapshots grow as the VM changes.
    Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' |
        ForEach-Object {
            [pscustomobject]@{
                Drive   = $_.DeviceID
                SizeGB  = ConvertTo-GB $_.Size
                FreeGB  = ConvertTo-GB $_.FreeSpace
                FreePct = [math]::Round(100 * $_.FreeSpace / $_.Size)
            }
        }
}

function Get-PhysicalDiskInfo {
    # Get-PhysicalDisk (Storage module) shows the actual drive behind the volumes.
    # WHY IT MATTERS: SSD/NVMe makes VM installs and boots far faster than a
    # spinning HDD. On an HDD, expect Windows installs to take much longer.
    Get-PhysicalDisk |
        ForEach-Object {
            [pscustomobject]@{
                Model     = $_.FriendlyName
                MediaType = [string]$_.MediaType
                BusType   = [string]$_.BusType
                SizeGB    = ConvertTo-GB $_.Size
            }
        }
}

function Get-VirtualizationInfo {
    # HypervisorPresent = the Windows hypervisor is already running underneath
    # Windows. That happens when Hyper-V, WSL2, Windows Sandbox, or memory
    # integrity (HVCI) is on.
    # WHY IT MATTERS: when it's present, VirtualBox and VMware can't use the CPU's
    # virtualization directly. They run on top of the Windows hypervisor through
    # the "Windows Hypervisor Platform" API instead, which is slower but works.
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem

    # Win32_DeviceGuard reports virtualization-based security (VBS) and which
    # protections run on top of it. Memory integrity (HVCI) is the usual reason
    # the hypervisor is present on a Home laptop. Leave it ON. The lab works
    # with it on, and turning it off weakens host security.
    $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' `
                          -ClassName Win32_DeviceGuard -ErrorAction SilentlyContinue
    $vbsStatus = switch ((Get-Prop $dg 'VirtualizationBasedSecurityStatus')) {
        0 { 'Off' } 1 { 'Enabled, not running' } 2 { 'Running' } default { 'Unknown' }
    }
    $serviceNames = @{ 1 = 'Credential Guard'; 2 = 'Memory integrity (HVCI)'; 3 = 'System Guard Secure Launch' }
    $running = @(Get-Prop $dg 'SecurityServicesRunning') | Where-Object { $_ -and $_ -ne 0 } |
        ForEach-Object { if ($serviceNames.ContainsKey([int]$_)) { $serviceNames[[int]$_] } else { "Service $_" } }

    # Processes showing a VM engine is running right now.
    # vmmem/vmmemWSL = WSL2 or Docker VMs; VirtualBoxVM = a running VirtualBox VM.
    $vmProcesses = Get-Process -Name 'vmmem', 'vmmemWSL', 'VirtualBoxVM', 'vmware-vmx', 'Docker Desktop' `
                               -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name -Unique

    [pscustomobject]@{
        HypervisorPresent           = $cs.HypervisorPresent
        VirtualizationBasedSecurity = $vbsStatus
        SecurityServicesRunning     = ($running -join ', ')
        RunningVmProcesses          = ($vmProcesses -join ', ')
    }
}

function Get-OptionalFeatureInfo {
    # Get-WindowsOptionalFeature lists Windows components (the same list as
    # "Turn Windows features on or off"). It needs an elevated session, but
    # reading the list changes nothing.
    # WHY IT MATTERS: "HypervisorPlatform" (Windows Hypervisor Platform) must be
    # Enabled for VirtualBox to run when the Windows hypervisor is present.
    if (-not (Test-IsElevated)) {
        return [pscustomobject]@{
            Note = 'Skipped: needs an elevated session. Re-run as Administrator, or check "Turn Windows features on or off" (see docs/host-inventory.md).'
        }
    }
    $names = 'Microsoft-Hyper-V-All', 'HypervisorPlatform', 'VirtualMachinePlatform',
             'Microsoft-Windows-Subsystem-Linux', 'Containers-DisposableClientVM'
    Get-WindowsOptionalFeature -Online |
        Where-Object { $names -contains $_.FeatureName } |
        ForEach-Object { [pscustomobject]@{ Feature = $_.FeatureName; State = [string]$_.State } }
}

function Get-VirtualizationSoftware {
    # The Uninstall registry keys hold the same list as Settings > Apps >
    # Installed apps. We check the 64-bit, 32-bit (WOW6432Node), and per-user
    # locations.
    # WHY IT MATTERS: shows whether a hypervisor is already installed, and finds
    # tools (Docker, WSL) that share the Windows hypervisor with your VMs.
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $pattern = 'VirtualBox|VMware|Hyper-V|Docker|Windows Subsystem for Linux|QEMU|Parallels'

    $apps = Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { (Get-Prop $_ 'DisplayName') -match $pattern } |
        ForEach-Object {
            [pscustomobject]@{
                Name    = $_.DisplayName
                Version = Get-Prop $_ 'DisplayVersion'
            }
        } |
        Sort-Object Name -Unique

    # VBoxManage isn't on PATH by default, so also check its standard install
    # location. "--version" only prints the version and doesn't change anything.
    $vbox = Get-Command VBoxManage -CommandType Application -ErrorAction SilentlyContinue
    $vboxPath = if ($vbox) { $vbox.Source } else { Join-Path $env:ProgramFiles 'Oracle\VirtualBox\VBoxManage.exe' }
    if (Test-Path $vboxPath) {
        $apps = @($apps) + [pscustomobject]@{ Name = 'VBoxManage CLI'; Version = (& $vboxPath --version) }
    }
    $apps
}

function Get-WslDistribution {
    # WSL keeps its registered Linux distributions under this per-user key.
    # Reading the registry avoids "wsl -l -v", which prints UTF-16 text that
    # Windows PowerShell 5.1 shows garbled.
    # WHY IT MATTERS: WSL2 distros (and Docker Desktop's VM) use RAM while they
    # run. A running one shows up as vmmem/vmmemWSL under Virtualization.
    Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue |
        ForEach-Object {
            $p = Get-ItemProperty $_.PSPath
            [pscustomobject]@{
                Distribution = Get-Prop $p 'DistributionName'
                WslVersion   = Get-Prop $p 'Version'
            }
        } |
        Where-Object { $_.Distribution }
}

function Get-PowerShellInfo {
    # $PSVersionTable describes the PowerShell running this script.
    # Windows PowerShell 5.1 ships with Windows. PowerShell 7 ("pwsh") is a
    # separate install. The lab code targets 5.1, which runs the ActiveDirectory
    # module natively.
    $pwsh = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    [pscustomobject]@{
        CurrentEdition = $PSVersionTable.PSEdition
        CurrentVersion = $PSVersionTable.PSVersion.ToString()
        Pwsh7Version   = if ($pwsh) { (Get-Item $pwsh.Source).VersionInfo.ProductVersion } else { 'not installed' }
        # The execution policy decides whether local .ps1 files (like this one)
        # can run without an explicit bypass.
        EffectiveExecutionPolicy = [string](Get-ExecutionPolicy)
    }
}

function Get-PowerShellModuleInfo {
    # Get-Module -ListAvailable lists installed modules (not just loaded ones).
    # WHY IT MATTERS: Windows ships Pester 3.4, which uses an old, incompatible
    # syntax. This project needs Pester 5. ActiveDirectory/GroupPolicy come from
    # RSAT, which can't be installed on Home editions, so they normally show up
    # only inside the lab VMs.
    $wanted = 'Pester', 'PSScriptAnalyzer', 'ActiveDirectory', 'GroupPolicy'
    $found = @(Get-Module -ListAvailable -Name $wanted |
        ForEach-Object {
            [pscustomobject]@{ Module = $_.Name; Version = $_.Version.ToString(); Path = Protect-Path $_.ModuleBase }
        })
    $missing = @($wanted | Where-Object { $n = $_; -not ($found | Where-Object { $_.Module -eq $n }) } |
        ForEach-Object { [pscustomobject]@{ Module = $_; Version = 'not installed'; Path = '' } })
    $found + $missing
}

function Get-DevToolInfo {
    # Get-Command finds each tool on PATH, the same way typing its name in a
    # terminal does. The file's version metadata is read without running the tool.
    # WHY IT MATTERS: confirms the tools used to build, test, and version the
    # project are installed.
    $tools = [ordered]@{
        'Git' = 'git'; 'GitHub CLI' = 'gh'; 'VS Code' = 'code'; 'Python' = 'python'
        'OpenSSH client' = 'ssh'; 'WSL' = 'wsl'; 'winget' = 'winget'; 'Chocolatey' = 'choco'
    }
    foreach ($label in $tools.Keys) {
        $cmd = Get-Command $tools[$label] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $version = $null
        if ($cmd) {
            # A python.exe under WindowsApps with no version is usually the
            # Microsoft Store shortcut that opens the Store, not real Python.
            try { $version = (Get-Item $cmd.Source -ErrorAction Stop).VersionInfo.ProductVersion } catch { $version = $null }
        }
        [pscustomobject]@{
            Tool    = $label
            Found   = [bool]$cmd
            Version = $version
            Path    = if ($cmd) { Protect-Path $cmd.Source } else { '' }
        }
    }
}

function Get-NetworkAdapterInfo {
    # Get-NetAdapter lists network interfaces. We record only the name, type,
    # and status: no IP addresses, MAC addresses, or Wi-Fi network names.
    # WHY IT MATTERS: this is a "before" baseline. The lab must never bridge VMs
    # onto these adapters or change their settings. After VirtualBox is
    # installed, a "VirtualBox Host-Only" adapter may appear. That is expected,
    # and the lab design doesn't use it.
    Get-NetAdapter |
        ForEach-Object {
            [pscustomobject]@{
                Name        = $_.Name
                Description = $_.InterfaceDescription
                Status      = [string]$_.Status
                Virtual     = $_.Virtual
            }
        }
}

#endregion

#region Readiness assessment --------------------------------------------------

function Get-LabReadiness {
    # Turns the raw inventory into Pass/Warn/Fail/Info findings for this lab.
    param($Inv)
    $results = New-Object System.Collections.Generic.List[object]
    function Add-Result([string]$Check, [string]$Status, [string]$Detail) {
        $results.Add([pscustomobject]@{ Check = $Check; Status = $Status; Detail = $Detail })
    }

    $hvAvail  = Get-Prop $Inv.OperatingSystem 'HyperVAvailable'
    $hvRun    = Get-Prop $Inv.Virtualization 'HypervisorPresent'
    $fwVirt   = Get-Prop $Inv.Cpu 'VirtualizationFirmwareEnabled'
    $ramTotal = Get-Prop $Inv.Memory 'TotalGB'
    $ramFree  = Get-Prop $Inv.Memory 'FreeNowGB'

    if ($hvAvail -eq $false) {
        Add-Result 'Hypervisor choice' 'Info' 'Home edition: Hyper-V not included. Use VirtualBox (or VMware Workstation).'
    } elseif ($hvAvail) {
        Add-Result 'Hypervisor choice' 'Info' 'Edition includes Hyper-V. Hyper-V or VirtualBox both work.'
    }

    if ($fwVirt -or $hvRun) {
        Add-Result 'CPU virtualization' 'Pass' 'Hardware virtualization is enabled in firmware.'
    } else {
        Add-Result 'CPU virtualization' 'Fail' 'Enable SVM (AMD) or VT-x (Intel) in BIOS/UEFI setup.'
    }

    if ($hvRun) {
        Add-Result 'Windows hypervisor' 'Warn' 'Already running (VBS/WSL2). VirtualBox needs the Windows Hypervisor Platform feature and will be slower. Do NOT disable memory integrity.'
    }

    # Installed RAM: can this machine run both VMs at all, with room for the host?
    if ($null -ne $ramTotal) {
        $both = $Dc01RamGB + $Client01RamGB
        $left = [math]::Round($ramTotal - $both, 1)
        $status = if ($left -ge $HostReserveRamGB) { 'Pass' } elseif ($left -ge 4) { 'Warn' } else { 'Fail' }
        Add-Result 'RAM installed' $status "$ramTotal GB installed; $left GB left for the host when both VMs run ($both GB)."
    }

    # Free RAM right now: which VMs can safely start at this moment?
    if ($null -ne $ramFree) {
        $needDc   = $Dc01RamGB + $FreeRamMarginGB
        $needBoth = $Dc01RamGB + $Client01RamGB + $FreeRamMarginGB
        if ($ramFree -ge $needBoth) {
            Add-Result 'RAM free now' 'Pass' "$ramFree GB free: enough to start DC01 and CLIENT01 (needs $needBoth GB)."
        } elseif ($ramFree -ge $needDc) {
            Add-Result 'RAM free now' 'Warn' "$ramFree GB free: enough for DC01 only (needs $needDc GB). Free about $([math]::Round($needBoth - $ramFree, 1)) GB more before starting CLIENT01."
        } else {
            Add-Result 'RAM free now' 'Fail' "$ramFree GB free: not enough to start DC01 (needs $needDc GB). Close some of your own apps (see TopMemoryProcesses)."
        }
    }

    $sys = @($Inv.LogicalDisks) | Where-Object { (Get-Prop $_ 'Drive') -eq $env:SystemDrive } | Select-Object -First 1
    if ($sys) {
        $status = if ($sys.FreeGB -ge $LabDiskRecommendGB) { 'Pass' } elseif ($sys.FreeGB -ge 60) { 'Warn' } else { 'Fail' }
        Add-Result 'Disk space' $status "$($sys.FreeGB) GB free on $($sys.Drive); about $LabDiskRecommendGB GB recommended."
    }

    $pester = @($Inv.PowerShellModules) |
        Where-Object { (Get-Prop $_ 'Module') -eq 'Pester' -and (Get-Prop $_ 'Version') -ne 'not installed' } |
        Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1
    if ($pester -and ([version]$pester.Version).Major -ge 5) {
        Add-Result 'Pester' 'Pass' "Pester $($pester.Version) installed."
    } else {
        Add-Result 'Pester' 'Warn' 'Pester 5 not found. Install for the current user: Install-Module Pester -Scope CurrentUser -SkipPublisherCheck'
    }

    $git = @($Inv.DevelopmentTools) | Where-Object { (Get-Prop $_ 'Tool') -eq 'Git' } | Select-Object -First 1
    if ($git -and $git.Found) { Add-Result 'Git' 'Pass' 'Git is installed.' }
    else { Add-Result 'Git' 'Fail' 'Git not found on PATH.' }

    $results
}

#endregion

#region Output safety ---------------------------------------------------------

function Resolve-SafeOutputPath {
    # Refuses to save inside a Git repository unless Git ignores the path, so
    # host details can't be committed by accident.
    param([string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $parent = Split-Path $full -Parent

    # git -C needs a folder that exists, so walk up to the nearest one.
    $probe = $parent
    while ($probe -and -not (Test-Path $probe)) { $probe = Split-Path $probe -Parent }

    if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
        $oldPref = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'   # git writes to stderr; don't treat that as fatal
        try {
            $top = & git -C $probe rev-parse --show-toplevel 2>$null
            if ($LASTEXITCODE -eq 0 -and $top) {
                # Exit code 0 = Git ignores this path. Tracked files never
                # count as ignored, so they're refused too.
                & git -C $probe check-ignore -q -- $full 2>$null
                if ($LASTEXITCODE -ne 0) {
                    throw "Refusing to write '$full': it is inside the Git repository '$top' and is not ignored. Host inventory contains personal hardware details. Use the repo's local\ folder or a path outside the repository."
                }
            }
        } finally { $ErrorActionPreference = $oldPref }
    }

    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
    $full
}

#endregion

#region Main ------------------------------------------------------------------

# Check the output path first, so an unsafe path fails before the slow collection.
$resolvedOutput = if ($OutputPath) { Resolve-SafeOutputPath $OutputPath } else { $null }

Write-Host 'Collecting host inventory (read-only)...' -ForegroundColor DarkGray

$inventory = [ordered]@{
    CollectedAt            = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    OperatingSystem        = Invoke-Section 'OperatingSystem'        { Get-OsInfo }
    Cpu                    = Invoke-Section 'Cpu'                    { Get-CpuInfo }
    Memory                 = Invoke-Section 'Memory'                 { Get-MemoryInfo }
    TopMemoryProcesses     = Invoke-Section 'TopMemoryProcesses'     { Get-TopMemoryProcess }
    LogicalDisks           = Invoke-Section 'LogicalDisks'           { Get-LogicalDiskInfo }
    PhysicalDisks          = Invoke-Section 'PhysicalDisks'          { Get-PhysicalDiskInfo }
    Virtualization         = Invoke-Section 'Virtualization'         { Get-VirtualizationInfo }
    OptionalFeatures       = Invoke-Section 'OptionalFeatures'       { Get-OptionalFeatureInfo }
    VirtualizationSoftware = Invoke-Section 'VirtualizationSoftware' { Get-VirtualizationSoftware }
    WslDistributions       = Invoke-Section 'WslDistributions'       { Get-WslDistribution }
    PowerShell             = Invoke-Section 'PowerShell'             { Get-PowerShellInfo }
    PowerShellModules      = Invoke-Section 'PowerShellModules'      { Get-PowerShellModuleInfo }
    DevelopmentTools       = Invoke-Section 'DevelopmentTools'       { Get-DevToolInfo }
    NetworkAdapters        = Invoke-Section 'NetworkAdapters'        { Get-NetworkAdapterInfo }
}
$inventory['LabReadiness'] = Invoke-Section 'LabReadiness' { Get-LabReadiness ([pscustomobject]$inventory) }

# Console report: one heading per section. Lists of items print as a table and
# single objects as a list.
foreach ($key in $inventory.Keys) {
    if ($key -eq 'CollectedAt') { continue }
    Write-Host "`n=== $key ===" -ForegroundColor Cyan
    $value = @($inventory[$key])
    if ($value.Count -eq 0 -or $null -eq $value[0]) { Write-Host '  (none found)'; continue }
    if ($key -eq 'LabReadiness' -and $null -ne (Get-Prop $value[0] 'Status')) {
        foreach ($r in $value) {
            $color = switch ($r.Status) { 'Pass' { 'Green' } 'Warn' { 'Yellow' } 'Fail' { 'Red' } default { 'Gray' } }
            Write-Host ('  [{0,-4}] {1,-20} {2}' -f $r.Status, $r.Check, $r.Detail) -ForegroundColor $color
        }
    } elseif ($value.Count -gt 1) {
        $value | Format-Table -AutoSize | Out-Host
    } else {
        $value[0] | Format-List | Out-Host
    }
}

if ($resolvedOutput) {
    $inventory | ConvertTo-Json -Depth 6 | Set-Content -Path $resolvedOutput -Encoding UTF8
    Write-Host "`nSaved inventory to $(Protect-Path $resolvedOutput) (Git-ignored or outside the repo)." -ForegroundColor DarkGray
}

if ($PassThru) { [pscustomobject]$inventory }

#endregion
