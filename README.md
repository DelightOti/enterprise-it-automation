# Enterprise IT Operations & Automation Lab

A simulated 100-employee organization running on a Windows Server 2025 domain controller. Its identity, file-access and monitoring operations are fully automated in PowerShell and tested against real Active Directory.

**Stack:** Windows Server 2025 Core · Active Directory Domain Services · DNS · SMB/NTFS · PowerShell 5.1 · Pester 6 · VirtualBox 7.2 · Git

**Highlights (measured):**
- **100 accounts provisioned in 23 s** (0.23 s/account) vs. **147 s per account by hand**. That's about 630× faster, and the automated runs had zero failures, while 1 of 3 manual accounts missed a required group.
- **101 Pester tests pass**: 59 unit tests and 42 integration tests against a live domain controller, including real-logon allow/deny checks on 7 permission-controlled file shares.
- **Safe by design:** dry-run plans, idempotent reruns (100 NoChange), circuit breakers against bad HR feeds, tiered admin accounts, and audit logs with secrets redacted.

> Every number in this README was measured in this lab. The raw reports are in [docs/evidence/](docs/evidence/). Nothing is estimated unless it is labelled as an estimate.

---

## What it does

| Capability | How |
|---|---|
| **Identity foundation** | Builds the OU tree, 17 AGDLP security groups and least-privilege OU delegation from one declarative config file ([data/org-config.psd1](data/org-config.psd1)). |
| **Employee lifecycle** | Reads an HR CSV and onboards, transfers, offboards and rehires accounts. Validation, duplicate detection and circuit breakers run before anything changes. |
| **Departmental file shares** | 7 SMB shares. NTFS decides access through AGDLP groups, and Access-Based Enumeration hides folders a user can't open. |
| **Health monitoring** | 40 checks across directory health, event logs, capacity, file shares, security baseline and automation status. Produces a JSON report and an exit code. |
| **Audit logging** | Writes JSONL records that share one run ID per run and redact secrets. The log folder is restricted to Administrators and SYSTEM. |
| **Testing** | 59 unit tests, plus 42 integration tests against real AD and real SMB logons. |

## Architecture

```mermaid
flowchart LR
    subgraph HOST["Windows 11 host"]
        REPO["Git repo<br/>(scripts, config, tests)"]
        LH["LabHost.psm1<br/>VBoxManage guestcontrol"]
        SEC["Credential file<br/>C:\Labs\secrets (outside repo, ACL'd)"]
        SCAN["Invoke-SecretScan.ps1<br/>pre-commit scan"]
    end

    subgraph DC01["DC01: Windows Server 2025 Core (corp.test, 10.10.10.10)"]
        direction TB
        RO["\\VBoxSvr share<br/>(repo, READ-ONLY)"]
        subgraph AUTO["Automation"]
            LC["Invoke-EmployeeLifecycle.ps1"]
            ID["Deploy-IdentityFoundation.ps1"]
            FS["Deploy-FileShares.ps1"]
            HM["Invoke-HealthMonitor.ps1"]
        end
        AD[("Active Directory<br/>OU=Corp / OU=Admin")]
        SMB[("C:\Shares<br/>7 SMB shares")]
        LOG[("C:\LabData\logs<br/>JSONL audit")]
        RPT[("C:\LabData\reports<br/>health, benchmarks, JUnit")]
    end

    REPO -- "shared folder" --> RO
    LH -- "runs scripts as CORP admin" --> AUTO
    SEC -. "password file path only" .-> LH
    RO --> AUTO
    LC --> AD
    ID --> AD
    FS --> SMB
    HM --> RPT
    AUTO --> LOG
    RPT -- "Export-LabEvidence.ps1" --> REPO
```

### Lifecycle engine: plan, then apply

```mermaid
flowchart LR
    CSV["HR CSV<br/>(EmployeeId key)"] --> V["Validate rows<br/>schema, dept, role,<br/>duplicate IDs"]
    V --> S["Snapshot AD<br/>users by employeeID"]
    S --> P["Pure planner<br/>Create / Update / Offboard /<br/>Rehire / NoChange / Orphan"]
    P --> CB{"Circuit breakers<br/>over 10% invalid rows?<br/>mass termination?"}
    CB -- "trip" --> X["Exit 2<br/>no changes"]
    CB -- "ok" --> A["Apply per employee<br/>(isolated try/catch)"]
    A --> L["Audit log<br/>Changed / NoChange / Failed"]
```

### Access model (AGDLP)

```mermaid
flowchart LR
    U["User account"] --> GG["GG-Finance<br/>(Global: who)"] --> DL["DL-FS-Finance-Modify<br/>(Domain Local: what)"] --> ACL["NTFS Modify on<br/>C:\Shares\Finance"]
    M["Manager"] --> GGM["GG-Managers"] --> DLM["DL-FS-Management-Modify<br/>DL-FS-Company-Modify"]
    ALL["GG-Engineering / IT / HR / Finance"] --> GGA["GG-AllStaff"] --> DLR["DL-FS-Company-Read"]
```

