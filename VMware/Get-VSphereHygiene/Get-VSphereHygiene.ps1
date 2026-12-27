#Requires -Version 5.1

<#
.SYNOPSIS
    Finds common housekeeping problems in a vSphere environment and creates an HTML report.

.DESCRIPTION
    Connects to a vCenter Server or a single ESXi host and looks for:

    - Old snapshots, and virtual machines (VMs) whose disks need consolidation
    - Datastores that are low on space or not accessible
    - VMware Tools that are missing, out of date, or not running
    - VMs with far more CPU or memory than they use (vCenter only)

    The script is read-only. It never changes VMs, snapshots, or datastores.

.PARAMETER Server
    vCenter Server or ESXi host to check. PowerShell asks for it if you leave it out.

.PARAMETER Credential
    Credentials for the server. If left out, PowerCLI uses saved credentials or your
    Windows account where it can, and otherwise asks.

.PARAMETER ReportPath
    Path of the HTML report. Defaults to a timestamped file in the current folder.

.PARAMETER SnapshotWarningDays
    Warn when a snapshot is at least this many days old. Default 3.

.PARAMETER SnapshotCriticalDays
    Rate as critical when a snapshot is at least this many days old. Default 14.

.PARAMETER DatastoreWarningPercent
    Warn when a datastore has less than this percentage free. Default 20.

.PARAMETER DatastoreCriticalPercent
    Rate as critical when a datastore has less than this percentage free. Default 10.

.PARAMETER OversizedPercent
    List a VM as oversized when its busiest reading stays below this percentage. Default 20.

.PARAMETER OversizedDays
    Days of performance history to look at, from 7 to 30. Default 30.

.PARAMETER ExcludeVM
    VM names to ignore. Wildcards are allowed. Defaults to vCLS*, which are small VMs
    that vSphere manages by itself. Supplying your own list replaces the default.

.PARAMETER SkipOversized
    Skip the oversized VM check, which is the slowest part in a large environment.

.PARAMETER SkipCertificateCheck
    Accept a certificate this computer does not trust, for this PowerShell session only.
    Meant for labs with self-signed certificates. Do not use it in production.

.PARAMETER Show
    Open the report in the default browser when finished.

.EXAMPLE
    .\Get-VSphereHygiene.ps1 -Show

    Asks for the server name, checks it, and opens the report.

.EXAMPLE
    .\Get-VSphereHygiene.ps1 -Server vcenter.example.com -SnapshotWarningDays 7 -SkipOversized

    Warns about snapshots at least a week old and skips the oversized VM check.

.EXAMPLE
    .\Get-VSphereHygiene.ps1 -Server vcenter.example.com | Where-Object Status -eq 'Critical'

    Shows only critical findings in the console.

.OUTPUTS
    PSCustomObject, one per finding.
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Server,

    [PSCredential]$Credential,

    [ValidateNotNullOrEmpty()]
    [string]$ReportPath = (Join-Path -Path (Get-Location).Path -ChildPath ('VSphereHygiene_{0:yyyyMMdd_HHmmss}.html' -f (Get-Date))),

    [ValidateRange(0, 3650)]
    [int]$SnapshotWarningDays = 3,

    [ValidateRange(1, 3650)]
    [int]$SnapshotCriticalDays = 14,

    [ValidateRange(1, 99)]
    [int]$DatastoreWarningPercent = 20,

    [ValidateRange(1, 99)]
    [int]$DatastoreCriticalPercent = 10,

    [ValidateRange(1, 99)]
    [int]$OversizedPercent = 20,

    [ValidateRange(7, 30)]
    [int]$OversizedDays = 30,

    [string[]]$ExcludeVM = @('vCLS*'),

    [switch]$SkipOversized,

    [switch]$SkipCertificateCheck,

    [switch]$Show
)

# Stop on any unexpected error, so an incomplete check is never reported as clean
$ErrorActionPreference = 'Stop'

# Smaller VMs than this are not worth resizing
$minimumCpu = 4
$minimumMemoryGB = 8

#region Validation

if ($SnapshotCriticalDays -le $SnapshotWarningDays) {
    throw "SnapshotCriticalDays ($SnapshotCriticalDays) must be higher than SnapshotWarningDays ($SnapshotWarningDays)."
}
if ($DatastoreCriticalPercent -ge $DatastoreWarningPercent) {
    throw "DatastoreCriticalPercent ($DatastoreCriticalPercent) must be lower than DatastoreWarningPercent ($DatastoreWarningPercent)."
}

