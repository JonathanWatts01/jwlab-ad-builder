# JWLab AD Builder

PowerShell scripts that build and configure a small Active Directory lab from scratch: domain controller, DNS, DHCP, OUs, users, groups and Group Policy. The goal is a lab that can be torn down and rebuilt on fresh evaluation VMs in minutes instead of hours of clicking.

The lab is used to practice day-to-day IT support work: onboarding and offboarding, access problems, Group Policy, backups and restores, with tickets tracked in Jira Service Management.

## Lab layout

| Machine  | Role                                   | OS                         | Address              |
|----------|----------------------------------------|----------------------------|----------------------|
| DC01     | Domain controller, DNS, DHCP           | Windows Server 2025        | 10.10.10.10 (static) |
| CLIENT01 | Domain-joined workstation, RSAT        | Windows 11 Enterprise      | DHCP (10.10.10.100+) |

- Domain: `jwlab.internal`
- Network: VirtualBox NAT network `LabNet`, 10.10.10.0/24
- Host: Windows 11 Pro PC running VirtualBox

```
JWLab (OU)
├── IT
├── Sales
├── HR
├── Workstations
└── Disabled Users
```

## Scripts

| Script | What it does | Status |
|--------|--------------|--------|
| `01-Build-DC.ps1` | Static IP, DNS, rename, install AD DS, create the forest (run twice, restart between) | **Done** |
| `02-Configure-Services.ps1` | DNS forwarders, reverse zone, DHCP role, authorization, scope and options | **Done** |
| `03-Create-Structure.ps1` | OUs, security groups, users and memberships from a CSV | **Done** |
| `04-Configure-GPOs.ps1` | Sales share and permissions, account lockout, logon banner, Sales Control Panel restriction, S: drive map with item-level targeting | **Done** |
| `05-Join-Client.ps1` | Check DHCP/DNS, rename and join a workstation into OU=Workstations | **Done** |
| `06-Hardening-and-Recovery.ps1` | AD Recycle Bin, separate admin account in Domain Admins, backup disk, Windows Server Backup with a nightly system state backup task | **Done** |
| `07-AD-Audit-Report.ps1` | Read-only audit: unexpected admins (recursive), disabled accounts still in groups, passwords that never expire, stale and never-used accounts; HTML and CSV report | **Done** |

## Full rebuild order

On fresh evaluation VMs attached to the `LabNet` NAT network (VirtualBox NAT DHCP turned off):

1. Install Windows Server on the DC VM. **Download this repo first** (Code > Download ZIP) and extract it to `C:\Scripts`, because stage 1 points DNS at the server itself.
2. DC01: `01-Build-DC.ps1` (stage 1, restart), `01-Build-DC.ps1` again (stage 2, creates the forest and restarts).
3. DC01, signed in as `JWLAB\Administrator`: `02-Configure-Services.ps1`, then copy `data\users.sample.csv` to `data\users.csv` (add any other users) and run `03-Create-Structure.ps1 -CsvPath .\data\users.csv`, then `04-Configure-GPOs.ps1`.
4. DC01: add a second virtual disk (40 GB), then run `06-Hardening-and-Recovery.ps1`.
5. Install Windows 11 on the client VM, download the repo, run `05-Join-Client.ps1` as the local admin.

Run every script with `-WhatIf` first.

## Full rebuild test (December 24, 2026)

All five scripts were run in order on brand-new evaluation VMs, with the repo downloaded straight from GitHub onto each machine:

| Step | Result |
|------|--------|
| `01-Build-DC.ps1` | Stage 1 set 10.10.10.10, DNS 127.0.0.1, renamed to DC01; stage 2 created `jwlab.internal`. Re-run reports "already a domain controller". |
| `02-Configure-Services.ps1` | Forwarders, reverse zone, DHCP role, authorization, scope 10.10.10.100-200 with options. Re-run: 7 already in place, 0 changed, 0 errors. |
| `03-Create-Structure.ps1` | 6 OUs, 3 groups, 5 users, 5 memberships, 0 errors. |
| `04-Configure-GPOs.ps1` | Share, lockout, banner, Control Panel GPO, targeted S: drive map, 0 errors. |
| `05-Join-Client.ps1` | Client got lease 10.10.10.100 from the new DHCP server, found the DC via DNS SRV, joined into `OU=Workstations`, renamed to CLIENT01. |

