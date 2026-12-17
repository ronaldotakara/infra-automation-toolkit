<#
.SYNOPSIS
    Disables PasswordNeverExpires for users in a scope.
.DESCRIPTION
    Simulation by default. Always writes a report of affected users
    first; changes are only applied with -Apply.
.EXAMPLE
    .\Disable-PasswordNeverExpires.ps1 -SearchBase "OU=Users,DC=contoso,DC=com"
    .\Disable-PasswordNeverExpires.ps1 -SearchBase "OU=Users,DC=contoso,DC=com" -Apply
#>
param(
    [Parameter(Mandatory)]
    [string]$SearchBase,
    [string]$ReportPath = ".\password-never-expires-report.csv",
    [switch]$Apply
)

Import-Module ActiveDirectory

$users = Get-ADUser -Filter { PasswordNeverExpires -eq $true } `
    -SearchBase $SearchBase -Properties DisplayName

$users | Select-Object SamAccountName, DisplayName, DistinguishedName |
    Export-Csv $ReportPath -NoTypeInformation -Encoding UTF8

if ($Apply) {
    $users | Set-ADUser -PasswordNeverExpires:$false
    Write-Host "$($users.Count) users updated. Report: $ReportPath"
} else {
    Write-Host "Simulation: $($users.Count) users would be updated. Use -Apply to execute. Report: $ReportPath"
}
