<#
.SYNOPSIS
    Lists group members alphabetically.
.DESCRIPTION
    Use -Recursive for access audits, so indirect members through
    nested groups are not missed.
.EXAMPLE
    .\Get-GroupMembers.ps1 -GroupName "Remote Access" -Recursive
#>
param(
    [Parameter(Mandatory)]
    [string]$GroupName,
    [switch]$Recursive,
    [string]$OutputPath = ".\group-members.csv"
)

Import-Module ActiveDirectory

$members = Get-ADGroupMember -Identity $GroupName -Recursive:$Recursive |
    Select-Object Name, SamAccountName, ObjectClass |
    Sort-Object Name

$members | Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($members.Count) members in $GroupName (recursive: $Recursive). Report: $OutputPath"
