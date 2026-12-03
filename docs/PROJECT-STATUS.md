# Project status: v1.0.0 (MVP)

*Status as of 2026-12-03. All results below were measured in the lab. Estimates and extrapolations are labelled.*

## 1. Milestones

| # | Milestone | Status | Verification |
|---|---|---|---|
| 1 | Domain controller health; clock synchronization | Complete | Health gate 23/23. The clock-skew root cause (guest time zone didn't match the host-local VM clock) was fixed and verified at cold boot; residual skew is about −20 s |
| 2 | Offline recovery snapshot before infrastructure changes | Complete | Offline snapshot verified: in the snapshot tree, empty saved-state file, disk chain intact |
| 3 | Departmental SMB + NTFS file shares | Complete | 7 shares; deploy 15 Changed, then 15 NoChange; 18/18 share integration tests |
| 4 | Provisioning of 100 synthetic employees | Complete | 100 Changed in 19.9 s; rerun 100 NoChange in 5.6 s |
| 5 | Onboarding, transfers, offboarding, rehire | Complete | Integration tests against real Active Directory |
| 6 | Validation, duplicate prevention, idempotency, failure recovery, audit logging | Complete | Integration tests: invalid and duplicate rows, invalid-feed and mass-termination circuit breakers, orphan handling, interrupted onboarding, isolated per-employee failure with log record and convergence on rerun |
| 7 | Infrastructure health monitoring | Complete | 40 checks: Degraded, 37 pass (1 known issue), 3 warn, 0 fail |
| 8 | Unit + integration tests, incl. authorized/unauthorized access | Complete | Unit 59/59; integration 42/42 (146.1 s) |
| 9 | Manual vs. automated provisioning benchmark | Complete | Automated 0.232 s/account (N=100); manual 147.1 s/account, 2/3 correct on first attempt; separate retry 75.6 s |
| 10 | Documentation and architecture diagrams | Complete | [README](../README.md), [TROUBLESHOOTING](TROUBLESHOOTING.md) |

**Out of scope for v1.0.0:** client VMs, Group Policy, additional servers, dashboards, cloud identity integration.

## 2. Verified results

| Area | Result |
|---|---|
| Unit tests | 59 passed, 0 failed (lifecycle 36, common 12, monitoring 11), on the host and on DC01 |
| Integration tests (DC01, real AD + SMB logons) | 42 passed, 0 failed, 146.1 s: lifecycle 18, file shares 18, platform 6 |
| Share access matrix | 11/11 real-logon cases matched (Allow and Deny) |
| Identity verifier / delegation boundary / drift scope | 58/58, 8/8, 3/3 |
| Provision 100 employees | 100 Changed, 19.9 s, exit 0; rerun 100 NoChange, 5.6 s |
| Resulting directory | Engineering 45, Finance 25, HR 14, IT 16; 2 separate admin accounts; name collisions resolved (`alex.kim2`, `priya.patel2`) |
| Automated benchmark | N=10: 6.59 s; N=50: 13.06 s; N=100: 23.21 s (0.232 s/account). Rerun at N=100: 7.08 s. Offboard 100: 30.31 s |
| Manual benchmark (original run) | 150.2 s ✅, 144.0 s ✅, 186.2 s ❌ (missing GG-Managers). Mean 147.1 s per verified account |
| Manual benchmark (retry of the failed account, separate report) | 75.6 s ✅. Includes a practice effect, so it's excluded from the mean |
| Manual vs. automated | about 630× faster per account (147.1 ÷ 0.232). 100 accounts by hand ≈ 4.1 h (**extrapolated**, not measured) |
| Health monitor | Degraded: 37 pass (incl. 1 known issue), 3 warn (two from an earlier forced power-off; one boot-time DNS registration event), 0 fail |
| Secret / privacy scan | Clean |

Raw reports are in [docs/evidence/](evidence/). The original manual benchmark report is stored byte-for-byte (SHA256 `31CCFD9BFECA9889633A79785582C73B9F78F835F4762792FCD137D02E709993`).

## 3. Defects found and fixed during verification

| Defect | Resolution |
|---|---|
| File-share write tests failed: PowerShell 5.1 `Set-Content` mis-resolves paths on a credentialed UNC PSDrive | The PSDrive opens the authenticated SMB session; file I/O goes through .NET (`[IO.File]`) on the UNC path |
| A failure-recovery test counted the run summary record (`RunEnd`, result Failed) as an employee failure | Filter on operation as well as result |
| Test cleanup failed on an object deliberately marked *protected from accidental deletion* | Cleanup clears the flag before deleting test accounts |
| Guest exit codes reported as 33, 34, 50 | VBoxManage reports a guest's non-zero exit as 32 + code; `LabHost` also returns `GuestExitCode` |
| Manual benchmark: `New-ADUser` "server is unwilling to process the request" | Operator typo in `-Path` (`DC=corp` missing). Diagnosed with read-only checks; see [TROUBLESHOOTING](TROUBLESHOOTING.md) |
| The manual benchmark couldn't re-time a single failed attempt | `-EmployeeId` / `-RetryOf` produce a separate retry report; the original report is never modified |

No known open defects.

## 4. Security trade-offs and known limitations

- **The built-in domain Administrator runs the automation.** Production would use a delegated service account or gMSA.
- **The VM-control credential is a plaintext file on the host,** ACL-restricted and outside the repository. Production would use a secrets vault.
- **File shares are hosted on the domain controller.** Production would use a member file server.
- **The identity-operations admin group has Full Control on `OU=Corp`,** which includes the groups that grant data access. Mitigation: alert on membership changes.
- **Single domain controller.** No backups beyond offline VM snapshots.
- **DFSR boot race (event 1202):** SYSVOL may wait up to 60 minutes after boot unless `PollDsNow` is run. The health gate detects it.
- **Time:** about 20 s skew with no external NTP source (internal network only).
- **The HR CSV is unsigned.** Each run logs its SHA256.
- **Monitoring runs on demand.** It isn't scheduled and has no alert delivery.
- **Known issue TPM-WMI 1801:** the Secure Boot certificate update can't apply on legacy BIOS firmware.

## 5. Implementation decisions

| Decision | Why | Alternative considered |
|---|---|---|
| Plan/apply split (pure `LabLifecycle` planner + thin AD apply layer) | Decisions are unit-testable without AD; `-WhatIf` prints the plan; safety checks see the whole plan first | Imperative per-user script |
| EmployeeId as the identity key | Names change and collide | Match on name |
| Only `Terminated` offboards; missing rows are orphans | A truncated feed must never disable people | Treat absence as termination |
| Circuit breakers (invalid > 10%, terminations > max(5, 10%)) | A corrupt feed must not cause an outage | Per-row checks only |
| Per-employee error isolation; exit 1 on any failure; rerun converges | One bad record doesn't block the rest | Abort the batch |
| Transfers swap managed groups only | Approved exceptions survive | Reset all groups |
| Offboard = disable, random password, strip groups, move; never delete | Cut access, keep the audit trail | Delete |
| Separate `adm-*` accounts in `OU=Admin` | Admin tiering | One account with admin rights |
| AGDLP; NTFS decides; share permissions broad | One place to audit; ACLs never change | Users or groups directly on ACLs |
| Random SecureString passwords + must-change-at-logon | No shared default password | Default password |
| JSONL audit with runId and redaction | Greppable, SIEM-ready, safe | Transcripts |
| Offline snapshots only | A live snapshot stalled on Windows Hypervisor Platform | Live snapshots |
| Benchmarks assert result counts; the manual benchmark verifies against AD | A fast-but-wrong run can't produce a number | Stopwatch only |
