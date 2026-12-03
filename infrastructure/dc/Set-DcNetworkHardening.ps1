<#
.SYNOPSIS
    Stops the domain controller from publishing its temporary NAT address in DNS.

.DESCRIPTION
    Run ON DC01 (elevated). Idempotent; supports -WhatIf.

    PROBLEM: DC01 has two NICs. CorpNet (10.10.10.10) is the only address
    clients can reach. The NAT NIC is connected only for updates, and when it is,
    DHCP gives it a 10.0.2.x address. By default Windows registers EVERY NIC's
    address in DNS, and Netlogon publishes the DC's addresses as the domain name
    record (corp.test A). Clients would then get the unreachable NAT address
    some of the time, causing intermittent logon, Group Policy, and SYSVOL
    failures that are hard to reproduce.

    FIX:
      1. Turn off DNS registration on every adapter except the CorpNet one.
      2. Remove any existing A records for DC01 or corp.test that point
         outside the CorpNet subnet.

    The NAT adapter keeps its DHCP-provided DNS server, so Windows Update still
    works while NAT is connected.

.EXAMPLE
    .\Set-DcNetworkHardening.ps1 -WhatIf
    .\Set-DcNetworkHardening.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$LabInterfaceAlias = 'CorpNet',
    [string]$LabSubnetPrefix   = '10.10.10.',
    [string]$ZoneName          = 'corp.test'
)
$ErrorActionPreference = 'Stop'

# 1. DNS registration only on the lab interface
Get-DnsClient | Where-Object {
    $_.InterfaceAlias -ne $LabInterfaceAlias -and
    $_.InterfaceAlias -notlike 'Loopback*' -and
    $_.RegisterThisConnectionsAddress
} | ForEach-Object {
    if ($PSCmdlet.ShouldProcess($_.InterfaceAlias, 'Disable DNS registration')) {
        Set-DnsClient -InterfaceAlias $_.InterfaceAlias -RegisterThisConnectionsAddress $false
        "[done] DNS registration disabled on '$($_.InterfaceAlias)'."
    }
}

# 2. Remove stale records that point outside the lab subnet
foreach ($name in '@', $env:COMPUTERNAME) {
    Get-DnsServerResourceRecord -ZoneName $ZoneName -Name $name -RRType A -ErrorAction SilentlyContinue |
        Where-Object { -not $_.RecordData.IPv4Address.IPAddressToString.StartsWith($LabSubnetPrefix) } |
        ForEach-Object {
            $ip = $_.RecordData.IPv4Address.IPAddressToString
            if ($PSCmdlet.ShouldProcess("$name.$ZoneName -> $ip", 'Remove stale A record')) {
                $_ | Remove-DnsServerResourceRecord -ZoneName $ZoneName -Force
                "[done] Removed stale record $name -> $ip."
            }
        }
}

# Verification output (always runs)
Get-DnsClient | Where-Object { $_.InterfaceAlias -notlike 'Loopback*' } |
    ForEach-Object { "[state] $($_.InterfaceAlias): RegisterThisConnectionsAddress=$($_.RegisterThisConnectionsAddress)" }
Get-DnsServerResourceRecord -ZoneName $ZoneName -Name '@' -RRType A |
    ForEach-Object { "[state] $ZoneName A $($_.RecordData.IPv4Address)" }
