# Get-VSphereHygiene

Finds common housekeeping problems in a vSphere environment and creates a single HTML report.

![Sample report](sample-report.png)

*Sample report with made-up servers.*

## What it checks

| Check | Warning | Critical |
| --- | --- | --- |
| Snapshot age | 3 days or more | 14 days or more |
| Disk consolidation needed | Any | |
| Datastore free space | Below 20% | Below 10%, or not accessible |
| VMware Tools on running VMs | Missing, not running, or upgrade available | Unsupported or has a known problem |

It also lists **oversized VMs** for review. These have at least 4 vCPUs or 8 GB of memory, and their busiest two-hour average in the last 30 days stayed below 20%.

You can change the snapshot, datastore, and oversized limits with parameters.

The script is read-only. It never changes VMs, snapshots, or datastores.

## Requirements

- PowerShell 7 or Windows PowerShell 5.1
- PowerCLI, either the current `VCF.PowerCLI` or the older `VMware.PowerCLI`
- A vCenter Server or ESXi account. The built-in **Read-only** role, assigned at the top level, is the recommended choice

Install PowerCLI:

```powershell
Install-Module VCF.PowerCLI -Scope CurrentUser
```

If `VMware.PowerCLI` is already installed, you can keep using it with this script.

## Usage

Run it and enter the server name when asked:

```powershell
.\Get-VSphereHygiene.ps1 -Show
```

In a lab with a self-signed certificate:

```powershell
.\Get-VSphereHygiene.ps1 -SkipCertificateCheck -Show
```

Give the server name, and allow snapshots up to a week:

```powershell
.\Get-VSphereHygiene.ps1 -Server vcenter.example.com -SnapshotWarningDays 7 -Show
```

Save the findings to a CSV file:

```powershell
.\Get-VSphereHygiene.ps1 -Server vcenter.example.com | Export-Csv .\findings.csv -NoTypeInformation
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-Server` | Asks | vCenter Server or ESXi host to check |
| `-Credential` | Saved or current user, otherwise asks | Credentials for the server |
| `-ReportPath` | Timestamped HTML file in the current folder | Where to save the report |
| `-SnapshotWarningDays` | 3 | Warn at this snapshot age |
| `-SnapshotCriticalDays` | 14 | Critical at this snapshot age |
| `-DatastoreWarningPercent` | 20 | Warn below this percentage free |
| `-DatastoreCriticalPercent` | 10 | Critical below this percentage free |
| `-OversizedPercent` | 20 | List a VM when its busiest reading stays below this |
| `-OversizedDays` | 30 | Days of history to look at, from 7 to 30 |
| `-ExcludeVM` | `vCLS*` | VM names to ignore, wildcards allowed. Your list replaces the default |
| `-SkipOversized` | Off | Skip the slowest check |
| `-SkipCertificateCheck` | Off | Accept an untrusted certificate for this session. For labs only |
| `-Show` | Off | Open the report when finished |

## Limitations

- **Oversized VMs are suggestions, not instructions.** Readings are two-hour averages, so short spikes are hidden. Ask the application owner before reducing anything.
- **Memory shows what is active, not what is reserved by software.** Databases and Java apps often hold memory that looks idle here but is needed.
- **The oversized check needs vCenter** and at least 7 days of performance history. It is skipped on a single ESXi host.
- **Some snapshots are supposed to exist for a while**, such as ones held by backup or replication products. Check before deleting.
- **Results depend on permissions.** VMs and datastores the account cannot see are not in the report.