Share permissions stay broad (Authenticated Users: Change; Administrators: Full). NTFS is the single place where access is decided, inheritance is turned off at each share root, and users get Modify rather than Full Control. When access changes, a group membership changes; the ACLs themselves never change.

## Repository layout

| Path | Contents |
|---|---|
| [automation/](automation/) | `Invoke-EmployeeLifecycle.ps1`: HR CSV → AD (plan/apply, `-WhatIf`, circuit breakers) |
| [infrastructure/identity/](infrastructure/identity/) | Identity deploy, an independent verifier, delegation-boundary and drift tests |
| [infrastructure/fileshares/](infrastructure/fileshares/) | `Deploy-FileShares.ps1` (SMB + NTFS, idempotent) |
| [infrastructure/diagnostics/](infrastructure/diagnostics/) | `Test-DcHealth.ps1`: DC health gate (services, dcdiag, SYSVOL/DFSR, clock skew) |
| [infrastructure/host/](infrastructure/host/) | `LabHost.psm1`: host-side VM control (RAM check, start, guest commands, file copy) |
| [monitoring/](monitoring/) | `Invoke-HealthMonitor.ps1`: health report with Healthy / Degraded / Critical status |
| [modules/](modules/) | `LabCommon` (config, logging, redaction, passwords), `LabDirectory` (idempotent AD/ACL/SMB), `LabLifecycle` (pure planner), `LabMonitoring` (health rules) |
| [tests/](tests/) | Pester unit tests (run anywhere) and integration tests (run on DC01) |
| [benchmarks/](benchmarks/) | Automated and manual (stopwatch-verified) provisioning benchmarks |
| [data/](data/) | Org config, deterministic synthetic HR generator, `employees.csv` (100 rows) |
| [tools/](tools/) | Secret/privacy scanner and evidence export |
| [docs/](docs/) | Project status, troubleshooting guide, host requirements, evidence |

## Verified results

Measured on 2026-12-03. DC01 runs with 2 vCPU and 2.5 GB RAM on VirtualBox 7.2, on top of Windows Hypervisor Platform (nested under VBS).

### Tests

| Suite | Result | Evidence |
|---|---|---|
| Unit tests (host and DC01) | **59 / 59 passed** | [test-results-unit.xml](docs/evidence/test-results-unit.xml) |
| Integration tests on real AD (DC01) | **42 / 42 passed** (146.1 s) | [test-results-integration.xml](docs/evidence/test-results-integration.xml) |
| – lifecycle (onboard, idempotency, transfer, offboard, rehire, failure recovery, validation, circuit breakers) | 18 | |
| – file shares (7 configuration checks + 11 real-logon access cases) | 18 | |
| – platform (identity verifier, deploy idempotency, delegation, drift, health monitor) | 6 | |
| Identity verifier | 58 / 58 checks | `Test-IdentityFoundation.ps1` |
| Delegation boundary, real credentials | 8 / 8 | `Test-DelegationBoundary.ps1` |
| Secret / privacy scan | clean | `tools/Invoke-SecretScan.ps1` |

In the file-share access matrix, three temporary users (finance, HR, finance manager) log on over SMB and try real reads and writes. Every expected Allow and every expected Deny matched, for example *finance → HR share: Denied*, *manager → Management share: write Allowed*, *manager → Atlas project share: Denied*. A Deny only counts if the error really was an authorization failure.

### Provisioning the organization

| Run | Result | Time |
|---|---|---|
| Onboard 100 employees from `employees.csv` | 100 Changed, 0 Failed | **19.9 s** |
| Rerun with the same file (idempotency) | 100 NoChange | 5.6 s |
| File shares deploy, then rerun | 15 Changed, then 15 NoChange | |

### Automated benchmark ([evidence](docs/evidence/benchmark-automated-20261203-102806.json))

The script times each phase around the real lifecycle script and **asserts the result counts**, so a fast but wrong run can't produce a number.

| Accounts | Onboard | Per account | Idempotent rerun | Offboard | Per account |
|---:|---:|---:|---:|---:|---:|
| 10 | 6.59 s | 0.659 s | 3.56 s | 5.95 s | 0.595 s |
| 50 | 13.06 s | 0.261 s | 5.03 s | 19.47 s | 0.389 s |
| 100 | 23.21 s | **0.232 s** | 7.08 s | 30.31 s | 0.303 s |

### Manual benchmark ([original](docs/evidence/benchmark-manual-20261203-124337.json), [retry](docs/evidence/benchmark-manual-retry-20261203-131848.json))

