# Find-StaleADAccount

Finds enabled Active Directory users and computers that are no longer in use and writes them to a CSV report. It can also disable them and move them to a holding OU.

Unused accounts are an easy way in for attackers and a common audit finding. This script makes the cleanup repeatable and leaves a record of what changed.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7
- The ActiveDirectory module (part of RSAT, and already on domain controllers)
- Read access to the domain for reports
- For `-Disable`: permission to disable accounts and edit their descriptions, plus move them if you use `-TargetOU`

## Usage

Report only (the default, changes nothing):

```powershell
.\Find-StaleADAccount.ps1
```

Computers inactive for 180 days, in one OU:

```powershell
.\Find-StaleADAccount.ps1 -AccountType Computer -DaysInactive 180 -SearchBase 'OU=Workstations,DC=lab,DC=local'
```

Preview a cleanup:

```powershell
.\Find-StaleADAccount.ps1 -Disable -TargetOU 'OU=Disabled,DC=lab,DC=local' -WhatIf
```

Run the cleanup, with a prompt for each account:

```powershell
.\Find-StaleADAccount.ps1 -Disable -TargetOU 'OU=Disabled,DC=lab,DC=local'
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-DaysInactive` | 90 | Days without activity before an account is stale (minimum 30) |
| `-AccountType` | All | `User`, `Computer`, or `All` |
| `-SearchBase` | Whole domain | OU to search |
| `-ExcludeOU` | None | OUs to skip, including everything beneath them |
| `-ExcludeAccount` | None | Account name patterns to skip, such as `svc-*` |
| `-ReportPath` | Timestamped CSV in the current folder | Where to save the report |
| `-Disable` | Off | Disable stale accounts |
| `-TargetOU` | None | Move accounts here after disabling them |
| `-MaxDisable` | 50 | If more accounts than this would be disabled, none are |
| `-Server` | Automatic | Domain controller or domain to query |
| `-Credential` | Current user | Alternate credentials |

`-WhatIf`, `-Confirm`, and `-Verbose` are also supported.

## Sample output

Illustrative data, with some columns left out:

```text
SamAccountName Type     DaysInactive    Protected                 Action
-------------- ----     ------------    ---------                 ------
jsmith         User     214                                       Reported
temp.intern    User     Never logged on                           Reported
svc-backup     User     131             Service account (has SPN) Skipped (protected)
WS-0147$       Computer 302                                       Reported
```

## How an account is judged stale

All of these must be older than the threshold:

1. Last logon, or no logon on record
2. Last password change, or none on record
3. Creation date, so new unused accounts are not flagged

## Accounts that are never changed

These appear in the report if stale, but `-Disable` skips them:

- Built-in Administrator, Guest, and krbtgt, even if renamed
- Accounts with `adminCount=1` (current or former privileged group members)
- User accounts with a service principal name
- User accounts whose name ends in `$` (possible trust accounts)
- Domain controllers and failover cluster objects
- `AZUREADSSOACC`, used by Entra Seamless SSO

Group managed service accounts are left out completely.

## Limitations

- **Logon dates are approximate.** The script uses `lastLogonTimestamp`, which can lag by up to about 14 days. That is why the minimum threshold is 30 days.
- **Cloud sign-ins are not visible.** In a hybrid setup, someone who only signs in to Microsoft 365 can look inactive here. Check Entra sign-in activity before disabling users.
- **Service accounts without an SPN are not detected.** Use `-ExcludeAccount` or `-ExcludeOU` for them.
- **People on long leave will be flagged.** Check the list with HR or managers first.

## Undoing a change

The report's `OriginalOU` column shows where each account came from:

```powershell
$user = Get-ADUser jsmith
Enable-ADAccount -Identity $user
Move-ADObject -Identity $user.ObjectGUID -TargetPath 'OU=Staff,DC=lab,DC=local'
```

The original text follows the `[Disabled ...]` note in the account's description.
