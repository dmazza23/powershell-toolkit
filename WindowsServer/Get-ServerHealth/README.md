# Get-ServerHealth

Checks one or more Windows servers and creates a single HTML report, with the servers that need attention listed first.

![Sample report](sample-report.png)

*Sample report with made-up servers.*

## What it checks

| Check | Warning | Critical |
| --- | --- | --- |
| Free space on each local drive | Below 20% | Below 10% |
| Memory in use | Above 90% | |
| Uptime | Over 45 days | |
| Automatic services that are stopped | Any | |
| Pending reboot | Any | |

You can change every number with a parameter. A server that cannot be checked is listed as **Failed**, and the rest are still checked.

The script is read-only. It never changes anything on the servers.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7, run on Windows
- For remote servers: PowerShell remoting (on by default in Windows Server) and administrator rights on those servers

## Usage

Check this computer and open the report:

```powershell
.\Get-ServerHealth.ps1 -Show
```

Check several servers:

```powershell
.\Get-ServerHealth.ps1 -ComputerName DC01, FILE01, SQL01 -Show
```

Check every enabled server in Active Directory (needs the ActiveDirectory module):

```powershell
$servers = (Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -like "*Server*"').DNSHostName
.\Get-ServerHealth.ps1 -ComputerName $servers -Show
```

List only the problems, in the console:

```powershell
.\Get-ServerHealth.ps1 | Where-Object Status -ne 'Healthy' | Format-Table ComputerName, Status, Issues -Wrap
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-ComputerName` | This computer | Servers to check |
| `-Credential` | Current user | Alternate credentials for remote servers |
| `-ReportPath` | Timestamped HTML file in the current folder | Where to save the report |
| `-DiskWarningPercent` | 20 | Warn below this percentage free |
| `-DiskCriticalPercent` | 10 | Critical below this percentage free |
| `-MemoryWarningPercent` | 90 | Warn above this percentage used |
| `-UptimeWarningDays` | 45 | Warn after this many days without a restart |
| `-ExcludeService` | Services that normally stop by themselves | Service names to ignore, wildcards allowed. Your list replaces the default |
| `-Show` | Off | Open the report when finished |

## Limitations

- **Memory is a snapshot.** It shows one moment, not a trend, so it does not replace a monitoring system.
- **High memory use can be normal.** SQL Server, for example, uses most of what it is allowed.
- **Servers are checked one at a time.** A long list, or one with many offline servers, takes a while.
- **Trigger-start services are skipped**, because Windows starts and stops them on demand.
- **Pending file renames are not counted as a pending reboot**, because they often give false alarms.
