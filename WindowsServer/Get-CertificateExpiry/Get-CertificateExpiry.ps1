#Requires -Version 5.1

<#
.SYNOPSIS
    Finds expired and soon-to-expire certificates on Windows servers.

.DESCRIPTION
    Reads the computer certificate stores on one or more servers and creates an HTML
    report, with the most urgent certificates first. Each certificate is rated
    Expired, Critical, Warning, or OK. Servers that cannot be checked show as Failed.

    The report also shows which HTTPS bindings use each certificate, and whether a
    newer certificate with the same subject is already installed.

    The script is read-only. It never changes or exports certificates.

    The local computer is checked directly. Remote servers are checked over PowerShell
    remoting (WinRM), one at a time.

.PARAMETER ComputerName
    One or more servers to check. Defaults to the local computer.

.PARAMETER Credential
    Alternate credentials for remote servers. Not used for the local computer.

.PARAMETER StoreName
    Computer certificate stores to read. Defaults to My (shown as Personal in Windows)
    and WebHosting (used by IIS). Stores that do not exist on a server are skipped.

.PARAMETER ReportPath
    Path of the HTML report. Defaults to a timestamped file in the current folder.

.PARAMETER WarningDays
    Warn when a certificate expires within this many days. Default 60.

.PARAMETER CriticalDays
    Rate as critical when a certificate expires within this many days. Default 14.

.PARAMETER Show
    Open the report in the default browser when finished.

.EXAMPLE
    .\Get-CertificateExpiry.ps1 -Show

    Checks the local computer and opens the report.

.EXAMPLE
    .\Get-CertificateExpiry.ps1 -ComputerName WEB01, WEB02 -WarningDays 90

    Checks two servers and warns 90 days ahead.

.EXAMPLE
    .\Get-CertificateExpiry.ps1 | Where-Object Status -ne 'OK' | Export-Csv .\expiring.csv -NoTypeInformation

    Saves only the certificates that need attention to a CSV file.

.OUTPUTS
    PSCustomObject, one per certificate, plus one for each server that failed.
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName = [Environment]::MachineName,

    [PSCredential]$Credential,

    [ValidatePattern('^[\w .-]+$')]
    [string[]]$StoreName = @('My', 'WebHosting'),

    [ValidateNotNullOrEmpty()]
    [string]$ReportPath = (Join-Path -Path (Get-Location).Path -ChildPath ('CertificateExpiry_{0:yyyyMMdd_HHmmss}.html' -f (Get-Date))),

    [ValidateRange(1, 3650)]
    [int]$WarningDays = 60,

    [ValidateRange(1, 3650)]
    [int]$CriticalDays = 14,

    [switch]$Show
)

# Stop on any unexpected error instead of leaving certificates out of the report
$ErrorActionPreference = 'Stop'

#region Validation

if ($CriticalDays -ge $WarningDays) {
    throw "CriticalDays ($CriticalDays) must be lower than WarningDays ($WarningDays)."
}

# Check the report folder first, so a typo does not waste a long run
$reportFolder = Split-Path -Path $ReportPath -Parent
if ($reportFolder -and -not (Test-Path -Path $reportFolder)) {
    throw "The report folder '$reportFolder' does not exist."
}

#endregion

#region Data collection

# This block runs on each server being checked. It only gathers facts. Deciding what
# is urgent happens later, on the computer running the script.
$collector = {
    param([string[]]$Stores)
    $ErrorActionPreference = 'Stop'

    # Find which HTTPS bindings use which certificate. Windows keeps these in the
    # registry: one key for IP address bindings and one for host name (SNI) bindings.
    $bindings = @{}
    foreach ($key in 'SslBindingInfo', 'SslSniBindingInfo') {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Services\HTTP\Parameters\$key"
        if (-not (Test-Path -Path $path)) { continue }

        foreach ($binding in Get-ChildItem -Path $path) {
            $hash = $binding.GetValue('SslCertHash')
            if (-not $hash) { continue }
            # The hash is stored as bytes, so convert it to the usual thumbprint format
            $thumbprint = ($hash | ForEach-Object { $_.ToString('X2') }) -join ''
            $bindings[$thumbprint] = @($bindings[$thumbprint]) + $binding.PSChildName | Where-Object { $_ }
        }
    }

    $certificates = foreach ($store in $Stores) {
        $path = "Cert:\LocalMachine\$store"
        if (-not (Test-Path -Path $path)) { continue }

        foreach ($cert in Get-ChildItem -Path $path) {
            [PSCustomObject]@{
                Name          = $cert.GetNameInfo('SimpleName', $false)
                FriendlyName  = $cert.FriendlyName
                Subject       = $cert.Subject
                Issuer        = $cert.GetNameInfo('SimpleName', $true)
                # UTC avoids mistakes when servers are in different time zones
                ExpiresUtc    = $cert.NotAfter.ToUniversalTime()
                HasPrivateKey = $cert.HasPrivateKey
                Store         = $store
                Thumbprint    = $cert.Thumbprint
                UsedBy        = @($bindings[$cert.Thumbprint] | Where-Object { $_ }) -join ', '
            }
        }
    }

    # Wrapped in one object, so a server with no certificates still returns an answer
    [PSCustomObject]@{ Certificates = @($certificates) }
}