End-to-end check on the rebuilt client: logon banner shown, a Sales-Team user (mchen) was forced to change the temporary password, received `S:` automatically, could create files on it, and was blocked from Control Panel.

### Bugs found and fixed during the rebuild

- **Empty forwarder list:** a fresh DNS server has no forwarders, and `Compare-Object` fails on an empty list. Replaced with a sorted string comparison.
- **DHCP option IDs:** `Get-DhcpServerv4OptionValue` returns `OptionId` as UInt32, so hashtable lookups with int keys never matched and the script always reported "changed". Cast to `[int]`.
- **Chicken-and-egg DNS:** the fixed script couldn't be downloaded because the DC had no forwarders yet, which was the bug being fixed. Set forwarders by hand, cleared the DNS server cache (`Clear-DnsServerCache`), then pulled the fix.

### Rebuild tips

- Give the DC VM plain NAT only long enough to download the repo, then switch it to `LabNet` before running `01-Build-DC.ps1`.
- Clients can go straight onto `LabNet`; the DC provides DHCP and internet DNS.
- During Windows 11 setup, create a local account (Sign-in options, Domain join instead); the AD join is done by `05-Join-Client.ps1`.
- `raw.githubusercontent.com` caches for a few minutes after an upload; add `?x=$(Get-Random)` to the URL to get the newest file.

## 03-Create-Structure.ps1

Reads a CSV and creates whatever is missing:

1. The `JWLab` root OU and the department OUs
2. Any security group named in the CSV (global security groups in `JWLab`)
3. Any user that doesn't exist yet, in the OU from the CSV
4. Group memberships

**Design choices**

- **Idempotent:** anything that already exists is skipped and never changed, so the script can be run again safely. A second run reports `exists` for everything and changes nothing.
- **Preview first:** supports `-WhatIf`, which lists every change without making it.
- **No stored passwords:** the initial password is prompted for once at run time (as a secure string) and is never written to a file. New users must change it at first sign-in.
- **Keeps going on errors:** a failure on one user is reported and counted, and the rest of the CSV is still processed.

### CSV format

```csv
FirstName,LastName,SamAccountName,Department,Title,OU,Groups
Maria,Chen,mchen,Sales,Account Executive,Sales,Sales-Team
Devin,Patel,dpatel,IT,Help Desk Technician,IT,IT-Team
```

`Groups` can list several groups separated by semicolons, for example `Sales-Team;VPN-Users`.

A sample file is in `data/users.sample.csv`. Copy it to `data/users.csv` and edit it; `data/users.csv` is excluded from Git so a real user list is never committed.

### Usage

Run from a domain controller, or from a domain-joined machine with RSAT, as a domain admin account:

```powershell
cd C:\Scripts\jwlab-ad-builder
Set-ExecutionPolicy -Scope Process Bypass
Unblock-File .\scripts\*.ps1

# Preview
.\scripts\03-Create-Structure.ps1 -CsvPath .\data\users.csv -WhatIf

# Apply
.\scripts\03-Create-Structure.ps1 -CsvPath .\data\users.csv
```

### Tested result

First run on the lab domain (1 existing user, 4 new):

```
Summary
  OUs created         0
  Groups created      2
  Users created       4
  Users skipped       1
  Memberships added   4
  Errors              0
```

Second run: everything reported `exists`; users skipped 5, all other counts 0. A new user (mchen) signed in to CLIENT01, was forced to change the temporary password, and received the S: drive through her Sales-Team membership.

## 04-Configure-GPOs.ps1

Run on the domain controller as a domain admin. Configures:

1. **Sales share** `\\DC01\Sales` (folder, SMB share, Change on the share and Modify on NTFS for `Sales-Team`)
2. **Account lockout** in the Default Domain Policy (5 attempts, 15-minute lockout and reset)
3. **Logon banner** GPO linked to the domain root
4. **Sales - Block Control Panel** GPO linked to the Sales OU
5. **Sales - Drive Map** GPO linked to the JWLab OU: maps `S:` with **item-level targeting** on `Sales-Team`, so the drive follows group membership, not OU

