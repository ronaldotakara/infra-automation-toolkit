<#
.SYNOPSIS
    Lists enabled users with no logon for N days.
.DESCRIPTION
    Includes accounts that never logged on. LastLogonDate replicates
    between domain controllers with a delay that can reach roughly
    14 days; keep that margin in mind before disabling accounts.
.EXAMPLE
    .\Get-InactiveUsers.ps1 -DaysInactive 45
#>
param(
    [int]$DaysInactive = 30,
    [string]$SearchBase,
    [string]$OutputPath = ".\inactive-users.csv"
)

Import-Module ActiveDirectory

$cutoff = (Get-Date).AddDays(-$DaysInactive)

$params = @{
    Filter     = { Enabled -eq $true }
    Properties = "DisplayName", "LastLogonDate"
}
if ($SearchBase) { $params.SearchBase = $SearchBase }

$users = Get-ADUser @params | ForEach-Object {
    if (-not $_.LastLogonDate -or $_.LastLogonDate -lt $cutoff) {
        [PSCustomObject]@{
            SamAccountName = $_.SamAccountName
            DisplayName    = $_.DisplayName
            LastLogon      = $_.LastLogonDate
            NeverLoggedOn  = -not $_.LastLogonDate
            DaysInactive   = if ($_.LastLogonDate) {
                [math]::Floor(((Get-Date) - $_.LastLogonDate).TotalDays)
            } else { $null }
        }
    }
}

$users | Sort-Object LastLogon |
    Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($users.Count) enabled users inactive for over $DaysInactive days (or never logged on). Report: $OutputPath"
