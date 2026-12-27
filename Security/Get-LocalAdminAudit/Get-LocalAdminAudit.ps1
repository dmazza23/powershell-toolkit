#Requires -Version 5.1

<#
.SYNOPSIS
    Lists who has local administrator rights on Windows computers and flags risky entries.

.DESCRIPTION
    Reads the local Administrators group on one or more servers or workstations and
    creates an HTML report. Each member is rated:

    - Critical: a very broad group, such as Everyone or Domain Users
    - Review:   anything not known to be expected, including deleted accounts
    - Expected: the built-in Administrator, Domain Admins, and names you list yourself

    Computers that cannot be checked show as Failed.

    The script is read-only. It never adds or removes members.

    The local computer is checked directly. Remote computers are checked over
    PowerShell remoting (WinRM), one at a time.

.PARAMETER ComputerName
    One or more computers to check. Defaults to the local computer.

.PARAMETER Credential
    Alternate credentials for remote computers. Not used for the local computer.

.PARAMETER ExpectedMember
    Members that are supposed to be administrators, such as 'LAB\Server Admins'.
    Wildcards are allowed. A very broad group is still rated Critical if listed here.

.PARAMETER ReportPath
    Path of the HTML report. Defaults to a timestamped file in the current folder.

.PARAMETER Show
    Open the report in the default browser when finished.

.EXAMPLE
    .\Get-LocalAdminAudit.ps1 -Show

    Checks the local computer and opens the report.

.EXAMPLE
    .\Get-LocalAdminAudit.ps1 -ComputerName PC01, PC02 -ExpectedMember 'LAB\Workstation Admins'

    Checks two computers and treats one extra group as expected.

.EXAMPLE
    .\Get-LocalAdminAudit.ps1 | Where-Object Status -ne 'Expected' | Export-Csv .\review.csv -NoTypeInformation

    Saves only the entries that need attention to a CSV file.

.OUTPUTS
    PSCustomObject, one per group member, plus one for each computer that failed.
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName = [Environment]::MachineName,

    [PSCredential]$Credential,

    [string[]]$ExpectedMember = @(),

    [ValidateNotNullOrEmpty()]
    [string]$ReportPath = (Join-Path -Path (Get-Location).Path -ChildPath ('LocalAdminAudit_{0:yyyyMMdd_HHmmss}.html' -f (Get-Date))),

    [switch]$Show
)

# Stop on any unexpected error, so an incomplete check is never reported as clean
$ErrorActionPreference = 'Stop'

# Check the report folder first, so a typo does not waste a long run
$reportFolder = Split-Path -Path $ReportPath -Parent
if ($reportFolder -and -not (Test-Path -Path $reportFolder)) {
    throw "The report folder '$reportFolder' does not exist."
}

#region Data collection

# This block runs on each computer being checked. It only gathers facts. Deciding what
# is risky happens later, on the computer running the script.
$collector = {
    $ErrorActionPreference = 'Stop'

    # ProductType 2 = domain controller. These have no local accounts of their own.
    $isDomainController = (Get-CimInstance -ClassName Win32_OperatingSystem).ProductType -eq 2

    $localUsers = @()
    if (-not $isDomainController) {
        $localUsers = @(Get-CimInstance -ClassName Win32_UserAccount -Filter 'LocalAccount = True')
    }

    # Find the group by its SID, because its name is different in other languages
    $groupSid = [System.Security.Principal.SecurityIdentifier]'S-1-5-32-544'
    $groupName = $groupSid.Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]

    # Get-LocalGroupMember is not used here, because it can fail for the whole group
    # when a single member is a deleted account. This older interface does not.
    $group = [ADSI]"WinNT://$env:COMPUTERNAME/$groupName,group"

    $members = foreach ($member in @($group.Invoke('Members'))) {
        $type = $member.GetType()
        $class = $type.InvokeMember('Class', 'GetProperty', $null, $member, $null)
        $sidBytes = $type.InvokeMember('objectSid', 'GetProperty', $null, $member, $null)
        $sid = New-Object -TypeName System.Security.Principal.SecurityIdentifier -ArgumentList ([byte[]]$sidBytes), 0

        # A SID with no matching name usually belongs to a deleted account
        try { $name = $sid.Translate([System.Security.Principal.NTAccount]).Value }
        catch { $name = $null }

        $localUser = $localUsers | Where-Object { $_.SID -eq $sid.Value }

        [PSCustomObject]@{
            Name       = $name
            Sid        = $sid.Value
            Class      = $class
            IsLocal    = [bool]$localUser
            IsDisabled = [bool]$localUser.Disabled
        }
    }

    [PSCustomObject]@{
        IsDomainController = $isDomainController
        Members            = @($members)
    }
}