The GroupPolicy module has no cmdlets for drive-map preferences or account lockout, so the script writes `Drives.xml` and `GptTmpl.inf` in SYSVOL directly, registers the Drive Maps client-side extension on the GPO, and raises the GPO version so clients apply the change.

```powershell
# Always back up GPOs before changing them
Backup-GPO -All -Path C:\GPOBackup

.\scripts\04-Configure-GPOs.ps1 -WhatIf
.\scripts\04-Configure-GPOs.ps1
gpupdate /force
```

Existing GPOs are detected by name; pass `-BannerGpoName`, `-SalesGpoName` or `-DriveMapGpoName` to match a domain built by hand.

### Tested result

- WhatIf against the hand-built domain: 13 items already in place, 0 errors.
- Rebuild test: the three GPOs were deleted (after `Backup-GPO`) and recreated by the script. On CLIENT01 the logon banner appeared before sign-in, a Sales-Team user (mchen) got `S:` and had Control Panel blocked, and an IT user (dpatel) got no `S:` drive.

## 06-Hardening-and-Recovery.ps1

Run on DC01 after a second virtual disk (40 GB) has been added to the VM.

1. **AD Recycle Bin:** enabled (permanent), so deleted users and groups can be restored with their memberships
2. **Separate admin account:** `arivera.adm` in the IT OU, member of Domain Admins; everyday work uses a normal account
3. **Backup volume:** finds the blank disk, initializes it and formats it as NTFS `Backup`
4. **Windows Server Backup:** installs the feature and registers a nightly scheduled task that runs a system state backup; `-BackupNow` also runs one immediately

```powershell
.\scripts\06-Hardening-and-Recovery.ps1 -WhatIf
.\scripts\06-Hardening-and-Recovery.ps1 -BackupNow
wbadmin get versions
```

### Tested result

- Real run: 0 errors. System state backup to `E:` completed (can recover System State); task "JWLab System State Backup" is Ready.
- Domain Admins shows Administrator and Alex Rivera (Admin).
- Recycle Bin drill: `jkim` deleted with `Remove-ADUser`, restored with `Restore-ADObject`, and came back still in Sales-Team.

## 07-AD-Audit-Report.ps1

Read-only audit of the domain. Changes nothing, so it can run any time (or on a schedule).

| Severity | Finding |
|----------|---------|
| High | Unexpected privileged access (admin group member not in `-ApprovedAdmins`), checked recursively through nested groups |
| High | Password not required |
| Medium | Disabled but still in groups (offboarding not finished) |
| Medium | Password never expires |
| Medium | Stale account (no sign-in for `-StaleDays`, default 90) |
| Low | Never signed in (created more than `-NewAccountDays` ago, default 14) |
| Info | Approved privileged access |

All users are read in one query and every check filters that list. Results are saved as a styled HTML report with summary cards and as a CSV, both timestamped in `C:\Scripts\Reports`.

```powershell
.\scripts\07-AD-Audit-Report.ps1
.\scripts\07-AD-Audit-Report.ps1 -StaleDays 60 -ApprovedAdmins Administrator, arivera.adm
```

### Tested result

Three findings were planted (a sales user added to Domain Admins, a disabled user left in a group, a password set to never expire), then fixed after the first report:

| Report | High | Medium | Low | Info |
|--------|------|--------|-----|------|
| Before remediation | 1 | 3 | 4 | 2 |
| After remediation | 0 | 1 | 4 | 2 |

The remaining Medium is the built-in Administrator account, documented as an accepted exception. The High finding showed the sales user in both Domain Admins and Administrators, the second through nesting, which only the recursive check catches.

## Skills practiced in the lab

- Active Directory: OUs, users, groups, delegation, separate admin accounts, AD Recycle Bin
- Group Policy: drive maps with item-level targeting, logon banner, account lockout, Control Panel restrictions
- DHCP and DNS on Windows Server
- Backup and recovery: Windows Server Backup system state, DSRM
- Jira Service Management: request types, queues, SLAs, automation flows, Confluence knowledge base
- PowerShell automation for repeatable builds
- PowerShell reporting: AD access reviews with HTML and CSV output

## Notes

This is a personal lab. Names in the sample data are fictional, and no credentials are stored in this repository.
