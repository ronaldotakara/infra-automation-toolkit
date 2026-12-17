<#
.SYNOPSIS
    Checks whether computers are online and who is logged on.
.DESCRIPTION
    Uses CIM (Get-CimInstance), supported on PowerShell 7+.
    ICMP may be blocked on machines that are up: "Offline" means
    "did not answer ping", not proof the machine is off.
.EXAMPLE
    Get-Content .\computers.txt | .\Get-ComputerAvailability.ps1
#>
param(
    [Parameter(Mandatory, ValueFromPipeline)]
    [string[]]$ComputerName
)

process {
    foreach ($computer in $ComputerName) {
        $result = [PSCustomObject]@{
            ComputerName = $computer
            Status       = "Offline"
            LogonUser    = $null
        }

        if (Test-Connection -ComputerName $computer -Count 1 -Quiet -ErrorAction SilentlyContinue) {
            $result.Status = "Online"
            try {
                $system = Get-CimInstance Win32_ComputerSystem `
                    -ComputerName $computer -ErrorAction Stop
                $result.LogonUser = $system.UserName
            } catch {
                $result.Status = "Online (CIM unavailable)"
            }
        }

        $result
    }
}
