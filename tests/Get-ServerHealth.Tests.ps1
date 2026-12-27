# Pester 5 tests. All Windows data is mocked, so results do not depend on the test machine.

BeforeAll {
    $script:scriptPath = Join-Path $PSScriptRoot '../WindowsServer/Get-ServerHealth/Get-ServerHealth.ps1'

    # Get-CimInstance only exists on Windows, so provide an empty one elsewhere
    if (-not (Get-Command Get-CimInstance -ErrorAction Ignore)) {
        function global:Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) }
    }

    # The timeout options also only exist on Windows
    if (-not (Get-Command New-PSSessionOption).Parameters.ContainsKey('OpenTimeout')) {
        function global:New-PSSessionOption {
            [CmdletBinding()] param($OpenTimeout, $MaxConnectionRetryCount)
            [System.Management.Automation.Remoting.PSSessionOption]::new()
        }
    }

    function New-FakeDisk {
        param([string]$Id = 'C:', [double]$FreePercent = 60)
        [PSCustomObject]@{ DeviceID = $Id; Size = 100GB; FreeSpace = $FreePercent * 1GB }
    }
    function New-FakeOS {
        param([double]$UptimeDays = 5, [double]$MemoryUsedPercent = 40)
        [PSCustomObject]@{
            Caption = 'Windows Server 2025'; LastBootUpTime = (Get-Date).AddDays(-$UptimeDays)
            TotalVisibleMemorySize = 16MB; FreePhysicalMemory = 16MB * (1 - $MemoryUsedPercent / 100)
        }
    }
}

Describe 'Get-ServerHealth' {
    BeforeEach {
        $script:report = Join-Path $TestDrive "$([guid]::NewGuid()).html"
        # Start from a healthy server. Each test then breaks one thing.
        Mock Get-CimInstance { New-FakeOS } -ParameterFilter { $ClassName -eq 'Win32_OperatingSystem' }
        Mock Get-CimInstance { New-FakeDisk } -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' }
        Mock Get-CimInstance {} -ParameterFilter { $ClassName -eq 'Win32_Service' }
        Mock Test-Path { $false } -ParameterFilter { "$Path" -like 'HKLM:*' }
        Mock Get-ItemProperty { [PSCustomObject]@{ ComputerName = 'SRV' } } -ParameterFilter { "$Path" -like 'HKLM:*' }
        Mock Invoke-Item {}
    }

    It 'rates a server with no problems as healthy and writes the report' {
        $r = & $scriptPath -ReportPath $report
        $r.Status | Should -Be 'Healthy'
        $r.Issues.Count | Should -Be 0
        Get-Content $report -Raw | Should -Match 'Server health report'
        Should -Invoke Invoke-Item -Times 0 -Exactly
    }

    It 'rates a disk with <Free>% free as <Expected>' -ForEach @(
        @{ Free = 20; Expected = 'Healthy' }
        @{ Free = 15; Expected = 'Warning' }
        @{ Free = 10; Expected = 'Warning' }
        @{ Free = 5; Expected = 'Critical' }
    ) {
        Mock Get-CimInstance { New-FakeDisk -FreePercent $Free } -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' }
        (& $scriptPath -ReportPath $report).Status | Should -Be $Expected
    }

    It 'warns about high memory use and long uptime' {
        Mock Get-CimInstance { New-FakeOS -UptimeDays 60.5 -MemoryUsedPercent 95 } -ParameterFilter { $ClassName -eq 'Win32_OperatingSystem' }
        $r = & $scriptPath -ReportPath $report
        $r.Status | Should -Be 'Warning'
        $r.Issues | Should -Be 'Memory is 95% used', 'Not restarted for 60 days'
    }

    It 'warns about a pending reboot' {
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like '*RebootRequired' }
        $r = & $scriptPath -ReportPath $report
        $r.PendingReboot | Should -BeTrue
        $r.Issues | Should -Be 'Reboot pending: Windows Update'
    }

    It 'reports stopped services but skips excluded and trigger-start ones' {
        Mock Get-CimInstance {
            [PSCustomObject]@{ Name = 'Spooler'; DisplayName = 'Print Spooler' }
            [PSCustomObject]@{ Name = 'edgeupdate'; DisplayName = 'Edge Update' }
            [PSCustomObject]@{ Name = 'OnDemand'; DisplayName = 'Trigger Service' }
        } -ParameterFilter { $ClassName -eq 'Win32_Service' }
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like '*OnDemand\TriggerInfo' }
        $r = & $scriptPath -ReportPath $report
        $r.StoppedServices.Name | Should -Be 'Spooler'
        $r.Issues | Should -Be 'Service stopped: Print Spooler (Spooler)'
    }

    It 'marks an unreachable server as failed, lists it first, and still checks the others' {
        Mock Invoke-Command { throw 'WinRM cannot connect' }
        $r = & $scriptPath -ComputerName 'localhost', 'OFFLINE01' -ReportPath $report -WarningAction SilentlyContinue
        $r.ComputerName | Should -Be 'OFFLINE01', 'localhost'
        $r.Status | Should -Be 'Failed', 'Healthy'
        $r[0].Issues | Should -BeLike '*WinRM cannot connect*'
    }

    It 'handles data that has been through PowerShell remoting' {
        # Remoting turns objects into text and back, so do the same here at its default depth
        Mock Invoke-Command {
            $data = [PSCustomObject]@{
                OperatingSystem = 'Windows Server 2022'; LastBoot = (Get-Date); UptimeDays = 1.0
                MemoryTotalGB = 8; MemoryUsedPercent = 50.0
                Disks = @([PSCustomObject]@{ Drive = 'C:'; SizeGB = 100; FreeGB = 5; FreePercent = 5.0 })
                StoppedServices = @([PSCustomObject]@{ Name = 'Spooler'; DisplayName = 'Print Spooler' })
                RebootReasons = @()
            }
            [System.Management.Automation.PSSerializer]::Deserialize([System.Management.Automation.PSSerializer]::Serialize($data, 1))
        }
        $r = & $scriptPath -ComputerName 'REMOTE01' -ReportPath $report
        $r.Status | Should -Be 'Critical'
        $r.Issues | Should -Be 'Drive C: has 5% free (5 of 100 GB)', 'Service stopped: Print Spooler (Spooler)'
        $r.PendingReboot | Should -BeFalse
    }

    It 'escapes HTML in the report' {
        Mock Get-CimInstance { [PSCustomObject]@{ Name = 'x'; DisplayName = '<script>bad</script>' } } -ParameterFilter { $ClassName -eq 'Win32_Service' }
        $null = & $scriptPath -ReportPath $report
        Get-Content $report -Raw | Should -Not -Match '<script>'
    }

    It 'opens the report with -Show' {
        $null = & $scriptPath -ReportPath $report -Show
        Should -Invoke Invoke-Item -Times 1 -Exactly
    }

    It 'rejects a critical threshold above the warning threshold' {
        { & $scriptPath -ReportPath $report -DiskWarningPercent 10 -DiskCriticalPercent 15 } | Should -Throw '*must be lower*'
    }
}
