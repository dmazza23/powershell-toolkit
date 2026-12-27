# Pester 5 tests. PowerCLI is fully mocked, so no vCenter is needed. A separate CI job
# runs the script with the real PowerCLI against a vCenter simulator.

BeforeAll {
    $script:scriptPath = Join-Path $PSScriptRoot '../VMware/Get-VSphereHygiene/Get-VSphereHygiene.ps1'
    Import-Module (Join-Path $PSScriptRoot 'Stubs/PowerCLI/PowerCLI.psm1') -Force

    function New-FakeVM {
        param(
            [string]$Name = 'app01', [string]$Power = 'PoweredOn', [int]$Cpu = 2, [double]$Memory = 4,
            [string]$Tools = 'guestToolsCurrent', [string]$Running = 'guestToolsRunning',
            [switch]$HasSnapshot, [switch]$Consolidate
        )
        [PSCustomObject]@{
            Name = $Name; Id = "VirtualMachine-$Name"; PowerState = $Power; NumCpu = $Cpu; MemoryGB = $Memory
            # Only used by the Get-View mock. The script must not read it from here.
            FakeView = [PSCustomObject]@{
                MoRef    = "VirtualMachine-$Name"
                Snapshot = if ($HasSnapshot) { 'yes' }
                Runtime  = [PSCustomObject]@{ ConsolidationNeeded = [bool]$Consolidate }
                Guest    = [PSCustomObject]@{ ToolsVersionStatus2 = $Tools; ToolsRunningStatus = $Running }
            }
        }
    }
    function New-FakeDatastore {
        param([string]$Name = 'ds01', [double]$Free = 60, [string]$State = 'Available')
        [PSCustomObject]@{ Name = $Name; State = $State; CapacityGB = 100; FreeSpaceGB = $Free }
    }
    function New-FakeStat {
        param([double]$Cpu, [double]$Memory, [int]$Count = 360, [double]$CpuSpike = 0)
        1..$Count | ForEach-Object {
            [PSCustomObject]@{ MetricId = 'cpu.usage.average'; Instance = ''; Value = $Cpu }
            [PSCustomObject]@{ MetricId = 'mem.usage.average'; Instance = ''; Value = $Memory }
        }
        if ($CpuSpike) { [PSCustomObject]@{ MetricId = 'cpu.usage.average'; Instance = ''; Value = $CpuSpike } }
    }
}

