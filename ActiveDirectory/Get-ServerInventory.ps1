<#
.SYNOPSIS
    Lists enabled servers in an OU with OS and last logon.
.DESCRIPTION
    Pairs well with Windows\Get-ComputerAvailability.ps1: generate
    the inventory here, then check who is online and logged on.
.EXAMPLE
    .\Get-ServerInventory.ps1 -SearchBase "OU=Servers,DC=contoso,DC=com"
#>
param(
    [Parameter(Mandatory)]
    [string]$SearchBase,
    [string]$OutputPath = ".\server-list.csv"
)

Import-Module ActiveDirectory

$servers = Get-ADComputer -Filter { Enabled -eq $true } `
    -SearchBase $SearchBase `
    -Properties OperatingSystem, LastLogonDate |
    ForEach-Object {
        [PSCustomObject]@{
            Name            = $_.Name
            OperatingSystem = $_.OperatingSystem
            LastLogon       = $_.LastLogonDate
        }
    } | Sort-Object Name

$servers | Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($servers.Count) enabled servers in the OU. Report: $OutputPath"