An operator onboarded accounts by hand with PowerShell at the DC01 console, doing the same work the automation does: OU, HR attributes, initial password plus must-change-at-logon, and department and role groups. A stopwatch script timed each attempt and then **checked the account against AD**.

| Attempt | Time | Verified |
|---|---:|---|
| E85001 (Engineering Manager) | 150.2 s | ✅ |
| E85002 | 144.0 s | ✅ |
| E85003 (IT Manager) | 186.2 s | ❌ missing `GG-Managers` |
| **Original run** | mean **147.1 s** per verified account | **2 / 3 correct on first attempt** |
| E85003 retry (separate report) | 75.6 s | ✅ |

The original report is kept unchanged (SHA256 `31CCFD9B…09993`). The retry was a separate run with its own report, after the operator had already seen the record, so it benefits from practice. It is reported separately and is **not** included in the mean.

### Manual vs. automated

| | Manual (measured) | Automated (measured, N=100) |
|---|---:|---:|
| Time per account | 147.1 s | 0.232 s |
| First-attempt accuracy | 2 / 3 | 100 / 100 (count-asserted) |

Per account, automation was about **630× faster** (147.1 ÷ 0.232). At 147.1 s per account, doing 100 accounts by hand would take about 4.1 hours of operator time. That figure is an **extrapolation**, not a measurement; the automated 100 took 23.2 s.

**Caveats, so the comparison stays fair:**
- n = 3 manual attempts by one operator who knows the lab well.
- The manual time includes reading the HR record. The automated time starts from a prepared CSV.
- The manual operator used PowerShell, not the GUI.

### Health monitoring ([evidence](docs/evidence/health-latest.json))

`Invoke-HealthMonitor.ps1`: **Degraded: 40 checks, 37 pass (including 1 known issue), 3 warn, 0 fail** (exit 1).

All 3 warnings are real events from the last 24 hours:
- an unclean shutdown (6008) and Kernel-Power 41, both from the hard power-off during the snapshot incident on 2026-12-02;
- a NETLOGON 5774 DNS-registration event at boot.

The known issue is TPM-WMI 1801: the Secure Boot certificate update can't apply on legacy BIOS. It is classified as known rather than disabled.

## Key design decisions

| Decision | Reason |
|---|---|
| **Plan/apply split.** A pure planner (no AD calls) feeds a thin apply layer. | Every decision is unit-testable without AD. `-WhatIf` prints the plan. Safety checks see the whole plan before any change. |
| **EmployeeId (`employeeID`) is the identity key** | Names change and collide. In the data set, two people named Alex Kim get `alex.kim` and `alex.kim2`. |
| **Only `Status=Terminated` offboards.** Missing rows are reported as *orphans*. | A truncated HR export must never disable staff. |
| **Circuit breakers:** more than 10% invalid rows, or more than max(5, 10% of active) new terminations, aborts with exit 2 | A corrupt feed must not cause a mass outage. Overridable only with `-AllowMassOffboard`. |
| **Transfers swap only managed groups** | Manually approved exceptions survive a transfer (proven with `GG-Project-Atlas`). |
| **Offboarding:** disable first, reset to a random password, strip all groups, move to `Disabled`, disable the `adm-` account; never delete | Access is cut immediately and the audit trail is kept. |
| **Separate `adm-<user>` account for Systems Administrators,** outside the delegated OU, not in Domain Admins | Admin tiering: if a daily account or the helpdesk is compromised, admin accounts are not. |
| **Each failure is isolated per employee** | One bad record doesn't stop the batch. The failure is logged, and a rerun brings it in line (integration-tested). |
| **Random initial passwords** (cryptographic RNG, read-only SecureString, never displayed) plus must-change-at-logon | There is no shared default password. The helpdesk issues the first credential through a delegated reset. |
| **Offline VM snapshots only** | A live snapshot stalled on Windows Hypervisor Platform and forced a crash recovery. |

## Setup and reproduction

### Prerequisites
- Windows host with 16 GB RAM (DC01 uses 2.5 GB) and VirtualBox 7.2.
- Windows Server 2025 evaluation ISO.
- Pester 6 on the host for unit tests: `Install-Module Pester -Scope CurrentUser`.

### 1. Base VM (manual, one time)
1. Create VM `DC01`: 2 vCPU, 2.5 GB RAM. NIC 1 on the **internal network** `CorpNet`; NIC 2 is NAT for updates only, with its cable disconnected the rest of the time. No bridged networking. Install Server 2025 **Core**.
2. Set a static IP of `10.10.10.10/24` with DNS pointing to itself. Then run `Install-WindowsFeature AD-Domain-Services -IncludeManagementTools` and `Install-ADDSForest -DomainName corp.test`.
3. On DC01, run `infrastructure\dc\Set-DcNetworkHardening.ps1`. It stops the DC from publishing its NAT address in DNS.
4. Set DC01's time zone to **match the host** (`Set-TimeZone`). Otherwise the VM's hardware clock starts hours off at every cold boot.

