# Get-CertificateExpiry

Finds expired and soon-to-expire certificates on one or more Windows servers and creates a single HTML report, with the most urgent listed first.

![Sample report](sample-report.png)

*Sample report with made-up servers.*

An expired certificate can take down a website, a remote access gateway, or domain controller LDAPS without warning. This script gives you time to renew before that happens.

## How certificates are rated

| Status | Meaning |
| --- | --- |
| Expired | Already past its expiry date |
| Critical | Expires within 14 days |
| Warning | Expires within 60 days |
| OK | More than 60 days left |
| Failed | The server could not be checked. The rest still are |

You can change both limits with parameters.

The report also shows:

- **HTTPS binding:** the address and port using the certificate, so you can tell what an expiry would affect (the report shows the first three)
- **A newer certificate is installed:** a certificate with the same subject and a later expiry date is on that server, so the old one may just need cleaning up

The script is read-only. It never changes or exports certificates.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7, run on Windows
- For remote servers: PowerShell remoting (on by default in Windows Server) and administrator rights on those servers

## Usage

Check this computer and open the report:

```powershell
.\Get-CertificateExpiry.ps1 -Show
```

Check several servers and warn 90 days ahead:

```powershell
.\Get-CertificateExpiry.ps1 -ComputerName WEB01, WEB02 -WarningDays 90 -Show
```

Check every enabled server in Active Directory (needs the ActiveDirectory module):

```powershell
$servers = (Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -like "*Server*"').DNSHostName
.\Get-CertificateExpiry.ps1 -ComputerName $servers -Show
```

Save only the certificates that need attention to a CSV file:

```powershell
.\Get-CertificateExpiry.ps1 | Where-Object Status -ne 'OK' | Export-Csv .\expiring.csv -NoTypeInformation
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-ComputerName` | This computer | Servers to check |
| `-Credential` | Current user | Alternate credentials for remote servers |
| `-StoreName` | `My`, `WebHosting` | Computer certificate stores to read. `My` is shown as Personal in Windows |
| `-ReportPath` | Timestamped HTML file in the current folder | Where to save the report |
| `-WarningDays` | 60 | Warn when this many days or fewer are left |
| `-CriticalDays` | 14 | Critical when this many days or fewer are left |
| `-Show` | Off | Open the report when finished |

## Limitations

- **A blank HTTPS binding does not mean unused.** Only bindings held by Windows itself (HTTP.sys, which IIS uses) are shown. SQL Server, Remote Desktop, LDAPS, Exchange SMTP, and apps with their own web server track certificates elsewhere.
- **IIS central certificate stores are not read**, because those certificates are files on a share.
- **Only computer certificates are checked**, not certificates in a user's or service account's own store.
- **Servers are checked one at a time.** A long list, or one with many offline servers, takes a while.
