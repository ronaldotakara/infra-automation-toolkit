<#
.SYNOPSIS
    Lists computer accounts with no logon for N days.
.DESCRIPTION
    Includes machines that never logged on. LastLogonDate replicates
    with a delay that can reach roughly 14 days.
.EXAMPLE
    .\Get-InactiveComputers.ps1 -DaysInactive 45
#>
param(
    [int]$DaysInactive = 45,
    [string]$SearchBase,
    [string]$OutputPath = ".\inactive-computers.csv"
)

Import-Module ActiveDirectory

$cutoff = (Get-Date).AddDays(-$DaysInactive)

$params = @{
    Filter     = "*"
    Properties = "Enabled", "OperatingSystem", "LastLogonDate"
}
if ($SearchBase) { $params.SearchBase = $SearchBase }

$computers = Get-ADComputer @params | ForEach-Object {
    if (-not $_.LastLogonDate -or $_.LastLogonDate -lt $cutoff) {
        [PSCustomObject]@{
            Name            = $_.Name
            Enabled         = $_.Enabled
            OperatingSystem = $_.OperatingSystem
            LastLogon       = $_.LastLogonDate
            NeverLoggedOn   = -not $_.LastLogonDate
        }
    }
}

$computers | Sort-Object LastLogon |
    Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($computers.Count) computers inactive for over $DaysInactive days (or never logged on). Report: $OutputPath"