function Get-CertificateData {
    # Runs the collector directly for this computer, or through remoting for others.
    param([string]$Computer, [scriptblock]$ScriptBlock, [string[]]$Stores, [PSCredential]$RemoteCredential)

    $localName = [Environment]::MachineName
    if ($Computer -in '.', 'localhost', $localName -or $Computer -like "$localName.*") {
        return & $ScriptBlock -Stores $Stores
    }

    $remoteParams = @{
        ComputerName  = $Computer
        ScriptBlock   = $ScriptBlock
        ArgumentList  = (, $Stores)   # The comma keeps the list together as one argument
        # Give up on an offline server after about 15 seconds
        SessionOption = New-PSSessionOption -OpenTimeout 15000 -MaxConnectionRetryCount 1
        ErrorAction   = 'Stop'
    }
    if ($RemoteCredential) { $remoteParams.Credential = $RemoteCredential }
    Invoke-Command @remoteParams
}

#endregion

#region Check each server

$now = [DateTime]::UtcNow
$emptyServers = @()
$servers = @($ComputerName | Select-Object -Unique)

$results = @(
    foreach ($computer in $servers) {
        Write-Verbose "Checking $computer"

        # Handle errors per server, so one that is offline does not stop the rest
        try {
            $data = Get-CertificateData -Computer $computer -ScriptBlock $collector -Stores $StoreName -RemoteCredential $Credential
        }
        catch {
            Write-Warning "${computer}: $($_.Exception.Message)"
            [PSCustomObject]@{
                ComputerName = $computer; Status = 'Failed'; DaysLeft = $null; Expires = $null
                Name = $null; FriendlyName = $null; Subject = $null; Issuer = $null; UsedBy = $null
                HasPrivateKey = $null; Store = $null; Thumbprint = $null
                Note = "Could not be checked: $($_.Exception.Message)"
            }
            continue
        }

        $certificates = @($data.Certificates)
        if ($certificates.Count -eq 0) {
            $emptyServers += $computer
            continue
        }

        foreach ($cert in $certificates) {
            $timeLeft = $cert.ExpiresUtc - $now
            $status = if ($timeLeft.TotalSeconds -le 0) { 'Expired' }
                      elseif ($timeLeft.TotalDays -le $CriticalDays) { 'Critical' }
                      elseif ($timeLeft.TotalDays -le $WarningDays) { 'Warning' }
                      else { 'OK' }

            # An old certificate is often left behind after a renewal. Look for a newer
            # one with the same subject, so the reader can tell cleanup from an outage.
            $newer = @($certificates | Where-Object {
                $_.Subject -and $_.Subject -eq $cert.Subject -and $_.ExpiresUtc -gt $cert.ExpiresUtc
            })
            $note = if ($status -ne 'OK' -and $newer.Count -gt 0) {
                if ($cert.UsedBy) { 'A newer certificate is installed, but this one is still in use' }
                else { 'A newer certificate is installed' }
            }

            [PSCustomObject]@{
                ComputerName  = $computer
                Status        = $status
                DaysLeft      = [int][math]::Floor($timeLeft.TotalDays)
                Expires       = $cert.ExpiresUtc.ToLocalTime()
                Name          = if ($cert.Name) { $cert.Name } else { $cert.Subject }
                FriendlyName  = $cert.FriendlyName
                Subject       = $cert.Subject
                Issuer        = $cert.Issuer
                UsedBy        = $cert.UsedBy
                HasPrivateKey = $cert.HasPrivateKey
                Store         = $cert.Store
                Thumbprint    = $cert.Thumbprint
                Note          = $note
            }
        }
    }
)

# List the most urgent first
$severity = @{ Failed = 0; Expired = 1; Critical = 2; Warning = 3; OK = 4 }
$results = @($results | Sort-Object -Property { $severity[$_.Status] }, DaysLeft, ComputerName)

#endregion

#region HTML report

function ConvertTo-SafeHtml {
    # Escapes characters such as < and & so that values cannot break the page.
    param($Value)
    [System.Net.WebUtility]::HtmlEncode("$Value")
}

