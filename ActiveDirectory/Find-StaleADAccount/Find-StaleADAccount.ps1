#Requires -Version 5.1

<#
.SYNOPSIS
    Reports stale Active Directory accounts and can optionally disable and move them.

.DESCRIPTION
    Finds enabled user and computer accounts with no recent activity and writes them
    to a CSV report. By default the script is read-only.

    With -Disable, stale accounts are disabled, stamped with a note in their
    description, and (with -TargetOU) moved to a holding OU. Accounts that look
    sensitive, such as privileged accounts, service accounts, and domain controllers,
    are reported but never changed.

    Nothing is ever deleted.

.PARAMETER DaysInactive
    Days without activity before an account counts as stale. Default 90, minimum 30.

.PARAMETER AccountType
    User, Computer, or All. Default All.

.PARAMETER SearchBase
    Distinguished name of the OU to search. Defaults to the whole domain.

.PARAMETER ExcludeOU
    One or more OU distinguished names to skip, including everything beneath them.

.PARAMETER ExcludeAccount
    One or more SamAccountName patterns to skip. Wildcards are allowed.

.PARAMETER ReportPath
    Path of the CSV report. Defaults to a timestamped file in the current folder.

.PARAMETER Disable
    Disable the stale accounts. Prompts for each one unless -Confirm:$false is used.

.PARAMETER TargetOU
    Distinguished name of the OU to move accounts to after they are disabled.

.PARAMETER MaxDisable
    Safety limit. If more accounts than this would be disabled, none are. Default 50.

.PARAMETER Server
    Domain controller or domain to query.

.PARAMETER Credential
    Alternate credentials for Active Directory.

.EXAMPLE
    .\Find-StaleADAccount.ps1

    Reports all users and computers inactive for 90 days. Changes nothing.

.EXAMPLE
    .\Find-StaleADAccount.ps1 -AccountType Computer -DaysInactive 180

    Reports computers inactive for 180 days.

.EXAMPLE
    .\Find-StaleADAccount.ps1 -Disable -TargetOU 'OU=Disabled,DC=lab,DC=local' -WhatIf

    Previews which accounts would be disabled and moved, without changing them.

.OUTPUTS
    PSCustomObject, one per stale account.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Report')]
[OutputType([PSCustomObject])]
param(
    [ValidateRange(30, 3650)]
    [int]$DaysInactive = 90,

    [ValidateSet('User', 'Computer', 'All')]
    [string]$AccountType = 'All',

    [ValidateNotNullOrEmpty()]
    [string]$SearchBase,

    [string[]]$ExcludeOU = @(),

    [string[]]$ExcludeAccount = @(),

    [ValidateNotNullOrEmpty()]
    [string]$ReportPath = (Join-Path -Path (Get-Location).Path -ChildPath ('StaleADAccounts_{0:yyyyMMdd_HHmmss}.csv' -f (Get-Date))),

    # Separate parameter set: TargetOU and MaxDisable only make sense with -Disable
    [Parameter(Mandatory, ParameterSetName = 'Disable')]
    [switch]$Disable,

    [Parameter(ParameterSetName = 'Disable')]
    [ValidateNotNullOrEmpty()]
    [string]$TargetOU,

    [Parameter(ParameterSetName = 'Disable')]
    [ValidateRange(1, 10000)]
    [int]$MaxDisable = 50,

    [ValidateNotNullOrEmpty()]
    [string]$Server,

    [PSCredential]$Credential
)

# Stop on any unexpected error instead of carrying on with partial data
$ErrorActionPreference = 'Stop'

#region Helper functions

function Get-ProtectionReason {
    # Returns why an account must not be changed automatically, or nothing if it is safe.
    param($Account, [string]$Type)

    # Well-known accounts, matched by SID so renaming them makes no difference:
    # 500 = Administrator, 501 = Guest, 502 = krbtgt
    if ("$($Account.SID)" -match '-(500|501|502)$') { return 'Built-in account' }

    # adminCount = 1 means the account is, or once was, in a privileged group
    if ($Account.adminCount -eq 1) { return 'Privileged (adminCount=1)' }

    if ($Type -eq 'User') {
        # A user with a service principal name is almost always a service account
        if (@($Account.ServicePrincipalNames | Where-Object { $_ }).Count -gt 0) { return 'Service account (has SPN)' }
        if ($Account.SamAccountName -like '*$') { return 'Possible trust account' }
    }
    else {
        # Primary group 516 = domain controllers, 521 = read-only domain controllers
        if ($Account.PrimaryGroupID -in 516, 521) { return 'Domain controller' }
        # Used by Entra Seamless SSO. It never logs on, but disabling it breaks sign-in.
        if ($Account.Name -eq 'AZUREADSSOACC') { return 'Entra Seamless SSO account' }
        if (@($Account.ServicePrincipalNames) -like 'MSClusterVirtualServer/*') { return 'Failover cluster object' }
    }
}

