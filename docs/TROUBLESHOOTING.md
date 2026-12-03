# Troubleshooting and operations guide

Diagnostic procedures, commands and incident records for the lab. Section 1 covers the design concepts the procedures depend on. Sections 2–3 are a symptom-driven runbook. Section 4 records real incidents with root cause and resolution.

## 1. Design concepts

### Identity
- **OUs scope administration; groups grant access.** OUs exist for delegation and Group Policy linking. Access comes from group membership.
- **AGDLP:** Account → Global group (*who*: department or role) → Domain Local group (*what*: a resource permission) → Permission on the ACL. Every access change is a group-membership change (logged, reversible), so ACLs never change. Cloud equivalents: Azure RBAC (role → group → scope) and AWS IAM Identity Center (permission set → group → account).
- **Delegation entries have three parts:** the right (Reset Password, Write Property), the target object type (user objects only), and the inheritance scope (descendants). A precise entry keeps the helpdesk away from groups and attributes it wasn't given.
- **Tiering:** admin accounts live outside the delegated OU, so a compromised helpdesk account can't reset an admin's password. The boundary is structural, not a policy someone has to remember.
- **Domain Admins is not used for IT staff:** too much blast radius, and credentials get cached on every machine an admin signs in to (pass-the-hash).

### Automation
- **Idempotency:** read current state → compare with desired state → change only the difference → log the result (`NoChange` / `Changed` / `WhatIf` / `Failed`). After a crash, rerun.
- **Plan/apply** (as in `terraform plan` / `apply`): a pure function decides, a thin layer executes, and the decision logic is unit-testable without infrastructure.
- **Dry run:** `SupportsShouldProcess` provides `-WhatIf`. Preference variables don't flow into modules, so scripts pass `-WhatIf:$WhatIfPreference` explicitly. Audit writes use `-WhatIf:$false`, so dry runs are recorded.
- **Stable identity key:** people are matched on EmployeeId, never on name.
- **Circuit breakers:** abort before any change when input looks wrong (too many invalid rows, or a mass termination). Absence from a feed is *not* a termination.
- **Scoped ownership:** automation corrects only what it declares (managed groups); approved exceptions survive.
- **Failure isolation:** each employee is applied in its own try/catch. A failure is logged with its error, the remaining employees continue, the run exits 1, and a rerun converges, because the next plan contains only what still differs.
- **Crash recovery through idempotency:** if a run stops after `New-ADUser` but before groups are assigned, the next run finds the account by `employeeID` (no duplicate) and completes it as an update.
- **Exit-code contract:** 0 = OK, 1 = failure or warning (Degraded), 2 = blocked or Critical. Schedulers and CI can act on it without parsing text.

### Testing
- **Unit tests** check decisions with plain objects (fast, run anywhere). **Integration tests** check real AD and SMB behaviour with real logons (run on DC01).
- **Effective access is tested with real logons,** one identity per server alias (FQDN, NetBIOS, IP), because Windows allows only one credential set per server per logon session (error 1219).
- **A "Deny" result only counts if the error really was an authorization failure.** A wrong path also throws.

### Security controls
- Random passwords exist only as read-only SecureStrings from a cryptographic RNG and are never displayed. New users must change the password at first logon; a rehire gets a new credential.
- The audit log is JSONL with a run ID. Sensitive keys and SecureString/PSCredential values are redacted, and the folder ACL allows only Administrators and SYSTEM.
- Credential files live outside the repository and outside the VM share. Only the file *path* is passed around.
- A secret and privacy scan (`tools/Invoke-SecretScan.ps1`) runs before every commit.
- Share permissions stay broad and NTFS decides. Inheritance is off at each share root, users get Modify (not Full Control), and Access-Based Enumeration hides inaccessible folders.

## 2. Symptom → diagnosis