Describe 'Get-VSphereHygiene' {
    BeforeEach {
        $script:report = Join-Path $TestDrive "$([guid]::NewGuid()).html"
        $script:params = @{ Server = 'vc.example.test'; ReportPath = $report }
        Mock Connect-VIServer { [PSCustomObject]@{ Name = 'vc.example.test'; ProductLine = 'vpx' } }
        Mock Disconnect-VIServer {}
        Mock Set-PowerCLIConfiguration {}
        Mock Get-VM { New-FakeVM }
        Mock Get-View { (Get-VM).FakeView }
        Mock Get-Datastore { New-FakeDatastore }
        Mock Get-Snapshot {}
        Mock Get-Stat {}
        Mock Invoke-Item {}
    }

    It 'finds nothing in a healthy environment, and still writes the report' {
        & $scriptPath @params | Should -BeNullOrEmpty
        ([regex]::Matches((Get-Content $report -Raw), 'Nothing found')).Count | Should -Be 4
        Should -Invoke Get-Snapshot -Times 0 -Exactly
        Should -Invoke Disconnect-VIServer -Times 1 -Exactly
        Should -Invoke Set-PowerCLIConfiguration -Times 0 -Exactly
    }

    It 'rates a snapshot that is <Age> days old as <Expected>' -ForEach @(
        @{ Age = 2.9; Expected = $null }
        @{ Age = 3.1; Expected = 'Warning' }
        @{ Age = 14.1; Expected = 'Critical' }
    ) {
        Mock Get-VM { New-FakeVM -HasSnapshot }
        Mock Get-Snapshot { [PSCustomObject]@{ Name = 'before patch'; Created = (Get-Date).AddDays(-$Age); SizeGB = 12.34; VM = [PSCustomObject]@{ Name = 'app01' } } }
        $r = & $scriptPath @params
        $r.Status | Should -Be $Expected
        if ($Expected) { $r.Detail | Should -BeLike "Snapshot 'before patch' is * days old and uses 12.3 GB" }
    }

    It 'reports disks that need consolidation' {
        Mock Get-VM { New-FakeVM -Consolidate }
        (& $scriptPath @params).Detail | Should -Be 'Disk consolidation is needed'
    }

    It 'rates a datastore with <Free>% free as <Expected>' -ForEach @(
        @{ Free = 20; Expected = $null }
        @{ Free = 15; Expected = 'Warning' }
        @{ Free = 5; Expected = 'Critical' }
    ) {
        Mock Get-Datastore { New-FakeDatastore -Free $Free }
        (& $scriptPath @params).Status | Should -Be $Expected
    }

    It 'reports a datastore that is not accessible' {
        Mock Get-Datastore { New-FakeDatastore -State 'Unavailable' }
        (& $scriptPath @params).Detail | Should -Be 'Not accessible'
    }

    It 'rates VMware Tools state <Tools> as <Expected>' -ForEach @(
        @{ Tools = 'guestToolsCurrent'; Expected = $null }
        @{ Tools = 'guestToolsUnmanaged'; Expected = $null }
        @{ Tools = 'guestToolsSupportedOld'; Expected = 'Warning' }
        @{ Tools = 'guestToolsNotInstalled'; Expected = 'Warning' }
        @{ Tools = 'guestToolsTooOld'; Expected = 'Critical' }
    ) {
        Mock Get-VM { New-FakeVM -Tools $Tools }
        (& $scriptPath @params).Status | Should -Be $Expected
    }

    It 'reports VMware Tools that is not running, but only on running VMs' {
        Mock Get-VM {
            New-FakeVM -Name 'on' -Running 'guestToolsNotRunning'
            New-FakeVM -Name 'off' -Running 'guestToolsNotRunning' -Power 'PoweredOff'
        }
        (& $scriptPath @params).Name | Should -Be 'on'
    }

    It 'lists an oversized VM with its busiest readings' {
        Mock Get-VM { New-FakeVM -Cpu 8 -Memory 32 }
        Mock Get-Stat { New-FakeStat -Cpu 4 -Memory 9 }
        $r = & $scriptPath @params
        $r.Status | Should -Be 'Review'
        $r.Detail | Should -Be '8 vCPUs, busiest reading 4%; 32 GB memory, busiest reading 9% active'
    }

    It 'does not list a large VM that is <Why>' -ForEach @(
        @{ Why = 'busy at times'; Stats = @{ Cpu = 4; Memory = 60; CpuSpike = 85 } }
        @{ Why = 'too new to judge'; Stats = @{ Cpu = 4; Memory = 9; Count = 40 } }
    ) {
        Mock Get-VM { New-FakeVM -Cpu 8 -Memory 32 }
        Mock Get-Stat { New-FakeStat @Stats }
        & $scriptPath @params | Should -BeNullOrEmpty
    }

    It 'does not ask for performance data on small VMs' {
        $null = & $scriptPath @params
        Should -Invoke Get-Stat -Times 0 -Exactly
    }

    It 'explains why the oversized check was left out on a single host' {
        Mock Connect-VIServer { [PSCustomObject]@{ ProductLine = 'embeddedEsx' } }
        Mock Get-VM { New-FakeVM -Cpu 8 }
        $null = & $scriptPath @params
        Should -Invoke Get-Stat -Times 0 -Exactly
        Get-Content $report -Raw | Should -Match 'needs the performance history in vCenter'
    }

    It 'ignores excluded VMs' {
        Mock Get-VM { New-FakeVM -Name 'vCLS-1234' -Tools 'guestToolsNotInstalled' }
        & $scriptPath @params | Should -BeNullOrEmpty
    }

    It 'disconnects even when a check fails, and does not write a report' {
        Mock Get-Datastore { throw 'permission denied' }
        { & $scriptPath @params } | Should -Throw '*permission denied*'
        Should -Invoke Disconnect-VIServer -Times 1 -Exactly
        Test-Path $report | Should -BeFalse
    }

    It 'stops instead of reporting a VM as healthy when its details are missing' {
        Mock Get-View {}
        { & $scriptPath @params } | Should -Throw "*No details were returned for VM 'app01'*"
        Test-Path $report | Should -BeFalse
    }

    It 'handles an environment with no VMs' {
        Mock Get-VM {}
        & $scriptPath @params | Should -BeNullOrEmpty
        Get-Content $report -Raw | Should -Match '0 VMs'
    }

    It 'only relaxes certificate checks when asked, and only for the session' {
        $null = & $scriptPath @params -SkipCertificateCheck
        Should -Invoke Set-PowerCLIConfiguration -Times 1 -Exactly -ParameterFilter { $Scope -eq 'Session' }
    }

    It 'escapes HTML in the report' {
        Mock Get-VM { New-FakeVM -Name '<script>bad</script>' -Consolidate }
        $null = & $scriptPath @params
        $html = Get-Content $report -Raw
        $html | Should -Not -Match '<script>'
        $html | Should -Match '&lt;script&gt;'
    }
}