function Test-Excluded {
    # True if the account matches a name pattern or sits beneath an excluded OU.
    param($Account, [string[]]$NamePattern, [string[]]$OU)

    foreach ($pattern in $NamePattern) {
        if ($Account.SamAccountName -like $pattern) { return $true }
    }
    foreach ($path in $OU) {
        if ($Account.DistinguishedName.EndsWith(",$path", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Export-Report {
    # -WhatIf:$false so that a -WhatIf run still produces a report to review.
    param([object[]]$Row)

    $Row | Select-Object -Property * -ExcludeProperty ObjectGUID |
        Export-Csv -Path $ReportPath -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false
}

#endregion

#region Setup and validation

try {
    Import-Module -Name ActiveDirectory
}
catch {
    throw "The ActiveDirectory module could not be loaded. Install RSAT or run this on a domain controller. $($_.Exception.Message)"
}

# Connection settings that are passed to every AD cmdlet
$adParams = @{}
if ($Server) { $adParams.Server = $Server }
if ($Credential) { $adParams.Credential = $Credential }

# Check the destination before touching any account, so a typo cannot cause a half-finished run
if ($TargetOU) {
    try {
        $null = Get-ADOrganizationalUnit -Identity $TargetOU @adParams
    }
    catch {
        throw "TargetOU '$TargetOU' could not be read. No accounts were changed. $($_.Exception.Message)"
    }
}

$now = Get-Date
$cutoff = $now.AddDays(-$DaysInactive)
Write-Verbose "Accounts with no activity since $cutoff are considered stale."

#endregion

#region Find stale accounts

$searchParams = @{
    Filter     = 'Enabled -eq $true'
    Properties = 'LastLogonDate', 'PasswordLastSet', 'whenCreated', 'Description',
                 'adminCount', 'ServicePrincipalNames', 'PrimaryGroupID'
}
if ($SearchBase) { $searchParams.SearchBase = $SearchBase }

$types = if ($AccountType -eq 'All') { 'User', 'Computer' } else { $AccountType }

$results = @(
    foreach ($type in $types) {
        $accounts = if ($type -eq 'User') {
            Get-ADUser @searchParams @adParams
        }
        else {
            # Managed service accounts are a kind of computer object, so filter them out
            Get-ADComputer @searchParams @adParams | Where-Object { $_.ObjectClass -eq 'computer' }
        }

        foreach ($account in $accounts) {
            # Any one of these being recent means the account is not stale. Checking the
            # creation date protects new accounts that have simply not been used yet.
            if ($account.LastLogonDate -gt $cutoff) { continue }
            if ($account.PasswordLastSet -gt $cutoff) { continue }
            if ($account.whenCreated -gt $cutoff) { continue }
            if (Test-Excluded -Account $account -NamePattern $ExcludeAccount -OU $ExcludeOU) { continue }

            $reason = Get-ProtectionReason -Account $account -Type $type

            [PSCustomObject]@{
                SamAccountName  = $account.SamAccountName
                Name            = $account.Name
                Type            = $type
                LastLogonDate   = $account.LastLogonDate
                DaysInactive    = if ($account.LastLogonDate) { [int][math]::Floor(($now - $account.LastLogonDate).TotalDays) } else { 'Never logged on' }
                PasswordLastSet = $account.PasswordLastSet
                Created         = $account.whenCreated
                Description     = $account.Description
                Protected       = $reason
                Action          = if ($reason) { 'Skipped (protected)' } else { 'Reported' }
                # The parent OU is recorded so a moved account can be put back.
                # The pattern ignores escaped commas in names such as "CN=Doe\, Jane".
                OriginalOU      = $account.DistinguishedName -replace '^.+?(?<!\\),', ''
                ObjectGUID      = $account.ObjectGUID
            }
        }
    }
)

if ($results.Count -eq 0) {
    Write-Warning "No stale accounts found (threshold: $DaysInactive days). No report was written."
    return
}

# Save the report before making changes, so there is a record even if the run is interrupted
Export-Report -Row $results

#endregion

#region Disable and move (only with -Disable)

$limitError = $null

if ($Disable) {
    $candidates = @($results | Where-Object { -not $_.Protected })

    if ($candidates.Count -gt $MaxDisable) {
        # A large count often means a wrong threshold or search base, so change nothing
        $limitError = "$($candidates.Count) accounts would be disabled, which is over the limit of $MaxDisable. " +
                      'No accounts were changed. Review the report, then raise -MaxDisable if this is expected.'
        foreach ($row in $candidates) { $row.Action = 'Not changed (over MaxDisable)' }
    }
    else {
        $operation = if ($TargetOU) { "Disable and move to $TargetOU" } else { 'Disable' }

        foreach ($row in $candidates) {
            # ShouldProcess is what makes -WhatIf and -Confirm work
            if (-not $PSCmdlet.ShouldProcess("$($row.Type) $($row.SamAccountName)", $operation)) {
                $row.Action = if ($WhatIfPreference) { 'WhatIf: would disable' } else { 'Declined at prompt' }
                continue
            }

            # Handle errors per account, so one failure does not stop the rest.
            # The GUID is used because it stays the same when an account moves.
            $completed = @()
            try {
                Disable-ADAccount -Identity $row.ObjectGUID -Confirm:$false @adParams
                $completed += 'Disabled'

                # Keep the old description after the note. AD allows 1024 characters.
                $note = "[Disabled $($now.ToString('yyyy-MM-dd')): inactive $DaysInactive+ days] $($row.Description)".Trim()
                if ($note.Length -gt 1024) { $note = $note.Substring(0, 1024) }
                Set-ADObject -Identity $row.ObjectGUID -Description $note -Confirm:$false @adParams

                if ($TargetOU) {
                    Move-ADObject -Identity $row.ObjectGUID -TargetPath $TargetOU -Confirm:$false @adParams
                    $completed += 'Moved'
                }
                $row.Action = $completed -join ', '
            }
            catch {
                # Record what did succeed, so the report shows the account's real state
                $row.Action = (@($completed) + "Error: $($_.Exception.Message)") -join ', '
                Write-Warning "$($row.SamAccountName): $($row.Action)"
            }
        }
    }

    # Save again, now with the outcome for each account
    Export-Report -Row $results
}

#endregion

Write-Verbose "Report saved to $ReportPath"
$results | Select-Object -Property * -ExcludeProperty ObjectGUID

# Raised last so the report and output are available first
if ($limitError) { throw $limitError }