$rows = foreach ($r in $results) {
    if ($r.Status -eq 'Failed') {
        # There is no certificate to describe, so show the error across the row
        $details = "<td colspan=""5"">$(ConvertTo-SafeHtml $r.Note)</td>"
    }
    else {
        $days = if ($r.Status -eq 'Expired') { 'Expired' } else { "$($r.DaysLeft) days left" }
        $note = if ($r.Note) { "<br><em>$(ConvertTo-SafeHtml $r.Note)</em>" }
        # Show at most three bindings. IIS Express, for example, can reserve about 100.
        $bindingList = @("$($r.UsedBy)" -split ', ' | Where-Object { $_ })
        $usedBy = if ($bindingList.Count -eq 0) { '-' }
                  else { ($bindingList | Select-Object -First 3 | ForEach-Object { ConvertTo-SafeHtml $_ }) -join '<br>' }
        if ($bindingList.Count -gt 3) { $usedBy += "<br><small>and $($bindingList.Count - 3) more</small>" }
        $details = @"
<td>$(ConvertTo-SafeHtml $r.Name)$note</td>
<td class="nowrap">$($r.Expires.ToString('yyyy-MM-dd'))<br><small>$days</small></td>
<td>$usedBy</td>
<td>$(ConvertTo-SafeHtml $r.Issuer)</td>
<td>$(ConvertTo-SafeHtml $r.Store)<br><small class="mono">$(ConvertTo-SafeHtml $r.Thumbprint)</small></td>
"@
    }

    @"
<tr>
<td><strong>$(ConvertTo-SafeHtml $r.ComputerName)</strong></td>
<td><span class="status $($r.Status)">$($r.Status)</span></td>
$details
</tr>
"@
}

$summary = foreach ($name in 'Failed', 'Expired', 'Critical', 'Warning', 'OK') {
    $count = @($results | Where-Object { $_.Status -eq $name }).Count
    "<div class=""tile""><b>$count</b><span class=""status $name"">$name</span></div>"
}

# Name the servers with no certificates, so they are not mistaken for ones that were missed
$emptyText = if ($emptyServers) {
    "<p class=""sub"">No certificates found on: $(ConvertTo-SafeHtml ($emptyServers -join ', '))</p>"
}

# Styles are inside the page, so the report is one file that can be emailed or archived
$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Certificate expiry report</title>
<style>
body { font-family: 'Segoe UI', Arial, sans-serif; color: #1f2933; margin: 32px; }
h1 { font-size: 24px; margin: 0; }
.sub { color: #52606d; margin: 4px 0 20px; }
.tiles { display: flex; gap: 12px; margin-bottom: 24px; }
.tile { border: 1px solid #d5dbe1; border-radius: 6px; padding: 12px 16px; min-width: 100px; }
.tile b { display: block; font-size: 26px; margin-bottom: 4px; }
table { border-collapse: collapse; width: 100%; font-size: 14px; margin-bottom: 20px; }
th { text-align: left; background: #f1f4f7; }
th, td { padding: 10px 12px; border-bottom: 1px solid #d5dbe1; vertical-align: top; }
small, em { color: #52606d; }
.nowrap { white-space: nowrap; }
.mono { font-family: Consolas, monospace; font-size: 11px; }
.status { border-radius: 4px; padding: 2px 8px; font-size: 13px; font-weight: 600; }
.OK { background: #dff3e4; color: #1b5e2f; }
.Warning { background: #fff0c7; color: #6b4700; }
.Critical { background: #fbdcdc; color: #8c1c1c; }
.Expired { background: #8c1c1c; color: #ffffff; }
.Failed { background: #e1e5ea; color: #323f4b; }
</style>
</head>
<body>
<h1>Certificate expiry report</h1>
<p class="sub">Created $(Get-Date -Format 'yyyy-MM-dd HH:mm') | Servers: $($servers.Count) | Critical within $CriticalDays days | Warning within $WarningDays days</p>
<div class="tiles">
$($summary -join "`n")
</div>
<table>
<thead><tr><th>Server</th><th>Status</th><th>Certificate</th><th>Expires</th><th>HTTPS binding</th><th>Issued by</th><th>Store and thumbprint</th></tr></thead>
<tbody>
$($rows -join "`n")
</tbody>
</table>
$emptyText
</body>
</html>
"@

Set-Content -Path $ReportPath -Value $html -Encoding UTF8
Write-Verbose "Report saved to $ReportPath"

if ($results.Count -eq 0) { Write-Warning 'No certificates were found in the stores that were checked.' }
if ($Show) { Invoke-Item -Path $ReportPath }

#endregion

# Also return the results, so they can be filtered or passed to other commands
$results