$reportFolder = Split-Path -Path $ReportPath -Parent
if ($reportFolder -and -not (Test-Path -Path $reportFolder)) {
    throw "The report folder '$reportFolder' does not exist."
}

# Works with VCF.PowerCLI and with the older VMware.PowerCLI
if (-not (Get-Command -Name Connect-VIServer -ErrorAction Ignore)) {
    throw 'PowerCLI is not installed. Install it with: Install-Module VCF.PowerCLI -Scope CurrentUser'
}

#endregion

#region Helper functions

function New-Finding {
    # Every check returns the same kind of object, so findings can be sorted and exported.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only creates an object in memory.')]
    param([string]$Category, [string]$Status, [string]$Name, [string]$Detail)

    [PSCustomObject]@{ Category = $Category; Status = $Status; Name = $Name; Detail = $Detail }
}

function Get-VMDetail {
    # Combines each VM with the extra details the checks need. Get-View fetches just
    # these properties for every VM in one request, which stays fast at any size.
    param([object[]]$VM, $Connection)

    if ($VM.Count -eq 0) { return }

    $views = @{}
    $properties = 'Snapshot', 'Runtime.ConsolidationNeeded', 'Guest.ToolsVersionStatus2', 'Guest.ToolsRunningStatus'
    foreach ($view in Get-View -ViewType VirtualMachine -Property $properties -Server $Connection) {
        $views["$($view.MoRef)"] = $view
    }

    foreach ($item in $VM) {
        # Stop if details are missing. Carrying on would report the VM as healthy
        # when it was never really checked.
        $view = $views["$($item.Id)"]
        if (-not $view) { throw "No details were returned for VM '$($item.Name)'. It may have just been deleted, so try again." }

        [PSCustomObject]@{
            Name                = $item.Name
            VM                  = $item
            IsRunning           = "$($item.PowerState)" -eq 'PoweredOn'
            NumCpu              = $item.NumCpu
            MemoryGB            = $item.MemoryGB
            HasSnapshot         = [bool]$view.Snapshot
            ConsolidationNeeded = [bool]$view.Runtime.ConsolidationNeeded
            ToolsVersion        = "$($view.Guest.ToolsVersionStatus2)"
            ToolsRunning        = "$($view.Guest.ToolsRunningStatus)"
        }
    }
}

function Get-SnapshotFinding {
    param([object[]]$Detail, $Connection, [int]$WarningDays, [int]$CriticalDays)

    # Only ask about VMs that have a snapshot, which is much faster than asking about all
    $withSnapshot = @($Detail | Where-Object { $_.HasSnapshot })
    if ($withSnapshot.Count -gt 0) {
        foreach ($snapshot in Get-Snapshot -VM $withSnapshot.VM -Server $Connection) {
            $age = [int][math]::Floor(((Get-Date) - $snapshot.Created).TotalDays)
            if ($age -lt $WarningDays) { continue }

            $status = if ($age -ge $CriticalDays) { 'Critical' } else { 'Warning' }
            $size = [math]::Round($snapshot.SizeGB, 1)
            New-Finding -Category 'Snapshots' -Status $status -Name $snapshot.VM.Name -Detail "Snapshot '$($snapshot.Name)' is $age days old and uses $size GB"
        }
    }

    # This flag means a snapshot was deleted but its disk files were left behind
    foreach ($item in $Detail | Where-Object { $_.ConsolidationNeeded }) {
        New-Finding -Category 'Snapshots' -Status 'Warning' -Name $item.Name -Detail 'Disk consolidation is needed'
    }
}

function Get-DatastoreFinding {
    param([object[]]$Datastore, [int]$WarningPercent, [int]$CriticalPercent)

    foreach ($item in $Datastore) {
        if ("$($item.State)" -eq 'Unavailable') {
            New-Finding -Category 'Datastores' -Status 'Critical' -Name $item.Name -Detail 'Not accessible'
            continue
        }
        if (-not $item.CapacityGB) { continue }

        $freePercent = [math]::Round(100 * $item.FreeSpaceGB / $item.CapacityGB, 1)
        if ($freePercent -ge $WarningPercent) { continue }

        $status = if ($freePercent -lt $CriticalPercent) { 'Critical' } else { 'Warning' }
        $free = [math]::Round($item.FreeSpaceGB)
        $capacity = [math]::Round($item.CapacityGB)
        New-Finding -Category 'Datastores' -Status $status -Name $item.Name -Detail "$freePercent% free ($free of $capacity GB)"
    }
}