| Symptom | Meaning | Command |
|---|---|---|
| dcdiag SystemLog fails | Any Error event in the System log fails it; find the event first | `Get-WinEvent -FilterHashtable @{LogName='System';Level=2} -MaxEvents 20` |
| DFSR 1202 after boot; SYSVOL "not found" | DFSR started before AD was ready and retries in 60 min | `Invoke-CimMethod -InputObject (Get-CimInstance -Namespace root\microsoftdfs DfsrConfig) -MethodName PollDsNow` |
| DFSR 2212, then 2214 | Dirty shutdown detected, then recovered | `Get-WinEvent -FilterHashtable @{LogName='DFS Replication';Id=2212,2213,2214}` |
| SYSVOL health | State 4 = Normal | `Get-CimInstance -Namespace root\microsoftdfs DfsrReplicatedFolderInfo \| Select ReplicatedFolderName,State` |
| Guest "ready" but logon fails | Userland is up but NTDS/KDC/Netlogon aren't yet | `Wait-LabGuestLogon -VmName DC01` |
| Clock skew > 5 min | Kerberos fails | `w32tm /query /status`; compare guest and host UTC |
| Guest clock hours off after a cold boot | The VM hardware clock is host-local time; the guest is set to a different time zone | `Get-TimeZone` in guest vs. host; fix with `Set-TimeZone '<host zone>'` |
| `New-ADUser`: "The server is unwilling to process the request" | Often a `-Path` outside the domain (e.g. `OU=corp,DC=test` missing `DC=corp`). AD answers *unwilling to perform*, not *not found* | `(Get-ADRootDSE).namingContexts`; `Get-ADObject -Identity '<path>'` |
| `Remove-ADUser`: "Access is denied" as Domain Admin | The object is *protected from accidental deletion* (a Deny ACE) | `Set-ADObject <dn> -ProtectedFromAccidentalDeletion $false` |
| VBoxManage guestcontrol returns 33, 34, … | A guest's non-zero exit is reported as 32 + code | `Invoke-LabGuestScript ... -PassThruResult` → `.GuestExitCode` |
| Share test reports Deny/Error although ACLs are right | PowerShell 5.1 `Set-Content` mis-resolves paths on credentialed UNC PSDrives | Use the PSDrive for the session; do I/O with `[IO.File]` on the UNC path |
| Live snapshot stuck in `RUNNING_LS` | `.sav` not growing; the VM log shows no save progress | Escalate: guest shutdown → ACPI → `controlvm poweroff` → end the VM process (last resort) |

## 3. Command reference

```powershell
# Active Directory
Get-ADUser -LDAPFilter '(employeeID=E10001)' -Properties memberOf, Department, Title
Get-ADGroupMember DL-FS-Finance-Modify -Recursive       # effective members
(Get-Acl 'AD:\OU=Users,OU=Corp,DC=corp,DC=test').Access | Where-Object IdentityReference -like '*Helpdesk*'
dcdiag /test:Services /test:Advertising /test:SysVolCheck /test:Replications ; dcdiag /test:DNS /DnsBasic

# Shares
Get-SmbShare | Select Name, Path, FolderEnumerationMode ; Get-SmbShareAccess Finance ; (Get-Acl C:\Shares\Finance).Access

# Lab automation (on DC01, from Z:\ = the read-only repository share)
Z:\automation\Invoke-EmployeeLifecycle.ps1 -WhatIf
Z:\infrastructure\identity\Test-IdentityFoundation.ps1
Get-Content C:\LabData\logs\lifecycle-*.jsonl | ConvertFrom-Json | Group-Object result

# Host
Invoke-LabGuestScript -VmName DC01 -RepoRelativePath <path> -Arguments ...
VBoxManage snapshot DC01 list --details ; VBoxManage showmediuminfo disk <uuid> ; VBoxManage list hdds
.\tools\Invoke-SecretScan.ps1 ; .\tests\Invoke-Tests.ps1 -Type Unit
```

## 4. Incident records

### 4.1 Live snapshot stalled; forced recovery
- **Symptom:** a live snapshot sat in `RUNNING_LS` with no save progress; the console was black.
- **Root cause:** saving VM memory under Windows Hypervisor Platform stalled.
- **Resolution:** escalated in steps (guest shutdown → ACPI → API power-off → ending the VM process as a last resort). Then verified the disk chain and confirmed AD/SYSVOL recovery (DFSR 2212 → 2214).
- **Prevention:** offline snapshots only. A snapshot is verified (present in the tree, empty saved-state file, disk chain intact) before work proceeds. A listed snapshot is not a verified snapshot.

