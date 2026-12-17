<#
.SYNOPSIS
    Lists users with PasswordNeverExpires enabled.
.DESCRIPTION
    Report-first identity governance: service accounts usually have a
    description explaining their purpose. Accounts with eternal
    passwords and no description are the audit finding.
.EXAMPLE
    .\Get-PasswordNeverExpiresUsers.ps1 -SearchBase "OU=Users,DC=contoso,DC=com"
#>
param(
    [string]$SearchBase,
    [string]$OutputPath = ".\password-never-expires-users.csv"
)

Import-Module ActiveDirectory

$params = @{
    Filter     = { PasswordNeverExpires -eq $true }
    Properties = "DisplayName", "Enabled", "LastLogonDate", "Description"
}
if ($SearchBase) { $params.SearchBase = $SearchBase }

$users = Get-ADUser @params | ForEach-Object {
    [PSCustomObject]@{
        SamAccountName = $_.SamAccountName
        DisplayName    = $_.DisplayName
        Enabled        = $_.Enabled
        LastLogon      = $_.LastLogonDate
        Description    = $_.Description
    }
}

$users | Sort-Object SamAccountName |
    Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($users.Count) users with PasswordNeverExpires enabled. Report: $OutputPath"
