<#
.SYNOPSIS
    Copies direct group membership from a model user to another user.
.DESCRIPTION
    Simulation by default; use -Apply to execute. The primary group
    (usually Domain Users) is not part of MemberOf and is not copied.
.EXAMPLE
    .\Copy-UserGroupMembership.ps1 -SourceUser model.user -DestinationUser new.user
    .\Copy-UserGroupMembership.ps1 -SourceUser model.user -DestinationUser new.user -Apply
#>
param(
    [Parameter(Mandatory)]
    [string]$SourceUser,
    [Parameter(Mandatory)]
    [string]$DestinationUser,
    [switch]$Apply
)

Import-Module ActiveDirectory

$source = Get-ADUser -Identity $SourceUser -Properties MemberOf -ErrorAction Stop
$destination = Get-ADUser -Identity $DestinationUser -Properties MemberOf -ErrorAction Stop

$toAdd = $source.MemberOf | Where-Object { $_ -notin $destination.MemberOf }

Write-Host "Groups to add to $DestinationUser : $($toAdd.Count)"
$toAdd | ForEach-Object { (Get-ADGroup $_).SamAccountName }

if ($Apply) {
    foreach ($group in $toAdd) {
        Add-ADGroupMember -Identity $group -Members $DestinationUser
    }
    Write-Host "Done."
} else {
    Write-Host "Simulation. Use -Apply to execute."
}
