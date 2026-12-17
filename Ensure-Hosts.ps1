<#
.SYNOPSIS
    Ensures specific IP to Hostname mappings exist in the Windows hosts file.

.DESCRIPTION
    Reads the %windir%\system32\drivers\etc\hosts file. If the specified hostname
    is found, its IP address is updated if it differs. If not found, a new entry
    is appended. Entries with Ensure = Absent are removed. Before the first change of a
    run, the file is copied to hosts.windsc.bak next to it.

.PARAMETER Config
    A hashtable or custom object containing a 'Hosts' array.
    Expected structure of an item:
    {
        "IPAddress": "127.0.0.1",
        "HostName": "site1.local"
    }

.PARAMETER HostsFilePath
    Path of the hosts file to manage. Defaults to the system hosts file.
    Mainly useful for testing against a copy.

    Supports -WhatIf.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [object]$Config,

    [Parameter(Mandatory = $false)]
    [string]$HostsFilePath = "$env:windir\System32\drivers\etc\hosts"
)

$hostsFilePath = $HostsFilePath

. (Join-Path $PSScriptRoot 'WinDSC.Common.ps1')

# We must run elevated to write to the hosts file
if (-not (Test-Path $hostsFilePath)) {
    $result = New-WinDSCResult -Resource 'HostsFile' -Name $hostsFilePath
    Add-WinDSCFailure -Result $result -Message "Hosts file not found at $hostsFilePath"
    Complete-WinDSCResult -Result $result
    return
}

# @() keeps this an array. Assigning the result of an if/else unrolled a one-entry
# list into a single PSCustomObject, which has no .Count in Windows PowerShell 5.1,
# so a Hosts list with exactly one entry was silently ignored.
$hostsArray = @($Config.Hosts | Where-Object { $null -ne $_ })

# The hosts file is copied once per run, before the first change (review V11).
$backupPath = "$hostsFilePath.windsc.bak"
$backedUp = $false

if ($hostsArray.Count -gt 0) {
    foreach ($hostConfig in $hostsArray) {
        $hostname = $hostConfig.HostName
        $ip = $hostConfig.IpAddress
        $ensure = if ($hostConfig.Ensure) { $hostConfig.Ensure } else { "Present" }
        $result = New-WinDSCResult -Resource 'HostsEntry' -Name ([string]$hostname)

        if (-not $hostname) {
            Add-WinDSCFailure -Result $result -Message "Invalid host entry found. HostName missing. Skipping."
            Complete-WinDSCResult -Result $result
            continue
        }

        # A name with a space or '#' would add other names to the line, or comment out
        # the rest of it (review V11).
        if (-not (Test-WinDSCHostName -Name $hostname)) {
            Add-WinDSCFailure -Result $result -Message "Host entry '$hostname' is not a valid host name (letters, digits, '-', '_' and '.'). Skipping."
            Complete-WinDSCResult -Result $result
            continue
        }

        # Present entries need a valid IP. Without this check, an entry whose IP was
        # missing rewrote an existing hosts line with no IP at all, corrupting it.
        if ($ensure -ne "Absent") {
            $parsedIp = $null
            if (-not $ip -or -not [System.Net.IPAddress]::TryParse($ip, [ref]$parsedIp)) {
                Add-WinDSCFailure -Result $result -Message "Host entry '$hostname' has a missing or invalid IpAddress ('$ip'). Skipping."
                Complete-WinDSCResult -Result $result
                continue
            }
        }

        # Read the current contents of the hosts file
        $hostsContent = Get-Content -Path $hostsFilePath
        $matchFound = $false
        $contentModified = $false
        $newContent = @()
        # A line that already maps the name to the configured IP: other lines that map it
        # elsewhere just lose the name. Otherwise the first such line gets a new line.
        $alreadyMapped = $false
        foreach ($line in $hostsContent) {
            $active = ($line -split '#', 2)[0]
            $fields = @($active -split '\s+' | Where-Object { $_ -ne '' })
            if ($fields.Count -ge 2 -and $fields[0] -eq $ip -and @($fields[1..($fields.Count - 1)]) -contains $hostname) { $alreadyMapped = $true }
        }
        $newLineAdded = $false

        foreach ($line in $hostsContent) {
            $actualLine = $line
            $commentIndex = $line.IndexOf('#')
            if ($commentIndex -ge 0) {
                $actualLine = $line.Substring(0, $commentIndex)
            }
            
            $parts = $actualLine -split '\s+' | Where-Object { $_ -ne '' }
            $lineKept = $true

            if ($parts.Count -ge 2) {
                $lineIp = $parts[0]
                $lineHostNames = $parts[1..($parts.Count - 1)]
                
                if ($lineHostNames -contains $hostname) {
                    $matchFound = $true
                    
                    if ($ensure -eq "Absent") {
                        $changeDescription = "Remove $hostname"
                        $keptHostNames = $lineHostNames | Where-Object { $_ -ne $hostname }
                        if ($keptHostNames.Count -eq 0) {
                            $lineKept = $false
                        } else {
                            $replacementLine = "$lineIp"
                            foreach ($name in $keptHostNames) {
                                $replacementLine += "`t$name"
                            }
                            if ($commentIndex -ge 0) {
                                 $replacementLine += "`t" + $line.Substring($commentIndex)
                            }
                            $newContent += $replacementLine
                            $lineKept = $false
                        }
                        $contentModified = $true
                    } elseif ($lineIp -ne $ip) {
                        # Only this name moves: the other names on the line keep their IP.
                        $changeDescription = "Change the IP address of $hostname from $lineIp to $ip"
                        $keptHostNames = @($lineHostNames | Where-Object { $_ -ne $hostname })
                        if ($keptHostNames.Count -gt 0) {
                            $replacementLine = "$lineIp"
                            foreach ($name in $keptHostNames) {
                                $replacementLine += "`t$name"
                            }
                            if ($commentIndex -ge 0) {
                                $replacementLine += "`t" + $line.Substring($commentIndex)
                            }
                            $newContent += $replacementLine
                        }
                        if (-not $alreadyMapped -and -not $newLineAdded) {
                            $newContent += "$ip`t$hostname"
                            $newLineAdded = $true
                        }
                        $lineKept = $false
                        $contentModified = $true
                    }
                }
            }
            
            if ($lineKept) {
                $newContent += $line
            }
        }

        if (-not $matchFound -and $ensure -eq "Present") {
            $changeDescription = "Add $ip $hostname"
            $newContent += "$ip`t$hostname"
            $contentModified = $true
        }

        if ($contentModified) {
            if ($PSCmdlet.ShouldProcess($hostsFilePath, $changeDescription)) {
                try {
                    if (-not $backedUp) {
                        Copy-Item -LiteralPath $hostsFilePath -Destination $backupPath -Force -ErrorAction Stop
                        $backedUp = $true
                        Write-Verbose "Copied the hosts file to $backupPath"
                    }
                    $newContent | Set-Content -Path $hostsFilePath -Force -ErrorAction Stop
                    Add-WinDSCChange -Result $result -Description $changeDescription
                } catch {
                    Add-WinDSCFailure -Result $result -Message "Failed to update the hosts file for $hostname. Ensure the script is running as Administrator. Error: $_"
                }
            } else {
                Add-WinDSCChange -Result $result -Description $changeDescription
            }
        } else {
            Write-Verbose "Host entry for $hostname is already in the desired state."
        }

        Complete-WinDSCResult -Result $result
    }
}