### 2. Host control channel
```powershell
.\infrastructure\host\New-LabCredentialFile.ps1 -Name dc01-admin   # password file in C:\Labs\secrets (outside the repo, ACL'd)
.\infrastructure\host\Initialize-LabVmAccess.ps1 -VmName DC01 -SnapshotName 03-DC-Promoted -OsType Windows2025_64
Import-Module .\infrastructure\host\LabHost.psm1
Start-LabVm -VmName DC01                                   # refuses to start if host RAM is low
Wait-LabGuestReady -VmName DC01; Wait-LabGuestLogon -VmName DC01
```

### 3. Deploy (from the host; each script runs inside DC01)
```powershell
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath infrastructure\diagnostics\Test-DcHealth.ps1   # health gate first
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath infrastructure\identity\Deploy-IdentityFoundation.ps1 -Arguments '-WhatIf'
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath infrastructure\identity\Deploy-IdentityFoundation.ps1
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath infrastructure\fileshares\Deploy-FileShares.ps1
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath automation\Invoke-EmployeeLifecycle.ps1 -Arguments '-WhatIf'   # prints the plan
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath automation\Invoke-EmployeeLifecycle.ps1                        # 100 employees
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath monitoring\Invoke-HealthMonitor.ps1
```
Every deploy script is idempotent and supports `-WhatIf`. Rerunning one reports `NoChange`.

### 4. Test, benchmark, export
```powershell
.\tests\Invoke-Tests.ps1 -Type Unit                                # host
# Integration tests (DC01): Pester 6 copied to C:\LabData\tools\Pester\6.2.0
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath tests\Invoke-Tests.ps1 -Arguments '-Type','Integration','-PesterPath','C:\LabData\tools\Pester\6.2.0\Pester.psd1','-ResultPath','C:\LabData\reports\test-results-integration.xml'
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath benchmarks\Measure-AutomatedProvisioning.ps1
# Manual benchmark: run interactively AT THE DC01 CONSOLE:
#   powershell -ExecutionPolicy Bypass -File Z:\benchmarks\Measure-ManualProvisioning.ps1
.\tools\Export-LabEvidence.ps1                                     # copies reports to docs\evidence + secret scan
```

### Operating notes
- **After every boot**, SYSVOL may show DFSR event 1202 ("not found") for up to 60 minutes. Force a poll with `PollDsNow` (see [TROUBLESHOOTING](docs/TROUBLESHOOTING.md)). The health gate detects this.
- Shut down with `Stop-Computer`. Avoid VirtualBox "Save State" on this host.

## Security trade-offs and limitations

These are accepted for a lab and listed honestly:

| Trade-off | Production approach |
|---|---|
| Automation runs as the built-in domain Administrator | A dedicated delegated service account or gMSA, with just-in-time elevation |
| The guest-control password is a plaintext file on the host (ACL: owner + SYSTEM, outside the repo) | A secrets vault or managed identity |
| File shares are hosted on the domain controller | A separate member file server |
| `GG-Admin-IdentityOps` has Full Control on `OU=Corp`, which includes the groups that grant data access | Narrower delegation, plus alerting on privileged and DL membership changes |
| Single DC, no backups beyond offline VM snapshots | At least 2 DCs, and system-state backups with tested restores |
| The HR feed is a local CSV with no signature or integrity check | An authenticated HR API or signed exports. The run log records the CSV's SHA256. |
| Monitoring runs on demand, without scheduling or alert delivery | A scheduled task or SIEM forwarding |
| Clock skew of about 20 s against the host, no external NTP source | The PDC emulator syncs to a reliable NTP hierarchy |

**Out of scope for the MVP:** client VMs and domain-joined workstations, Group Policy, cloud identity, dashboards.

## Documentation
- [docs/PROJECT-STATUS.md](docs/PROJECT-STATUS.md): completion status, results, issues
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): design concepts, diagnosis runbook, commands, incident records
- [docs/host-inventory.md](docs/host-inventory.md): host readiness checks

## Development and AI assistance

This project was developed with an AI coding assistant (Claude Code, by Anthropic), credited as co-author on the commits. The assistant wrote most of the PowerShell code, tests and documentation, working under my direction.

My role: I set the requirements, scope and safety constraints. I built and ran the lab environment (VirtualBox host, Windows Server installation, domain controller console work), reviewed and approved every privileged or destructive change, and performed the manual provisioning benchmark myself. Every result reported here comes from running the code against the live lab, and the raw evidence files are included.
- [docs/evidence/](docs/evidence/): raw test and benchmark reports
