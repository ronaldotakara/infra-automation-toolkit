<#
.SYNOPSIS
    Lists enabled users whose password expires within the next N days.
.DESCRIPTION
    Note: this is password expiry, not account expiry
    (AccountExpirationDate is a different attribute).
.EXAMPLE
    .\Get-PasswordExpiryReport.ps1 -DaysAhead 14
#>
param(
    [int]$DaysAhead = 14,
    [string]$OutputPath = ".\password-expiry-report.csv"
)

Import-Module ActiveDirectory

$now = Get-Date
$limit = $now.AddDays($DaysAhead)

$users = Get-ADUser -Filter { Enabled -eq $true -and PasswordNeverExpires -eq $false } `
    -Properties DisplayName, "msDS-UserPasswordExpiryTimeComputed" |
    ForEach-Object {
        $expiry = [DateTime]::FromFileTime($_."msDS-UserPasswordExpiryTimeComputed")
        if ($expiry -le $limit) {
            [PSCustomObject]@{
                SamAccountName = $_.SamAccountName
                DisplayName    = $_.DisplayName
                ExpiryDate     = $expiry
                DaysRemaining  = [math]::Floor(($expiry - $now).TotalDays)
            }
        }
    }

$users | Sort-Object ExpiryDate |
    Export-Csv $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "$($users.Count) passwords expire within $DaysAhead days. Report: $OutputPath"
