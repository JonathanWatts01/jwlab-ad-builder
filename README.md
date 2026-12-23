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
| `01-Build-DC.ps1` | Rename, static IP, install AD DS, promote to a new forest | Planned |
| `02-Configure-Services.ps1` | DNS forwarders, DHCP scope and options | Planned |
| `03-Create-Structure.ps1` | OUs, security groups, users and memberships from a CSV | **Done** |
| `04-Configure-GPOs.ps1` | Sales share and permissions, drive map, logon banner, lockout policy | Planned |
| `05-Join-Client.ps1` | Join a workstation to the domain and move it to Workstations | Planned |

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

## Skills practiced in the lab

- Active Directory: OUs, users, groups, delegation, separate admin accounts, AD Recycle Bin
- Group Policy: drive maps with item-level targeting, logon banner, account lockout, Control Panel restrictions
- DHCP and DNS on Windows Server
- Backup and recovery: Windows Server Backup system state, DSRM
- Jira Service Management: request types, queues, SLAs, automation flows, Confluence knowledge base
- PowerShell automation for repeatable builds

## Notes

This is a personal lab. Names in the sample data are fictional, and no credentials are stored in this repository.
