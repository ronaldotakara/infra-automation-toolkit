# Infra Automation Toolkit

A collection of automation tools for day-to-day infrastructure work:
Active Directory identity governance, Windows server inventory, and
Oracle Cloud Infrastructure operations.

These scripts were born from real operational needs. When the console
did not give a clear enough view, the answer was to build the tool,
validate it against a real environment, and keep it.

## Safety principles

Every script in this toolkit follows the same rules:

- **Parameters, not hardcoded values.** No domain, OU, group, or path
  is baked into the code.
- **Report before change.** Scripts that modify anything first produce
  a report of what would be affected.
- **Simulation by default.** Mutating scripts only apply changes with
  an explicit `-Apply` switch.
- **CSV output.** Results are exported in a format that can be
  filtered, compared over time, and used as audit evidence.

## Active Directory

| Script | What it does |
| --- | --- |
| `Get-PasswordNeverExpiresUsers.ps1` | Lists users with PasswordNeverExpires enabled, with context to tell service accounts from forgotten ones |
| `Disable-PasswordNeverExpires.ps1` | Reports, then optionally disables, PasswordNeverExpires for users in a scope |
| `Get-PasswordExpiryReport.ps1` | Lists enabled users whose password expires within the next N days |
| `Get-CannotChangePasswordUsers.ps1` | Lists users who cannot change their own password |
| `Get-InactiveUsers.ps1` | Lists enabled users with no logon for N days, including accounts that never logged on |
| `Get-InactiveComputers.ps1` | Lists computer accounts with no logon for N days, including machines that never logged on |
| `Copy-UserGroupMembership.ps1` | Copies direct group membership from a model user to another user |
| `Get-GroupMembers.ps1` | Lists group members alphabetically, optionally recursive |
| `Get-ServerInventory.ps1` | Lists enabled servers in an OU with OS and last logon |

### Notes on last logon data

`LastLogonDate` / `LastLogonTimeStamp` replicate between domain
controllers with a delay that can reach roughly 14 days by design.
Treat inactivity thresholds with that margin in mind before disabling
or deleting accounts.

## Windows

| Script | What it does |
| --- | --- |
| `Get-ComputerAvailability.ps1` | Checks whether computers are online and who is logged on, using CIM |

Ping may be blocked by firewall rules on machines that are up. An
"Offline" result means "did not answer ICMP", not proof the machine
is off.

## OCI

| Script | What it does |
| --- | --- |
| `clone-oci-volumes.sh` | Clones boot and block volumes of one or more instances (1, 1,3,5, 1-4, or all) with one consolidated plan and a single confirmation |
| `oci-volume-clone-gui.py` | Local Windows desktop front-end for volume cloning: pick compartment, select instances, review consolidated plan, confirm once |
| `copy-oci-security-list.sh` | Copies a Security List (ingress + egress rules) to a target compartment/VCN, replacing the manual download-split-create flow |

The clone tool is dry-run by default (`--apply` to execute), retries
only read operations so a timeout cannot duplicate a clone, validates
operator selection, shows volume sizes and total cloned storage before
confirmation, warns about crash consistency when the instance is
running, and never writes OCIDs or raw API output to its log.
Co-authored with Rodrigo Viegas.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+ for the AD/Windows scripts
- RSAT Active Directory module for the AD scripts
- Bash, OCI CLI, and jq for the OCI script
- Appropriate permissions in the target domain

## About

Built and maintained by Ronaldo Takara, cloud infrastructure
specialist working with OCI and Azure, hybrid infrastructure,
disaster recovery, FinOps, and automation. Scripts were developed
with AI assistance, reviewed, and validated in production use.
