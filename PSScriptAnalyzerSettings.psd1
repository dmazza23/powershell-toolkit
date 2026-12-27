@{
    # Also check that scripts parse on both Windows PowerShell 5.1 and PowerShell 7
    Rules = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.0')
        }
    }
}
