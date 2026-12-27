# Pester 5 tests. The certificates are real ones made in memory. The stores and
# registry are mocked, so nothing is read from or added to the test machine.

BeforeAll {
    $script:scriptPath = Join-Path $PSScriptRoot '../WindowsServer/Get-CertificateExpiry/Get-CertificateExpiry.ps1'

    # The timeout options only exist on Windows, so provide a stand-in elsewhere
    if (-not (Get-Command New-PSSessionOption).Parameters.ContainsKey('OpenTimeout')) {
        function global:New-PSSessionOption {
            [CmdletBinding()] param($OpenTimeout, $MaxConnectionRetryCount)
            [System.Management.Automation.Remoting.PSSessionOption]::new()
        }
    }

    function New-TestCertificate {
        param([string]$Name = 'web.example.test', [double]$Days = 200)
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            "CN=$Name", $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-400), [DateTimeOffset]::UtcNow.AddDays($Days))
    }

    function New-FakeBinding {
        param([string]$Endpoint, $Certificate)
        $binding = [PSCustomObject]@{ PSChildName = $Endpoint; Hash = $Certificate.GetCertHash() }
        $binding | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($Name) if ($Name -eq 'SslCertHash') { , $this.Hash } } -PassThru
    }
}

Describe 'Get-CertificateExpiry' {
    BeforeEach {
        $script:report = Join-Path $TestDrive "$([guid]::NewGuid()).html"
        $certs = @(New-TestCertificate)
        # By default only the My store exists, and there are no HTTPS bindings
        Mock Test-Path { "$Path" -like '*\My' } -ParameterFilter { "$Path" -like 'Cert:*' -or "$Path" -like 'HKLM:*' }
        Mock Get-ChildItem { $certs } -ParameterFilter { "$Path" -like 'Cert:*' }
        Mock Invoke-Item {}
    }

    It 'rates a certificate with <Days> days left as <Expected>' -ForEach @(
        @{ Days = 200; Expected = 'OK' }
        @{ Days = 45; Expected = 'Warning' }
        @{ Days = 7; Expected = 'Critical' }
        @{ Days = 0.5; Expected = 'Critical' }
        @{ Days = -0.5; Expected = 'Expired' }
        @{ Days = -30; Expected = 'Expired' }
    ) {
        $certs = @(New-TestCertificate -Days $Days)
        $r = & $scriptPath -ReportPath $report
        $r.Status | Should -Be $Expected
        $r.Name | Should -Be 'web.example.test'
        $r.Thumbprint | Should -Be $certs[0].Thumbprint
    }

    It 'lists the most urgent certificates first' {
        $certs = @(
            New-TestCertificate -Name 'ok' -Days 300
            New-TestCertificate -Name 'expired' -Days -5
            New-TestCertificate -Name 'warning' -Days 40
            New-TestCertificate -Name 'critical' -Days 3
        )
        (& $scriptPath -ReportPath $report).Name | Should -Be 'expired', 'critical', 'warning', 'ok'
    }

    It 'shows every HTTPS binding that uses a certificate' {
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like 'HKLM:*' }
        Mock Get-ChildItem { New-FakeBinding -Endpoint '0.0.0.0:443' -Certificate $certs[0] } -ParameterFilter { "$Path" -like '*\SslBindingInfo' }
        Mock Get-ChildItem { New-FakeBinding -Endpoint 'web.example.test:443' -Certificate $certs[0] } -ParameterFilter { "$Path" -like '*\SslSniBindingInfo' }
        (& $scriptPath -ReportPath $report).UsedBy | Should -Be '0.0.0.0:443, web.example.test:443'
    }

    It 'shortens a long list of bindings in the report but not in the output' {
        Mock Test-Path { $true } -ParameterFilter { "$Path" -like '*\SslBindingInfo' }
        Mock Get-ChildItem { 1..10 | ForEach-Object { New-FakeBinding -Endpoint "0.0.0.0:$_" -Certificate $certs[0] } } -ParameterFilter { "$Path" -like '*\SslBindingInfo' }
        ((& $scriptPath -ReportPath $report).UsedBy -split ', ').Count | Should -Be 10
        Get-Content $report -Raw | Should -Match 'and 7 more'
    }

    It 'notes when a newer certificate is installed, and when the old one is still in use' {
        $certs = @((New-TestCertificate -Days -5), (New-TestCertificate -Days 300))
        $r = & $scriptPath -ReportPath $report
        $r[0].Note | Should -Be 'A newer certificate is installed'
        $r[1].Note | Should -BeNullOrEmpty

        Mock Test-Path { $true } -ParameterFilter { "$Path" -like '*\SslBindingInfo' }
        Mock Get-ChildItem { New-FakeBinding -Endpoint '0.0.0.0:443' -Certificate $certs[0] } -ParameterFilter { "$Path" -like '*\SslBindingInfo' }
        (& $scriptPath -ReportPath $report)[0].Note | Should -BeLike '*still in use'
    }

    It 'names servers that have no certificates' {
        $certs = @()
        & $scriptPath -ComputerName localhost -ReportPath $report -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        Get-Content $report -Raw | Should -Match 'No certificates found on: localhost'
    }

    It 'marks an unreachable server as failed and still checks the others' {
        Mock Invoke-Command { throw 'WinRM cannot connect' }
        $r = & $scriptPath -ComputerName 'localhost', 'OFFLINE01' -ReportPath $report -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Failed', 'OK'
        $r[0].Note | Should -BeLike '*WinRM cannot connect*'
    }

    It 'handles data that has been through PowerShell remoting' {
        # Remoting turns objects into text and back, so do the same here at its default depth
        Mock Invoke-Command {
            $data = & $ScriptBlock @ArgumentList
            [System.Management.Automation.PSSerializer]::Deserialize([System.Management.Automation.PSSerializer]::Serialize($data, 1))
        }
        $certs = @((New-TestCertificate -Name 'a' -Days 7), (New-TestCertificate -Name 'b' -Days 300))
        $r = & $scriptPath -ComputerName 'REMOTE01' -ReportPath $report
        $r.Name | Should -Be 'a', 'b'
        $r.Status | Should -Be 'Critical', 'OK'
        $r[0].DaysLeft | Should -Be 6
        [math]::Abs(($r[0].Expires - $certs[0].NotAfter).TotalSeconds) | Should -BeLessThan 1
    }

    It 'escapes HTML in the report' {
        $certs = @(New-TestCertificate -Name '<script>bad</script>')
        $null = & $scriptPath -ReportPath $report
        Get-Content $report -Raw | Should -Not -Match '<script>'
        Get-Content $report -Raw | Should -Match '&lt;script&gt;'
    }

    It 'opens the report only with -Show' {
        $null = & $scriptPath -ReportPath $report
        Should -Invoke Invoke-Item -Times 0 -Exactly
        $null = & $scriptPath -ReportPath $report -Show
        Should -Invoke Invoke-Item -Times 1 -Exactly
    }

    It 'rejects a critical threshold above the warning threshold' {
        { & $scriptPath -ReportPath $report -WarningDays 10 -CriticalDays 30 } | Should -Throw '*must be lower*'
    }
}