function Get-AdminData {
    # Runs the collector directly for this computer, or through remoting for others.
    param([string]$Computer, [scriptblock]$ScriptBlock, [PSCredential]$RemoteCredential)

    $localName = [Environment]::MachineName
    if ($Computer -in '.', 'localhost', $localName -or $Computer -like "$localName.*") {
        return & $ScriptBlock
    }

    $remoteParams = @{
        ComputerName  = $Computer
        ScriptBlock   = $ScriptBlock
        # Give up on an offline computer after about 15 seconds
        SessionOption = New-PSSessionOption -OpenTimeout 15000 -MaxConnectionRetryCount 1
        ErrorAction   = 'Stop'
    }
    if ($RemoteCredential) { $remoteParams.Credential = $RemoteCredential }
    Invoke-Command @remoteParams
}

#endregion

#region Rating

function Get-MemberRating {
    # Returns the status and the reason for one member. SIDs are used where possible,
    # because names can be changed and are translated in other languages.
    param($Member, [bool]$IsDomainController, [string[]]$Expected)

    # Groups that contain nearly everyone. Domain groups are matched by the last part
    # of the SID: 513 = Domain Users, 514 = Domain Guests, 515 = Domain Computers.
    $broadSids = @(
        'S-1-1-0'        # Everyone
        'S-1-5-4'        # Interactive (anyone signed in at the computer)
        'S-1-5-7'        # Anonymous
        'S-1-5-11'       # Authenticated Users
        'S-1-5-32-545'   # Users
        'S-1-5-32-546'   # Guests
    )
    if ($Member.Sid -in $broadSids -or $Member.Sid -match '^S-1-5-21-.+-(513|514|515)$') {
        return 'Critical', 'Very broad group: gives administrator rights to far too many accounts'
    }

    # Names the person running the script has said are fine
    foreach ($pattern in $Expected) {
        if ($Member.Name -like $pattern -or $Member.Sid -eq $pattern) { return 'Expected', 'Listed as expected' }
    }

    # 500 = the built-in Administrator, even if it has been renamed
    if ($Member.Sid -match '^S-1-5-21-.+-500$' -and ($Member.IsLocal -or $IsDomainController)) {
        $state = if ($Member.IsLocal) { if ($Member.IsDisabled) { ' (disabled)' } else { ' (enabled)' } }
        return 'Expected', "Built-in Administrator$state"
    }
    # 512 = Domain Admins, 519 = Enterprise Admins (normal only on domain controllers)
    if ($Member.Sid -match '^S-1-5-21-.+-512$') { return 'Expected', 'Domain Admins' }
    if ($Member.Sid -match '^S-1-5-21-.+-519$' -and $IsDomainController) { return 'Expected', 'Enterprise Admins' }

    # Entra ID accounts and roles have their own kind of SID
    if ($Member.Sid -like 'S-1-12-1-*') { return 'Review', 'Microsoft Entra ID account or role' }
    if (-not $Member.Name) { return 'Review', 'Name not found: probably a deleted account, or its domain could not be reached' }
    if ($Member.IsLocal) {
        if ($Member.IsDisabled) { return 'Review', 'Extra local account (disabled)' }
        return 'Review', 'Extra local account'
    }
    if ($Member.Class -eq 'Group') { return 'Review', 'Group: check who is in it' }
    return 'Review', 'Account added directly instead of through a group'
}

$computers = @($ComputerName | Select-Object -Unique)

$results = @(
    foreach ($computer in $computers) {
        Write-Verbose "Checking $computer"

        # Handle errors per computer, so one that is offline does not stop the rest
        try {
            $data = Get-AdminData -Computer $computer -ScriptBlock $collector -RemoteCredential $Credential
        }
        catch {
            Write-Warning "${computer}: $($_.Exception.Message)"
            [PSCustomObject]@{
                ComputerName = $computer; Status = 'Failed'; Member = $null; Type = $null
                Reason = "Could not be checked: $($_.Exception.Message)"; IsDomainController = $null; SID = $null
            }
            continue
        }

        foreach ($member in $data.Members) {
            $status, $reason = Get-MemberRating -Member $member -IsDomainController $data.IsDomainController -Expected $ExpectedMember
            [PSCustomObject]@{
                ComputerName       = $computer
                Status             = $status
                Member             = if ($member.Name) { $member.Name } else { $member.Sid }
                Type               = if ($member.Name) { $member.Class } else { 'Unknown' }
                Reason             = $reason
                IsDomainController = $data.IsDomainController
                SID                = $member.Sid
            }
        }
    }
)

