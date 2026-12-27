# Get-LocalAdminAudit

Lists who has local administrator rights on Windows servers and workstations, flags risky entries, and creates a single HTML report.

![Sample report](sample-report.png)

*Sample report with made-up names.*

Extra local administrators build up over time and are easy to forget. If one of those accounts is stolen, an attacker controls every computer it can manage.

## How members are rated

| Status | Meaning |
| --- | --- |
| Critical | A very broad group, such as Everyone, Authenticated Users, or Domain Users |
| Review | Anything not known to be expected: extra local accounts, directly added users, other groups, and deleted accounts |
| Expected | The built-in Administrator, Domain Admins, and members you list yourself. On domain controllers, also Enterprise Admins |
| Failed | The computer could not be checked. The rest still are |

Members are recognized by their security ID (SID), so renamed accounts and other Windows languages do not fool it.

The report also lists accounts that are administrators on more than one computer.

The script is read-only. It never adds or removes members.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7, run on Windows
- For remote computers: PowerShell remoting and administrator rights on those computers

Remoting is on by default in Windows Server, but **off by default on Windows 10 and 11**. In a domain, turn it on for workstations with Group Policy. To turn it on for one computer, run `Enable-PSRemoting` there as an administrator.

## Usage

Check this computer and open the report:

```powershell
.\Get-LocalAdminAudit.ps1 -Show
```

Check several computers, and treat one extra group as expected:

```powershell
.\Get-LocalAdminAudit.ps1 -ComputerName PC01, PC02 -ExpectedMember 'EXAMPLE\Workstation Admins' -Show
```

Check every enabled computer in Active Directory (needs the ActiveDirectory module):

```powershell
$computers = (Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -like "Windows*"').DNSHostName
.\Get-LocalAdminAudit.ps1 -ComputerName $computers -Show
```

Save only the entries that need attention to a CSV file:

```powershell
.\Get-LocalAdminAudit.ps1 | Where-Object Status -ne 'Expected' | Export-Csv .\review.csv -NoTypeInformation
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-ComputerName` | This computer | Computers to check |
| `-Credential` | Current user | Alternate credentials for remote computers |
| `-ExpectedMember` | None | Members that should be administrators, wildcards allowed. Very broad groups stay Critical even if listed |
| `-ReportPath` | Timestamped HTML file in the current folder | Where to save the report |
| `-Show` | Off | Open the report when finished |

## Limitations

- **Members of groups are not listed.** If a group is an administrator, everyone in it is too, so check who is in it.
- **Only the Administrators group is checked.** Other groups and user rights can also give powerful access.
- **A name that is not found may still be a live account** if its domain could not be reached. Check before removing it.
- **Domain controllers have no local accounts.** Their Administrators group belongs to the whole domain.
- **Computers are checked one at a time.** A long list, or one with many offline computers, takes a while.

Treat the report as sensitive, because it shows attackers which accounts are worth stealing.
