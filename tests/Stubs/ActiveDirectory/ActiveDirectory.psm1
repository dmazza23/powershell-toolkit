# Empty stand-ins for the AD cmdlets, so the tests run without RSAT or a domain.
# The tests replace each one with a Pester mock.

function Get-ADUser { [CmdletBinding()] param($Filter, $Properties, $SearchBase, $Server, $Credential) }
function Get-ADComputer { [CmdletBinding()] param($Filter, $Properties, $SearchBase, $Server, $Credential) }
function Get-ADOrganizationalUnit { [CmdletBinding()] param($Identity, $Server, $Credential) }
function Disable-ADAccount { [CmdletBinding(SupportsShouldProcess)] param($Identity, $Server, $Credential) }
function Set-ADObject { [CmdletBinding(SupportsShouldProcess)] param($Identity, $Description, $Server, $Credential) }
function Move-ADObject { [CmdletBinding(SupportsShouldProcess)] param($Identity, $TargetPath, $Server, $Credential) }
