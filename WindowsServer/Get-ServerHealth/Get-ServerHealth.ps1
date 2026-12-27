#Requires -Version 5.1

<#
.SYNOPSIS
    Checks the health of one or more Windows servers and creates an HTML report.

.DESCRIPTION
    Checks disk space, memory, uptime, stopped automatic services, and pending reboots.
    Each server is rated Healthy, Warning, Critical, or Failed (could not be checked).

    The script is read-only. It never changes anything on the servers it checks.

    The local computer is checked directly. Remote servers are checked over PowerShell
    remoting (WinRM), one at a time.

.PARAMETER ComputerName
    One or more servers to check. Defaults to the local computer.

.PARAMETER Credential
    Alternate credentials for remote servers. Not used for the local computer.

.PARAMETER ReportPath
    Path of the HTML report. Defaults to a timestamped file in the current folder.

.PARAMETER DiskWarningPercent
    Warn when a drive has less than this percentage free. Default 20.

.PARAMETER DiskCriticalPercent
    Rate as critical when a drive has less than this percentage free. Default 10.

.PARAMETER MemoryWarningPercent
    Warn when more than this percentage of memory is in use. Default 90.

.PARAMETER UptimeWarningDays
    Warn when a server has been running longer than this many days. Default 45,
    which usually means it has missed a monthly patching reboot.

.PARAMETER ExcludeService
    Service names to ignore. Wildcards are allowed. The default list covers services
    that normally stop by themselves. Supplying your own list replaces it.

.PARAMETER Show
    Open the report in the default browser when finished.

.EXAMPLE
    .\Get-ServerHealth.ps1 -Show

    Checks the local computer and opens the report.

.EXAMPLE
    .\Get-ServerHealth.ps1 -ComputerName DC01, FILE01, SQL01

    Checks three servers and creates one report.

.EXAMPLE
    .\Get-ServerHealth.ps1 -ComputerName (Get-Content .\servers.txt) | Where-Object Status -ne 'Healthy'

    Checks every server listed in a text file and shows only those needing attention.

.OUTPUTS
    PSCustomObject, one per server.
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName = [Environment]::MachineName,

    [PSCredential]$Credential,

    [ValidateNotNullOrEmpty()]
    [string]$ReportPath = (Join-Path -Path (Get-Location).Path -ChildPath ('ServerHealth_{0:yyyyMMdd_HHmmss}.html' -f (Get-Date))),

    [ValidateRange(1, 99)]
    [int]$DiskWarningPercent = 20,

    [ValidateRange(1, 99)]
    [int]$DiskCriticalPercent = 10,

    [ValidateRange(1, 99)]
    [int]$MemoryWarningPercent = 90,

    [ValidateRange(1, 3650)]
    [int]$UptimeWarningDays = 45,

    [string[]]$ExcludeService = @('edgeupdate', 'gupdate', 'GoogleUpdater*', 'MapsBroker', 'sppsvc', 'clr_optimization*'),

    [switch]$Show
)

# Stop on any unexpected error instead of reporting partial data as healthy
$ErrorActionPreference = 'Stop'

#region Validation

if ($DiskCriticalPercent -ge $DiskWarningPercent) {
    throw "DiskCriticalPercent ($DiskCriticalPercent) must be lower than DiskWarningPercent ($DiskWarningPercent)."
}

# Check the report folder first, so a typo does not waste a long run
$reportFolder = Split-Path -Path $ReportPath -Parent
if ($reportFolder -and -not (Test-Path -Path $reportFolder)) {
    throw "The report folder '$reportFolder' does not exist."
}

#endregion

#region Data collection

