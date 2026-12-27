# Pester 5 tests. Active Directory is fully mocked, so no domain is needed.

BeforeAll {
    $script:scriptPath = Join-Path $PSScriptRoot '../ActiveDirectory/Find-StaleADAccount/Find-StaleADAccount.ps1'
    Import-Module (Join-Path $PSScriptRoot 'Stubs/ActiveDirectory/ActiveDirectory.psm1') -Force

    # Builds a fake AD account that is stale unless told otherwise
    function New-FakeAccount {
        param(
            [string]$Sam,
            [string]$Class = 'user',
            $LastLogon = (Get-Date).AddDays(-200),
            $PasswordSet = (Get-Date).AddDays(-200),
            $Created = (Get-Date).AddDays(-900),
            [string]$Rid = '1105',
            $AdminCount = $null,
            $Spn = @(),
            [int]$PrimaryGroup = 513,
            [string]$DN = "CN=$Sam,OU=Staff,DC=lab,DC=local"
        )
        [PSCustomObject]@{
            SamAccountName = $Sam; Name = $Sam.TrimEnd('$'); ObjectClass = $Class
            LastLogonDate = $LastLogon; PasswordLastSet = $PasswordSet; whenCreated = $Created
            SID = "S-1-5-21-1-2-3-$Rid"; adminCount = $AdminCount; ServicePrincipalNames = $Spn
            PrimaryGroupID = $PrimaryGroup; Description = 'Original'; DistinguishedName = $DN
            ObjectGUID = [guid]::NewGuid()
        }
    }
}

