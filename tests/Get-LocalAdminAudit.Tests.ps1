# Pester 5 tests for the rating and the report, using made-up members. Reading the real
# Administrators group is tested by a separate CI step on a real Windows machine.

BeforeAll {
    $script:scriptPath = Join-Path $PSScriptRoot '../Security/Get-LocalAdminAudit/Get-LocalAdminAudit.ps1'

    # The timeout options only exist on Windows, so provide a stand-in elsewhere
    if (-not (Get-Command New-PSSessionOption).Parameters.ContainsKey('OpenTimeout')) {
        function global:New-PSSessionOption {
            [CmdletBinding()] param($OpenTimeout, $MaxConnectionRetryCount)
            [System.Management.Automation.Remoting.PSSessionOption]::new()
        }
    }

    function New-FakeMember {
        param([string]$Name, [string]$Sid, [string]$Class = 'User', [switch]$Local, [switch]$Disabled)
        [PSCustomObject]@{ Name = $Name; Sid = $Sid; Class = $Class; IsLocal = [bool]$Local; IsDisabled = [bool]$Disabled }
    }
    function ConvertTo-RemoteData {
        # Remoting turns objects into text and back, so do the same here at its default depth
        param($Member, [bool]$DomainController)
        $data = [PSCustomObject]@{ IsDomainController = $DomainController; Members = @($Member) }
        [System.Management.Automation.PSSerializer]::Deserialize([System.Management.Automation.PSSerializer]::Serialize($data, 1))
    }
}

Describe 'Get-LocalAdminAudit' {
    BeforeEach {
        $script:report = Join-Path $TestDrive "$([guid]::NewGuid()).html"
        $script:params = @{ ComputerName = 'PC01'; ReportPath = $report }
        Mock Invoke-Item {}
    }

    It 'rates <Name> (<Sid>) as <Expected>' -ForEach @(
        @{ Name = 'PC01\Renamed'; Sid = 'S-1-5-21-1-2-3-500'; Local = $true; Expected = 'Expected' }
        @{ Name = 'LAB\Domain Admins'; Sid = 'S-1-5-21-7-8-9-512'; Class = 'Group'; Expected = 'Expected' }
        @{ Name = 'LAB\Administrator'; Sid = 'S-1-5-21-7-8-9-500'; Expected = 'Review' }
        @{ Name = 'LAB\Enterprise Admins'; Sid = 'S-1-5-21-7-8-9-519'; Class = 'Group'; Expected = 'Review' }
        @{ Name = 'LAB\jsmith'; Sid = 'S-1-5-21-7-8-9-1105'; Expected = 'Review' }
        @{ Name = 'LAB\Helpdesk'; Sid = 'S-1-5-21-7-8-9-1512'; Class = 'Group'; Expected = 'Review' }
        @{ Name = 'PC01\backdoor'; Sid = 'S-1-5-21-1-2-3-1001'; Local = $true; Expected = 'Review' }
        @{ Name = 'LAB\Domain Users'; Sid = 'S-1-5-21-7-8-9-513'; Class = 'Group'; Expected = 'Critical' }
        @{ Name = 'Everyone'; Sid = 'S-1-1-0'; Class = 'Group'; Expected = 'Critical' }
        @{ Name = 'NT AUTHORITY\Authenticated Users'; Sid = 'S-1-5-11'; Class = 'Group'; Expected = 'Critical' }
        @{ Name = $null; Sid = 'S-1-12-1-1-2-3-4'; Expected = 'Review' }
    ) {
        $fake = @{ Name = $Name; Sid = $Sid; Local = [bool]$Local }
        if ($Class) { $fake.Class = $Class }
        $member = New-FakeMember @fake
        Mock Invoke-Command { ConvertTo-RemoteData -Member $member }
        (& $scriptPath @params).Status | Should -Be $Expected
    }

    It 'expects the domain administrator groups on a domain controller' {
        Mock Invoke-Command {
            ConvertTo-RemoteData -DomainController $true -Member @(
                New-FakeMember -Name 'LAB\Administrator' -Sid 'S-1-5-21-7-8-9-500'
                New-FakeMember -Name 'LAB\Domain Admins' -Sid 'S-1-5-21-7-8-9-512' -Class Group
                New-FakeMember -Name 'LAB\Enterprise Admins' -Sid 'S-1-5-21-7-8-9-519' -Class Group
            )
        }
        (& $scriptPath @params).Status | Should -Be 'Expected', 'Expected', 'Expected'
        Get-Content $report -Raw | Should -Match 'Domain controllers have no local accounts'
    }

    It 'shows the SID when an account has been deleted' {
        Mock Invoke-Command { ConvertTo-RemoteData -Member (New-FakeMember -Sid 'S-1-5-21-7-8-9-1199') }
        $r = & $scriptPath @params
        $r.Member | Should -Be 'S-1-5-21-7-8-9-1199'
        $r.Type | Should -Be 'Unknown'
        $r.Reason | Should -BeLike 'Name not found*'
    }

    It 'accepts listed members, but never a very broad group' {
        Mock Invoke-Command {
            ConvertTo-RemoteData -Member @(
                New-FakeMember -Name 'LAB\Server Admins' -Sid 'S-1-5-21-7-8-9-1200' -Class Group
                New-FakeMember -Name 'LAB\Domain Users' -Sid 'S-1-5-21-7-8-9-513' -Class Group
            )
        }
        $r = & $scriptPath @params -ExpectedMember 'LAB\*'
        $r.Member | Should -Be 'LAB\Domain Users', 'LAB\Server Admins'
        $r.Status | Should -Be 'Critical', 'Expected'
    }

    It 'highlights members found on more than one computer' {
        Mock Invoke-Command {
            ConvertTo-RemoteData -Member @(
                New-FakeMember -Name 'LAB\jsmith' -Sid 'S-1-5-21-7-8-9-1105'
                New-FakeMember -Name 'LAB\Domain Admins' -Sid 'S-1-5-21-7-8-9-512' -Class Group
            )
        }
        $null = & $scriptPath -ComputerName PC01, PC02, PC03 -ReportPath $report
        $html = Get-Content $report -Raw
        $html | Should -Match 'LAB\\jsmith</td><td>3</td>'
        $html | Should -Not -Match 'Domain Admins</td><td>3</td>'
    }

    It 'marks an unreachable computer as failed and still checks the others' {
        Mock Invoke-Command { throw 'WinRM cannot connect' } -ParameterFilter { $ComputerName -eq 'OFFLINE01' }
        Mock Invoke-Command { ConvertTo-RemoteData -Member (New-FakeMember -Name 'LAB\jsmith' -Sid 'S-1-5-21-7-8-9-1105') } -ParameterFilter { $ComputerName -eq 'PC01' }
        $r = & $scriptPath -ComputerName PC01, OFFLINE01 -ReportPath $report -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Failed', 'Review'
        $r[0].Reason | Should -BeLike '*WinRM cannot connect*'
    }

    It 'escapes HTML in the report' {
        Mock Invoke-Command { ConvertTo-RemoteData -Member (New-FakeMember -Name '<script>bad</script>' -Sid 'S-1-5-21-7-8-9-1105') }
        $null = & $scriptPath @params
        $html = Get-Content $report -Raw
        $html | Should -Not -Match '<script>'
        $html | Should -Match '&lt;script&gt;'
    }
}