# This block runs on each server being checked. It only gathers facts. Deciding what
# counts as a problem happens later, on the computer running the script.
$collector = {
    $ErrorActionPreference = 'Stop'

    $os = Get-CimInstance -ClassName Win32_OperatingSystem

    # DriveType 3 = local fixed disks, which leaves out DVD drives and network drives
    $disks = foreach ($disk in Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3') {
        if ($disk.Size -gt 0) {
            [PSCustomObject]@{
                Drive       = $disk.DeviceID
                SizeGB      = [math]::Round($disk.Size / 1GB, 1)
                FreeGB      = [math]::Round($disk.FreeSpace / 1GB, 1)
                FreePercent = [math]::Round(100 * $disk.FreeSpace / $disk.Size, 1)
            }
        }
    }

    # Automatic services that are not running. Trigger-start services are skipped,
    # because Windows starts and stops those on demand.
    $services = foreach ($service in Get-CimInstance -ClassName Win32_Service -Filter "StartMode = 'Auto' AND State = 'Stopped'") {
        $triggerKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$($service.Name)\TriggerInfo"
        if (-not (Test-Path -Path $triggerKey -ErrorAction SilentlyContinue)) {
            [PSCustomObject]@{ Name = $service.Name; DisplayName = $service.DisplayName }
        }
    }

    # Windows records a pending reboot in several places, so check each one
    $rebootReasons = @(
        if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
            'Windows component changes'
        }
        if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
            'Windows Update'
        }
        # The names differ when the computer was renamed but not yet restarted
        $nameKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName'
        $activeName = (Get-ItemProperty -Path "$nameKey\ActiveComputerName").ComputerName
        $newName = (Get-ItemProperty -Path "$nameKey\ComputerName").ComputerName
        if ($activeName -ne $newName) { 'Computer rename' }
    )

    [PSCustomObject]@{
        OperatingSystem   = $os.Caption
        LastBoot          = $os.LastBootUpTime
        UptimeDays        = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalDays, 1)
        MemoryTotalGB     = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)   # Windows gives this in KB
        MemoryUsedPercent = [math]::Round(100 * (1 - $os.FreePhysicalMemory / $os.TotalVisibleMemorySize), 1)
        Disks             = @($disks)
        StoppedServices   = @($services)
        RebootReasons     = @($rebootReasons)
    }
}

function Get-HealthData {
    # Runs the collector directly for this computer, or through remoting for others.
    param([string]$Computer, [scriptblock]$ScriptBlock, [PSCredential]$RemoteCredential)

    $localName = [Environment]::MachineName
    if ($Computer -in '.', 'localhost', $localName -or $Computer -like "$localName.*") {
        return & $ScriptBlock
    }

    $remoteParams = @{
        ComputerName  = $Computer
        ScriptBlock   = $ScriptBlock
        # Give up on an offline server after about 15 seconds
        SessionOption = New-PSSessionOption -OpenTimeout 15000 -MaxConnectionRetryCount 1
        ErrorAction   = 'Stop'
    }
    if ($RemoteCredential) { $remoteParams.Credential = $RemoteCredential }
    Invoke-Command @remoteParams
}

#endregion

#region Check each server

$results = @(
    foreach ($computer in ($ComputerName | Select-Object -Unique)) {
        Write-Verbose "Checking $computer"

        # Handle errors per server, so one that is offline does not stop the rest
        try {
            $data = Get-HealthData -Computer $computer -ScriptBlock $collector -RemoteCredential $Credential
        }
        catch {
            Write-Warning "${computer}: $($_.Exception.Message)"
            [PSCustomObject]@{
                ComputerName      = $computer
                Status            = 'Failed'
                Issues            = @("Could not be checked: $($_.Exception.Message)")
                OperatingSystem   = $null
                LastBoot          = $null
                UptimeDays        = $null
                MemoryTotalGB     = $null
                MemoryUsedPercent = $null
                PendingReboot     = $null
                Disks             = @()
                StoppedServices   = @()
            }
            continue
        }

        # Compare the facts with the thresholds. Critical and warning issues are kept
        # apart so that the most serious ones are listed first.
        $critical = @()
        $warning = @()

        foreach ($disk in $data.Disks) {
            $text = "Drive $($disk.Drive) has $($disk.FreePercent)% free ($($disk.FreeGB) of $($disk.SizeGB) GB)"
            if ($disk.FreePercent -lt $DiskCriticalPercent) { $critical += $text }
            elseif ($disk.FreePercent -lt $DiskWarningPercent) { $warning += $text }
        }

        if ($data.MemoryUsedPercent -gt $MemoryWarningPercent) {
            $warning += "Memory is $($data.MemoryUsedPercent)% used"
        }
        if ($data.UptimeDays -gt $UptimeWarningDays) {
            $warning += "Not restarted for $([math]::Floor($data.UptimeDays)) days"
        }
        if (@($data.RebootReasons).Count -gt 0) {
            $warning += "Reboot pending: $($data.RebootReasons -join ', ')"
        }

        $stopped = @(
            foreach ($service in $data.StoppedServices) {
                # Ignore the service if its name matches any of the excluded patterns
                if (-not ($ExcludeService | Where-Object { $service.Name -like $_ })) { $service }
            }
        )
        foreach ($service in $stopped) {
            $warning += "Service stopped: $($service.DisplayName) ($($service.Name))"
        }

        $status = if ($critical) { 'Critical' } elseif ($warning) { 'Warning' } else { 'Healthy' }

        [PSCustomObject]@{
            ComputerName      = $computer
            Status            = $status
            Issues            = @($critical + $warning)
            OperatingSystem   = $data.OperatingSystem
            LastBoot          = $data.LastBoot
            UptimeDays        = $data.UptimeDays
            MemoryTotalGB     = $data.MemoryTotalGB
            MemoryUsedPercent = $data.MemoryUsedPercent
            PendingReboot     = @($data.RebootReasons).Count -gt 0
            Disks             = @($data.Disks)
            StoppedServices   = $stopped
        }
    }
)