function Get-ToolsFinding {
    param([object[]]$Detail)

    # The Tools state is only reliable while a VM is running
    foreach ($item in $Detail | Where-Object { $_.IsRunning }) {
        # guestToolsUnmanaged is not listed here on purpose. It is normal for Linux VMs
        # with open-vm-tools, which are updated by the operating system.
        $status, $problem = switch ($item.ToolsVersion) {
            'guestToolsNotInstalled' { 'Warning', 'VMware Tools is not installed' }
            'guestToolsBlacklisted' { 'Critical', 'The installed version has a known problem and must be upgraded' }
            'guestToolsTooOld' { 'Critical', 'The installed version is too old to be supported' }
            'guestToolsSupportedOld' { 'Warning', 'An upgrade is available' }
            'guestToolsNeedUpgrade' { 'Warning', 'An upgrade is available' }
            default {
                if ($item.ToolsRunning -eq 'guestToolsNotRunning') {
                    'Warning', 'VMware Tools is installed but not running'
                }
            }
        }
        if ($status) { New-Finding -Category 'VMware Tools' -Status $status -Name $item.Name -Detail $problem }
    }
}

function Get-OversizedFinding {
    param([object[]]$Detail, $Connection, [int]$Percent, [int]$Days, [int]$MinimumCpu, [int]$MinimumMemoryGB)

    $candidates = @($Detail | Where-Object {
        $_.IsRunning -and ($_.NumCpu -ge $MinimumCpu -or $_.MemoryGB -ge $MinimumMemoryGB)
    })

    foreach ($item in $candidates) {
        # vCenter keeps two-hour averages for a month, so 12 readings make one day
        $stats = @(Get-Stat -Entity $item.VM -Stat 'cpu.usage.average', 'mem.usage.average' -Start (Get-Date).AddDays(-$Days) -IntervalMins 120 -Server $Connection -ErrorAction SilentlyContinue)
        $cpu = @($stats | Where-Object { $_.MetricId -eq 'cpu.usage.average' -and -not $_.Instance })
        $memory = @($stats | Where-Object { $_.MetricId -eq 'mem.usage.average' -and -not $_.Instance })

        # With less than a week of history, a quiet period could look like an oversized VM
        if ($cpu.Count -lt 84 -or $memory.Count -lt 84) {
            Write-Verbose "$($item.Name): less than 7 days of performance history, so its size was not checked"
            continue
        }

        # Judge by the busiest reading, not the average, to allow for regular peaks
        $cpuPeak = [math]::Round(($cpu | Measure-Object -Property Value -Maximum).Maximum, 1)
        $memoryPeak = [math]::Round(($memory | Measure-Object -Property Value -Maximum).Maximum, 1)

        $reasons = @(
            if ($item.NumCpu -ge $MinimumCpu -and $cpuPeak -lt $Percent) {
                "$($item.NumCpu) vCPUs, busiest reading $cpuPeak%"
            }
            if ($item.MemoryGB -ge $MinimumMemoryGB -and $memoryPeak -lt $Percent) {
                "$([math]::Round($item.MemoryGB)) GB memory, busiest reading $memoryPeak% active"
            }
        )
        if ($reasons) { New-Finding -Category 'Oversized VMs' -Status 'Review' -Name $item.Name -Detail ($reasons -join '; ') }
    }
}

function ConvertTo-SafeHtml {
    # Escapes characters such as < and & so that values cannot break the page.
    param($Value)
    [System.Net.WebUtility]::HtmlEncode("$Value")
}

#endregion

#region Connect and check

if ($SkipCertificateCheck) {
    # Session scope means the setting is forgotten when this PowerShell window closes
    $null = Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope Session -Confirm:$false
}

# NotDefault keeps this connection separate from any others open in the same window
$connectParams = @{ Server = $Server; NotDefault = $true }
if ($Credential) { $connectParams.Credential = $Credential }

Write-Verbose "Connecting to $Server"
$connection = Connect-VIServer @connectParams