Describe 'Find-StaleADAccount' {
    BeforeEach {
        $script:report = Join-Path $TestDrive "$([guid]::NewGuid()).csv"
        Mock Import-Module {}
        Mock Get-ADUser { New-FakeAccount -Sam 'stale.user' }
        Mock Get-ADComputer {}
        Mock Get-ADOrganizationalUnit { 'ok' }
        Mock Disable-ADAccount {}
        Mock Set-ADObject {}
        Mock Move-ADObject {}
    }

    Context 'Finding accounts' {
        It 'reports a stale user and changes nothing by default' {
            $r = & $scriptPath -ReportPath $report
            $r.SamAccountName | Should -Be 'stale.user'
            $r.Action | Should -Be 'Reported'
            (Import-Csv $report).SamAccountName | Should -Be 'stale.user'
            Should -Invoke Disable-ADAccount -Times 0 -Exactly
        }

        It 'ignores accounts with a recent logon, password change, or creation date' {
            Mock Get-ADUser {
                New-FakeAccount -Sam 'logon' -LastLogon (Get-Date).AddDays(-5)
                New-FakeAccount -Sam 'password' -PasswordSet (Get-Date).AddDays(-5)
                New-FakeAccount -Sam 'new' -LastLogon $null -PasswordSet $null -Created (Get-Date).AddDays(-5)
            }
            & $scriptPath -ReportPath $report -WarningAction SilentlyContinue | Should -BeNullOrEmpty
            Test-Path $report | Should -BeFalse
        }

        It 'reports old accounts that never logged on' {
            Mock Get-ADUser { New-FakeAccount -Sam 'never' -LastLogon $null -PasswordSet $null }
            (& $scriptPath -ReportPath $report).DaysInactive | Should -Be 'Never logged on'
        }

        It 'honors account and OU exclusions' {
            Mock Get-ADUser {
                New-FakeAccount -Sam 'svc-app'
                New-FakeAccount -Sam 'exec' -DN 'CN=exec,OU=VIP,DC=lab,DC=local'
                New-FakeAccount -Sam 'keep'
            }
            $r = & $scriptPath -ReportPath $report -ExcludeAccount 'svc-*' -ExcludeOU 'ou=vip,dc=lab,dc=local'
            $r.SamAccountName | Should -Be 'keep'
        }

        It 'reads the parent OU correctly when the name contains a comma' {
            Mock Get-ADUser { New-FakeAccount -Sam 'jdoe' -DN 'CN=Doe\, Jane,OU=Staff,DC=lab,DC=local' }
            (& $scriptPath -ReportPath $report).OriginalOU | Should -Be 'OU=Staff,DC=lab,DC=local'
        }

        It 'leaves out managed service accounts' {
            Mock Get-ADComputer { New-FakeAccount -Sam 'gmsa$' -Class 'msDS-GroupManagedServiceAccount' }
            & $scriptPath -ReportPath $report -AccountType Computer -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        }
    }

    Context 'Protected accounts' {
        It 'never disables sensitive accounts' {
            Mock Get-ADUser {
                New-FakeAccount -Sam 'renamed-admin' -Rid '500'
                New-FakeAccount -Sam 'priv' -AdminCount 1
                New-FakeAccount -Sam 'sqlsvc' -Spn 'MSSQLSvc/sql01'
            }
            Mock Get-ADComputer {
                New-FakeAccount -Sam 'DC01$' -Class computer -PrimaryGroup 516
                New-FakeAccount -Sam 'AZUREADSSOACC$' -Class computer -PrimaryGroup 515
                New-FakeAccount -Sam 'CLU01$' -Class computer -PrimaryGroup 515 -Spn 'HOST/CLU01', 'MSClusterVirtualServer/CLU01'
            }
            $r = & $scriptPath -ReportPath $report -Disable -Confirm:$false
            $r.Count | Should -Be 6
            $r.Action | Should -Be (@('Skipped (protected)') * 6)
            Should -Invoke Disable-ADAccount -Times 0 -Exactly
        }

        It 'does not protect an ordinary computer because of its normal SPNs' {
            Mock Get-ADComputer { New-FakeAccount -Sam 'PC01$' -Class computer -PrimaryGroup 515 -Spn 'HOST/PC01' }
            (& $scriptPath -ReportPath $report -AccountType Computer).Protected | Should -BeNullOrEmpty
        }
    }

    Context 'Disabling accounts' {
        It 'changes nothing with -WhatIf but still writes the report' {
            $r = & $scriptPath -ReportPath $report -Disable -TargetOU 'OU=Disabled,DC=lab,DC=local' -WhatIf
            $r.Action | Should -Be 'WhatIf: would disable'
            Test-Path $report | Should -BeTrue
            Should -Invoke Disable-ADAccount -Times 0 -Exactly
            Should -Invoke Set-ADObject -Times 0 -Exactly
            Should -Invoke Move-ADObject -Times 0 -Exactly
        }

        It 'disables, stamps the description, and moves' {
            $r = & $scriptPath -ReportPath $report -Disable -TargetOU 'OU=Disabled,DC=lab,DC=local' -Confirm:$false
            $r.Action | Should -Be 'Disabled, Moved'
            Should -Invoke Disable-ADAccount -Times 1 -Exactly
            Should -Invoke Set-ADObject -Times 1 -Exactly -ParameterFilter { $Description -like '`[Disabled *`] Original' }
            Should -Invoke Move-ADObject -Times 1 -Exactly
            (Import-Csv $report).Action | Should -Be 'Disabled, Moved'
        }

        It 'changes nothing when the count is over MaxDisable' {
            Mock Get-ADUser { 1..3 | ForEach-Object { New-FakeAccount -Sam "u$_" } }
            { & $scriptPath -ReportPath $report -Disable -MaxDisable 2 -Confirm:$false } | Should -Throw '*over the limit*'
            Should -Invoke Disable-ADAccount -Times 0 -Exactly
            Test-Path $report | Should -BeTrue
        }

        It 'stops before any change when TargetOU is invalid' {
            Mock Get-ADOrganizationalUnit { throw 'not found' }
            { & $scriptPath -ReportPath $report -Disable -TargetOU 'OU=Typo' -Confirm:$false } | Should -Throw '*No accounts were changed*'
            Should -Invoke Disable-ADAccount -Times 0 -Exactly
        }

        It 'records a failed move and continues with the next account' {
            Mock Get-ADUser { 1..2 | ForEach-Object { New-FakeAccount -Sam "u$_" } }
            Mock Move-ADObject { throw 'access denied' }
            $r = & $scriptPath -ReportPath $report -Disable -TargetOU 'OU=Disabled,DC=lab,DC=local' -Confirm:$false -WarningAction SilentlyContinue
            $r.Action | Should -Be (@('Disabled, Error: access denied') * 2)
        }
    }
}