# List the servers that need attention first
$severity = @{ Failed = 0; Critical = 1; Warning = 2; Healthy = 3 }
$results = @($results | Sort-Object -Property { $severity[$_.Status] }, ComputerName)

#endregion

#region HTML report

function ConvertTo-SafeHtml {
    # Escapes characters such as < and & so that values cannot break the page.
    param($Value)
    [System.Net.WebUtility]::HtmlEncode("$Value")
}

$rows = foreach ($r in $results) {
    $issues = if ($r.Issues.Count -gt 0) {
        '<ul>' + (($r.Issues | ForEach-Object { "<li>$(ConvertTo-SafeHtml $_)</li>" }) -join '') + '</ul>'
    }
    else { 'None' }

    # Servers that could not be checked have no figures to show
    if ($r.Status -eq 'Failed') { $uptime = $memory = $diskText = '-' }
    else {
        $uptime = "$($r.UptimeDays) days"
        $memory = "$($r.MemoryUsedPercent)% of $($r.MemoryTotalGB) GB"
        $diskText = ($r.Disks | ForEach-Object { ConvertTo-SafeHtml "$($_.Drive) $($_.FreePercent)% free" }) -join '<br>'
    }

    @"
<tr>
<td><strong>$(ConvertTo-SafeHtml $r.ComputerName)</strong><br><small>$(ConvertTo-SafeHtml $r.OperatingSystem)</small></td>
<td><span class="status $($r.Status)">$($r.Status)</span></td>
<td>$issues</td>
<td>$diskText</td>
<td>$memory</td>
<td>$uptime</td>
</tr>
"@
}

$summary = foreach ($name in 'Failed', 'Critical', 'Warning', 'Healthy') {
    $count = @($results | Where-Object { $_.Status -eq $name }).Count
    "<div class=""tile""><b>$count</b><span class=""status $name"">$name</span></div>"
}

# Styles are inside the page, so the report is one file that can be emailed or archived
$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Server health report</title>
<style>
body { font-family: 'Segoe UI', Arial, sans-serif; color: #1f2933; margin: 32px; }
h1 { font-size: 24px; margin: 0; }
.sub { color: #52606d; margin: 4px 0 20px; }
.tiles { display: flex; gap: 12px; margin-bottom: 24px; }
.tile { border: 1px solid #d5dbe1; border-radius: 6px; padding: 12px 16px; min-width: 100px; }
.tile b { display: block; font-size: 26px; margin-bottom: 4px; }
table { border-collapse: collapse; width: 100%; font-size: 14px; }
th { text-align: left; background: #f1f4f7; }
th, td { padding: 10px 12px; border-bottom: 1px solid #d5dbe1; vertical-align: top; }
th:nth-child(n+4), td:nth-child(n+4) { white-space: nowrap; }
ul { margin: 0; padding-left: 18px; }
small { color: #52606d; }
.status { border-radius: 4px; padding: 2px 8px; font-size: 13px; font-weight: 600; }
.Healthy { background: #dff3e4; color: #1b5e2f; }
.Warning { background: #fff0c7; color: #6b4700; }
.Critical { background: #fbdcdc; color: #8c1c1c; }
.Failed { background: #e1e5ea; color: #323f4b; }
</style>
</head>
<body>
<h1>Server health report</h1>
<p class="sub">Created $(Get-Date -Format 'yyyy-MM-dd HH:mm') | Disk warning below $DiskWarningPercent%, critical below $DiskCriticalPercent% | Memory warning above $MemoryWarningPercent% | Uptime warning after $UptimeWarningDays days</p>
<div class="tiles">
$($summary -join "`n")
</div>
<table>
<thead><tr><th>Server</th><th>Status</th><th>Issues</th><th>Disks</th><th>Memory used</th><th>Uptime</th></tr></thead>
<tbody>
$($rows -join "`n")
</tbody>
</table>
</body>
</html>
"@

Set-Content -Path $ReportPath -Value $html -Encoding UTF8
Write-Verbose "Report saved to $ReportPath"

if ($Show) { Invoke-Item -Path $ReportPath }

#endregion

# Also return the results, so they can be filtered or passed to other commands
$results