$oversizedNote = $null
try {
    $vms = @(Get-VM -Server $connection | Where-Object {
        $name = $_.Name
        -not ($ExcludeVM | Where-Object { $name -like $_ })
    })
    $vmDetails = @(Get-VMDetail -VM $vms -Connection $connection)
    $datastores = @(Get-Datastore -Server $connection)
    Write-Verbose "Found $($vms.Count) VMs and $($datastores.Count) datastores"

    $findings = @(
        Get-SnapshotFinding -Detail $vmDetails -Connection $connection -WarningDays $SnapshotWarningDays -CriticalDays $SnapshotCriticalDays
        Get-DatastoreFinding -Datastore $datastores -WarningPercent $DatastoreWarningPercent -CriticalPercent $DatastoreCriticalPercent
        Get-ToolsFinding -Detail $vmDetails

        if ($SkipOversized) {
            $oversizedNote = 'Not checked, because -SkipOversized was used.'
        }
        elseif ("$($connection.ProductLine)" -ne 'vpx') {
            # vpx is the internal name for vCenter. A single host keeps too little history.
            $oversizedNote = 'Not checked, because this needs the performance history in vCenter Server.'
        }
        else {
            Get-OversizedFinding -Detail $vmDetails -Connection $connection -Percent $OversizedPercent -Days $OversizedDays -MinimumCpu $minimumCpu -MinimumMemoryGB $minimumMemoryGB
        }
    )
}
finally {
    # Runs even after an error, so no session is left open on the server
    Disconnect-VIServer -Server $connection -Confirm:$false
}

$categories = 'Snapshots', 'Datastores', 'VMware Tools', 'Oversized VMs'
$severity = @{ Critical = 0; Warning = 1; Review = 2 }
$findings = @($findings | Sort-Object -Property { $severity[$_.Status] }, { [array]::IndexOf($categories, $_.Category) }, Name)

#endregion

#region HTML report

$summary = foreach ($name in 'Critical', 'Warning', 'Review') {
    $count = @($findings | Where-Object { $_.Status -eq $name }).Count
    "<div class=""tile""><b>$count</b><span class=""status $name"">$name</span></div>"
}

# One table per category. Empty ones still appear, to show that they were checked.
$sections = foreach ($category in $categories) {
    $items = @($findings | Where-Object { $_.Category -eq $category })
    "<h2>$category</h2>"

    if ($category -eq 'Oversized VMs' -and $oversizedNote) { "<p class=""sub"">$oversizedNote</p>" }
    elseif ($items.Count -eq 0) { '<p class="sub">Nothing found.</p>' }
    else {
        '<table><thead><tr><th class="name">Name</th><th class="state">Status</th><th>Detail</th></tr></thead><tbody>'
        foreach ($item in $items) {
            "<tr><td><strong>$(ConvertTo-SafeHtml $item.Name)</strong></td><td><span class=""status $($item.Status)"">$($item.Status)</span></td><td>$(ConvertTo-SafeHtml $item.Detail)</td></tr>"
        }
        '</tbody></table>'
    }
}

# Styles are inside the page, so the report is one file that can be emailed or archived
$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>vSphere hygiene report</title>
<style>
body { font-family: 'Segoe UI', Arial, sans-serif; color: #1f2933; margin: 32px; }
h1 { font-size: 24px; margin: 0; }
h2 { font-size: 17px; margin: 28px 0 8px; }
.sub { color: #52606d; margin: 4px 0 20px; }
.tiles { display: flex; gap: 12px; }
.tile { border: 1px solid #d5dbe1; border-radius: 6px; padding: 12px 16px; min-width: 100px; }
.tile b { display: block; font-size: 26px; margin-bottom: 4px; }
table { border-collapse: collapse; width: 100%; font-size: 14px; table-layout: fixed; }
th { text-align: left; background: #f1f4f7; }
th, td { padding: 9px 12px; border-bottom: 1px solid #d5dbe1; vertical-align: top; overflow-wrap: anywhere; }
.name { width: 28%; }
.state { width: 110px; }
.status { border-radius: 4px; padding: 2px 8px; font-size: 13px; font-weight: 600; }
.Critical { background: #fbdcdc; color: #8c1c1c; }
.Warning { background: #fff0c7; color: #6b4700; }
.Review { background: #dce9f9; color: #174a80; }
</style>
</head>
<body>
<h1>vSphere hygiene report</h1>
<p class="sub">$(ConvertTo-SafeHtml $Server) | Created $(Get-Date -Format 'yyyy-MM-dd HH:mm') | $($vms.Count) VMs and $($datastores.Count) datastores checked</p>
<div class="tiles">
$($summary -join "`n")
</div>
$($sections -join "`n")
</body>
</html>
"@

Set-Content -Path $ReportPath -Value $html -Encoding UTF8
Write-Verbose "Report saved to $ReportPath"

if ($Show) { Invoke-Item -Path $ReportPath }

#endregion

# Also return the findings, so they can be filtered or passed to other commands
$findings