# List the riskiest first
$severity = @{ Failed = 0; Critical = 1; Review = 2; Expected = 3 }
$results = @($results | Sort-Object -Property { $severity[$_.Status] }, ComputerName, Member)

#endregion

#region HTML report

function ConvertTo-SafeHtml {
    # Escapes characters such as < and & so that values cannot break the page.
    param($Value)
    [System.Net.WebUtility]::HtmlEncode("$Value")
}

$rows = foreach ($r in $results) {
    $details = if ($r.Status -eq 'Failed') { "<td colspan=""3"">$(ConvertTo-SafeHtml $r.Reason)</td>" }
    else {
        "<td>$(ConvertTo-SafeHtml $r.Member)</td><td>$(ConvertTo-SafeHtml $r.Type)</td><td>$(ConvertTo-SafeHtml $r.Reason)</td>"
    }
    $label = if ($r.IsDomainController) { '<br><small>Domain controller</small>' }
    "<tr><td><strong>$(ConvertTo-SafeHtml $r.ComputerName)</strong>$label</td><td><span class=""status $($r.Status)"">$($r.Status)</span></td>$details</tr>"
}

$summary = foreach ($name in 'Failed', 'Critical', 'Review', 'Expected') {
    $count = @($results | Where-Object { $_.Status -eq $name }).Count
    "<div class=""tile""><b>$count</b><span class=""status $name"">$name</span></div>"
}

# An account that is an administrator on many computers does the most damage if stolen,
# so list the ones that appear on more than one. Expected members are left out.
$widespread = @(
    $results | Where-Object { $_.Status -in 'Critical', 'Review' } | Group-Object -Property Member |
        Where-Object { $_.Count -gt 1 } | Sort-Object -Property Count -Descending | Select-Object -First 10
)
$widespreadHtml = if ($widespread) {
    '<h2>Administrator on more than one computer</h2>'
    '<table class="narrow"><thead><tr><th>Member</th><th>Computers</th></tr></thead><tbody>'
    foreach ($item in $widespread) { "<tr><td>$(ConvertTo-SafeHtml $item.Name)</td><td>$($item.Count)</td></tr>" }
    '</tbody></table>'
}

$dcNote = if ($results | Where-Object { $_.IsDomainController }) {
    '<p class="sub">Domain controllers have no local accounts. Their Administrators group is shared by the whole domain.</p>'
}

# Styles are inside the page, so the report is one file that can be emailed or archived
$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Local administrator audit</title>
<style>
body { font-family: 'Segoe UI', Arial, sans-serif; color: #1f2933; margin: 32px; }
h1 { font-size: 24px; margin: 0; }
h2 { font-size: 17px; margin: 0 0 8px; }
.sub { color: #52606d; margin: 4px 0 20px; }
.tiles { display: flex; gap: 12px; margin-bottom: 24px; }
.tile { border: 1px solid #d5dbe1; border-radius: 6px; padding: 12px 16px; min-width: 100px; }
.tile b { display: block; font-size: 26px; margin-bottom: 4px; }
table { border-collapse: collapse; width: 100%; font-size: 14px; margin-bottom: 24px; }
table.narrow { width: auto; min-width: 420px; }
th { text-align: left; background: #f1f4f7; }
th, td { padding: 9px 12px; border-bottom: 1px solid #d5dbe1; vertical-align: top; overflow-wrap: break-word; }
small { color: #52606d; }
.status { white-space: nowrap; border-radius: 4px; padding: 2px 8px; font-size: 13px; font-weight: 600; }
.Expected { background: #dff3e4; color: #1b5e2f; }
.Review { background: #fff0c7; color: #6b4700; }
.Critical { background: #fbdcdc; color: #8c1c1c; }
.Failed { background: #e1e5ea; color: #323f4b; }
</style>
</head>
<body>
<h1>Local administrator audit</h1>
<p class="sub">Created $(Get-Date -Format 'yyyy-MM-dd HH:mm') | Computers: $($computers.Count)</p>
<div class="tiles">
$($summary -join "`n")
</div>
$($widespreadHtml -join "`n")
<h2>All members</h2>
<table>
<thead><tr><th>Computer</th><th>Status</th><th>Member</th><th>Type</th><th>Reason</th></tr></thead>
<tbody>
$($rows -join "`n")
</tbody>
</table>
$dcNote
</body>
</html>
"@

Set-Content -Path $ReportPath -Value $html -Encoding UTF8
Write-Verbose "Report saved to $ReportPath"

if ($Show) { Invoke-Item -Path $ReportPath }

#endregion

# Also return the results, so they can be filtered or passed to other commands
$results
