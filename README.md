# PowerShell Toolkit

PowerShell scripts for common Windows administration work in corporate environments.

## Scripts

| Script | Area | What it does |
| --- | --- | --- |
| [Find-StaleADAccount](ActiveDirectory/Find-StaleADAccount/) | Active Directory | Reports inactive users and computers, with an optional disable-and-move step |
| [Get-LocalAdminAudit](Security/Get-LocalAdminAudit/) | Security | Lists who has local administrator rights, flags risky entries, and creates an HTML report |
| [Get-CertificateExpiry](WindowsServer/Get-CertificateExpiry/) | Windows Server | Finds expired and soon-to-expire certificates, shows which HTTPS bindings use them, and creates an HTML report |
| [Get-ServerHealth](WindowsServer/Get-ServerHealth/) | Windows Server | Checks disk, memory, uptime, services, and pending reboots, and creates an HTML report |
| [Get-VSphereHygiene](VMware/Get-VSphereHygiene/) | VMware | Finds old snapshots, full datastores, VMware Tools problems, and oversized VMs, and creates an HTML report |

## Conventions

- **Safe by default.** Scripts report first. Changes need an explicit switch and support `-WhatIf` and `-Confirm`.
- **Documented.** Every script has built-in help: `Get-Help .\ScriptName.ps1 -Full`
- **Tested.** PSScriptAnalyzer and Pester run on every push. The server and security scripts also run on a real Windows machine under Windows PowerShell 5.1, and the VMware script runs with the real PowerCLI against a vCenter simulator.

## Layout

```text
powershell-toolkit/
|-- .github/workflows/ci.yml        Lint and test on every push
|-- ActiveDirectory/
|   `-- Find-StaleADAccount/
|       |-- Find-StaleADAccount.ps1
|       `-- README.md
|-- Security/
|   `-- Get-LocalAdminAudit/
|       |-- Get-LocalAdminAudit.ps1
|       |-- README.md
|       `-- sample-report.png
|-- VMware/
|   `-- Get-VSphereHygiene/
|       |-- Get-VSphereHygiene.ps1
|       |-- README.md
|       `-- sample-report.png
|-- WindowsServer/
|   |-- Get-CertificateExpiry/
|   |   |-- Get-CertificateExpiry.ps1
|   |   |-- README.md
|   |   `-- sample-report.png
|   `-- Get-ServerHealth/
|       |-- Get-ServerHealth.ps1
|       |-- README.md
|       `-- sample-report.png
|-- tests/
|   |-- Find-StaleADAccount.Tests.ps1
|   |-- Get-CertificateExpiry.Tests.ps1
|   |-- Get-LocalAdminAudit.Tests.ps1
|   |-- Get-ServerHealth.Tests.ps1
|   |-- Get-VSphereHygiene.Tests.ps1
|   `-- Stubs/                      Stand-in AD and PowerCLI modules for the tests
|-- PSScriptAnalyzerSettings.psd1
`-- README.md
```

## Running the tests

```powershell
Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -Force -SkipPublisherCheck
Install-Module PSScriptAnalyzer -Scope CurrentUser

Invoke-Pester -Path .\tests
Invoke-ScriptAnalyzer -Path .\ActiveDirectory -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
Invoke-ScriptAnalyzer -Path .\Security -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
Invoke-ScriptAnalyzer -Path .\VMware -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
Invoke-ScriptAnalyzer -Path .\WindowsServer -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
```

## Disclaimer

Test in a lab before using these in production.
