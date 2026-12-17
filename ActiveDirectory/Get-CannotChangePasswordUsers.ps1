<#
.SYNOPSIS
    Lists users who cannot change their own password.
.EXAMPLE
    .\Get-CannotChangePasswordUsers.ps1
#>
param(
    [string]$SearchBase,
    [string]$OutputPath = ".\cannot-change-password-users.csv"
)

Import-Module ActiveDirectory

$params = @{
    Filter     = { CannotChangePassword -eq $true }
    Properties = "DisplayName", "Enabled", "Description", "LastLogonDate"
}
if ($SearchBase) { $params.SearchBase = $SearchBase }

$users = Get-ADUser @params | ForEach-Object {
    [PSCustomObject]@{
        SamAccountName = $_.SamAccountName
        DisplayName    = $_.DisplayName
        Enabled        = $_.Enabled
        Description    = $_.Description
        LastLogon      = $_.LastLogonDate
    }
}

$users | Sort-Object SamAccountName |
    Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($users.Count) users with CannotChangePassword enabled. Report: $OutputPath"
