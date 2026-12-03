# Host Inventory (Phase 0)

Before building the lab, check that the host computer can run two Windows VMs
(DC01 and CLIENT01) without running out of RAM, CPU, or disk, and pick a
hypervisor the host actually supports.

`infrastructure/Get-HostInventory.ps1` does this automatically. This page explains
how to run it and how to check the same information by hand in the Windows GUI.

## Running the script

```powershell
# Console report only (nothing is saved)
.\infrastructure\Get-HostInventory.ps1

# Also save JSON OUTSIDE the repo (the repo is shared read-only into the lab VMs)
.\infrastructure\Get-HostInventory.ps1 -OutputPath C:\Labs\host-reports\host.inventory.json

# Use the result in another script
$inv = .\infrastructure\Get-HostInventory.ps1 -PassThru
$inv.Memory.TotalGB
```

If your execution policy blocks local scripts, run it for this session only:
`powershell -ExecutionPolicy Bypass -File .\infrastructure\Get-HostInventory.ps1`.

**Read-only:** the script only reads system information. It installs nothing and
changes no settings. The only file it writes is the JSON, and only when you pass
`-OutputPath`. It doesn't need admin rights. Run it as Administrator only if you
want the optional-features section filled in.

## Privacy

Host inventory describes your personal hardware and must not be committed.

- By default the output only appears in the console.
- `-OutputPath` refuses any location inside a Git repository unless Git ignores it.
  The repo's `.gitignore` ignores `local/` and `*.inventory.json` as a backstop, but save to
  `C:\Labs\host-reports\`: the repo folder is shared read-only into the lab VMs, so anything inside it is visible to them.
- The script never collects the computer name, user name, IP addresses, MAC
  addresses, or Wi-Fi network names. Paths under your profile are shortened to `~`.
- Project docs should describe hardware in general terms ("4-core laptop CPU,
  16 GB RAM, NVMe SSD"), not serial numbers or exact model names.

## Checking the same information in the Windows GUI

Everything below is **view only**. Don't change any setting while inspecting.

| What | Where in the GUI | What to look at | Why it matters |
|---|---|---|---|
| Windows edition and version | **Settings → System → About** → *Windows specifications*. Or press `Win+R` and run `winver`. | *Edition* (Home / Pro / Enterprise), *Version* (e.g. 25H2), *OS build* | Home doesn't include Hyper-V, so a Home host needs VirtualBox or VMware. |
| Installed RAM | **Settings → System → About** → *Device specifications* | *Installed RAM* | Sets how much RAM you can give the VMs. |
| RAM in use right now | **Task Manager** (`Ctrl+Shift+Esc`) → **Performance → Memory** | *In use*, *Available*, *Committed* (e.g. 20.7/31.0 GB) | VMs need their full RAM free when they start. A high *Committed* value means the page file is in use. |
| What's using RAM | **Task Manager → Processes**, click the *Memory* column header | Biggest apps | What to close before starting the VMs. |
| CPU cores and threads | **Task Manager → Performance → CPU** (bottom right) | *Cores*, *Logical processors* | Limits how many vCPUs you can hand out. |
| Hardware virtualization | **Task Manager → Performance → CPU** | *Virtualization: Enabled* | If *Disabled*, turn on SVM (AMD) / VT-x (Intel) in the BIOS/UEFI. Without it no VMs can run. |
| Windows hypervisor and VBS status | `Win+R` → `msinfo32` → **System Summary** (scroll to the bottom) | *Virtualization-based security: Running*. Also the line *"A hypervisor has been detected. Features required for Hyper-V will not be displayed."* | A running Windows hypervisor means VirtualBox runs on top of it (slower, but works). |
| Memory integrity (HVCI) | **Windows Security → Device security → Core isolation details** | *Memory integrity* On/Off | Usually why the hypervisor is running. **Leave it on.** |
| Windows features | `Win+R` → `optionalfeatures` (*Turn Windows features on or off*) | *Windows Hypervisor Platform*, *Virtual Machine Platform*, *Windows Subsystem for Linux*, *Hyper-V* (Pro and above only) | VirtualBox needs *Windows Hypervisor Platform* when the Windows hypervisor is running. **Look only; press Cancel.** |
| Disk free space | **Settings → System → Storage**, or **File Explorer → This PC** | Free space on C: | VM disks, ISOs, and snapshots need roughly 100 GB. |
| Disk type (SSD/HDD) | **Task Manager → Performance → Disk 0** (top right shows *SSD* or *HDD*). Or `Win+R` → `dfrgui` → *Media type* column. | SSD vs HDD | VMs on an HDD install and boot much more slowly. |
| Disk layout | `Win+R` → `diskmgmt.msc` (Disk Management) | Partitions and volumes | Confirms which physical disk C: is on. **Don't change anything here.** |
| Installed hypervisors and tools | **Settings → Apps → Installed apps**, search *VirtualBox*, *VMware*, *Docker*, *Subsystem* | Name and version | Shows what is already installed. Docker and WSL share the Windows hypervisor and use RAM. |
| WSL distributions | No full GUI. In a terminal: `wsl -l -v` | *STATE* column | A running distro (or Docker Desktop) uses RAM the VMs need. |
| PowerShell version | No GUI. In PowerShell: `$PSVersionTable.PSVersion` | Major.Minor | The lab code targets Windows PowerShell 5.1. |
| Pester version | No GUI. In PowerShell: `Get-Module -ListAvailable Pester` | Highest version | The built-in 3.4 is too old. The project needs Pester 5. |
| Network adapters | **Settings → Network & internet → Advanced network settings**, or `Win+R` → `ncpa.cpl` | Adapter names and status | Baseline only. The lab never bridges VMs onto these adapters or changes them. |

## Reading the readiness assessment

The last section of the script's output rates each check against the lab plan
(DC01 at 2.5 GB, CLIENT01 at 4 GB, about 100 GB of disk). **RAM free now** tells
you what you can start at this moment: DC01 alone needs 3.5 GB free and both VMs
need 7.5 GB free (each including 1 GB of headroom). The lab runs DC01 on its own
by default. Run this script before starting any VM.

Free memory only by closing your own apps. Never end Windows system processes
or turn off security features to make room.

- **Pass**: meets the plan.
- **Warn**: workable with care (for example, close apps first or expect slower VMs).
- **Fail**: must be fixed before Phase 1.
- **Info**: context for a decision (for example, which hypervisor to use).
