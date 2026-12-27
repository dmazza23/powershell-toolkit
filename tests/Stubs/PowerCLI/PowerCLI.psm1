# Empty stand-ins for the PowerCLI cmdlets, so the tests run without PowerCLI or a vCenter.
# The tests replace each one with a Pester mock.

function Connect-VIServer { [CmdletBinding()] param($Server, $Credential, [switch]$NotDefault) }
function Disconnect-VIServer { [CmdletBinding(SupportsShouldProcess)] param($Server) }
function Set-PowerCLIConfiguration { [CmdletBinding(SupportsShouldProcess)] param($InvalidCertificateAction, $Scope) }
function Get-VM { [CmdletBinding()] param($Server) }
function Get-View { [CmdletBinding()] param($ViewType, $Property, $Server) }
function Get-Datastore { [CmdletBinding()] param($Server) }
function Get-Snapshot { [CmdletBinding()] param($VM, $Server) }
function Get-Stat { [CmdletBinding()] param($Entity, $Stat, $Start, $IntervalMins, $Server) }