### 4.2 Domain controller clock three hours ahead after cold boot
- **Symptom:** DC01 booted about 3 hours ahead until Guest Additions corrected it. That's a Kerberos risk, since the limit is 5 minutes.
- **Root cause:** the VM's hardware clock is in host-local time (Eastern), but Windows in the guest was set to Pacific.
- **Resolution:** `Set-TimeZone` to match the host. A cold boot now starts at the correct time; residual skew is about 20 s.
- **Lesson:** check time zones before chasing NTP.

### 4.3 SYSVOL not shared after boot (DFSR 1202)
- **Root cause:** a boot race. DFSR queried AD before AD DS was ready and scheduled its retry for 60 minutes later.
- **Resolution:** `PollDsNow` on the DFSR configuration. SYSVOL reaches State 4 within about 20 s. The health gate detects the condition.

### 4.4 False access-denied results in share tests
- **Symptom:** 5 of 40 integration tests failed on share writes although the NTFS ACLs were correct.
- **Root cause:** a test-harness defect. PowerShell 5.1's `Set-Content` doubled the UNC path on a credentialed PSDrive.
- **Resolution:** the PSDrive opens the authenticated SMB session; file I/O goes through .NET on the UNC path. 40/40 passed afterwards.
- **Lesson:** verify the measurement before changing the system.

### 4.5 "Server is unwilling to process the request" during manual provisioning
- **Diagnosis, read-only:** no naming conflicts, the OU existed, no fine-grained password policy, no related DC log errors, 645 RIDs free. A console screenshot showed the submitted command.
- **Root cause:** `-Path "OU=Engineering,OU=Users,OU=corp,DC=test"` was missing `DC=corp`, placing the object outside the only naming context DC01 hosts.
- **Resolution:** corrected path `OU=Engineering,OU=Users,OU=Corp,DC=corp,DC=test`.

### 4.6 Test cleanup denied for a Domain Admin
- **Root cause:** a failure-recovery test sets *protected from accidental deletion* on purpose; a failed run left the flag set.
- **Resolution:** cleanup clears the flag before deleting test accounts.

### 4.7 Run log reported two failures for one failed employee
- **Root cause:** the run summary record (`RunEnd`) carries result `Failed` whenever any employee fails.
- **Resolution:** count employee failures by filtering on operation as well as result.

### 4.8 Unexpected exit codes from the guest (33, 34, 50)
- **Root cause:** `VBoxManage guestcontrol run` reports a guest's non-zero exit code as 32 + code.
- **Resolution:** `LabHost` returns both the raw `ExitCode` and the decoded `GuestExitCode`.

### 4.9 Five source files overwritten with empty content
- **Root cause:** a failed regex replacement returned `$null`, which was written back without a check.
- **Resolution:** restored the files and reran the full test suite. Transformations are now checked before write-back.

### 4.10 One run split across two run IDs
- **Root cause:** each loaded copy of a PowerShell module has its own state; the logging module had been imported twice.
- **Resolution:** modules reuse an already-loaded `LabCommon` instead of re-importing it.

### 4.11 Path and encoding pitfalls (Windows PowerShell 5.1)
- `Resolve-Path(...).Path` returns a provider-qualified path on UNC shares, so use `.ProviderPath` for external programs.
- Windows PowerShell 5.1 reads BOM-less UTF-8 as ANSI. Non-ASCII test data uses character escapes (e.g. `[char]0x00E9`).

### 4.12 Persistent TPM-WMI 1801 warning
- **Root cause:** the Secure Boot certificate update can't apply on legacy BIOS firmware.
- **Resolution:** documented as a known issue in the monitoring config. It stays visible with its reason, instead of the task being disabled. Health reports are not made green by turning off security features.

### 4.13 A manual benchmark attempt failed verification
- **Observation:** one of three hand-built accounts was missing `GG-Managers`. Manual work has an error rate, and the benchmark records it rather than discarding it.
- **Handling:** the failed account was re-timed in a separate retry report; the original report is preserved unchanged (hash-verified). Benchmarks verify results instead of only timing them.
