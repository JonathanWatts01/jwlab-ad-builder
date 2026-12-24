<#
.SYNOPSIS
    Turns a fresh Windows Server into the JWLab domain controller.

.DESCRIPTION
    Run on the new server as the local Administrator. Run it, let the server restart,
    sign in again and run it again. Each run does the next stage:

      Stage 1  Static IP, DNS pointing to itself, rename the computer   -> restart
      Stage 2  Install AD DS and create the new forest (with DNS)       -> restart (automatic)
      Stage 3  Nothing left to do; reports that the server is a DC

    Download the repo BEFORE running stage 1: once DNS points to this server,
    internet name resolution stops working until the forest exists.

    The DSRM (Directory Services Restore Mode) password is asked for at run time
    and is never stored. Save it in your password vault.

.EXAMPLE
    .\scripts\01-Build-DC.ps1 -WhatIf
    .\scripts\01-Build-DC.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ComputerName = 'DC01',
    [string]$IPAddress    = '10.10.10.10',
    [int]   $PrefixLength = 24,
    [string]$Gateway      = '10.10.10.1',
    [string]$DomainName   = 'jwlab.internal',
    [string]$NetbiosName  = 'JWLAB'
)

$ErrorActionPreference = 'Stop'

function Write-Step($status, $text, $color = 'Gray') {
    Write-Host ("  {0,-8} {1}" -f $status, $text) -ForegroundColor $color
}

$role   = (Get-CimInstance Win32_ComputerSystem).DomainRole   # 4 or 5 = domain controller
$isDC   = $role -ge 4
Write-Host "`nComputer: $env:COMPUTERNAME   Target: $ComputerName.$DomainName ($IPAddress)" -ForegroundColor Cyan

# --- Stage 3: already done ---------------------------------------------------
if ($isDC) {
    $d = Get-ADDomain
    Write-Step 'exists' "$env:COMPUTERNAME is a domain controller for $($d.DNSRoot) ($($d.NetBIOSName))" 'Green'
    Write-Host "`nNext: run 02-Configure-Services.ps1" -ForegroundColor Yellow
    return
}

# --- Stage 1: network and name -----------------------------------------------
Write-Host "`n[Stage 1] Network and computer name" -ForegroundColor Cyan
$adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Sort-Object ifIndex | Select-Object -First 1
if (-not $adapter) { throw 'No connected network adapter found.' }

$current = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
           Where-Object IPAddress -eq $IPAddress
$needsRestart = $false

if ($current -and $current.PrefixOrigin -eq 'Manual') {
    Write-Step 'exists' "static IP $IPAddress/$PrefixLength on '$($adapter.Name)'"
}
elseif ($PSCmdlet.ShouldProcess("'$($adapter.Name)'", "Set static IP $IPAddress/$PrefixLength, gateway $Gateway")) {
    Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -Dhcp Disabled
    Remove-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
    Remove-NetRoute     -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
    New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $IPAddress -PrefixLength $PrefixLength -DefaultGateway $Gateway | Out-Null
    Write-Step 'changed' "static IP $IPAddress/$PrefixLength, gateway $Gateway" 'Green'
}

$dns = (Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4).ServerAddresses
if ($dns -contains '127.0.0.1') {
    Write-Step 'exists' 'DNS points to this server (127.0.0.1)'
}
elseif ($PSCmdlet.ShouldProcess("'$($adapter.Name)'", 'Set DNS server to 127.0.0.1')) {
    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses 127.0.0.1
    Write-Step 'changed' 'DNS -> 127.0.0.1 (this server will run DNS)' 'Green'
}

if ($env:COMPUTERNAME -eq $ComputerName) {
    Write-Step 'exists' "computer name $ComputerName"
}
elseif ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Rename to $ComputerName")) {
    Rename-Computer -NewName $ComputerName -Force
    Write-Step 'changed' "renamed $env:COMPUTERNAME -> $ComputerName (takes effect after restart)" 'Green'
    $needsRestart = $true
}

if ($needsRestart) {
    Write-Host "`nRestart now, sign in again as Administrator and run this script again for stage 2." -ForegroundColor Yellow
    if (-not $WhatIfPreference -and (Read-Host 'Restart now? (y/n)') -eq 'y') { Restart-Computer -Force }
    return
}

# --- Stage 2: AD DS and new forest -------------------------------------------
Write-Host "`n[Stage 2] Active Directory Domain Services" -ForegroundColor Cyan
if ((Get-WindowsFeature AD-Domain-Services).Installed) {
    Write-Step 'exists' 'AD DS role installed'
}
elseif ($PSCmdlet.ShouldProcess('AD-Domain-Services', 'Install role with management tools')) {
    Install-WindowsFeature AD-Domain-Services -IncludeManagementTools | Out-Null
    Write-Step 'created' 'AD DS role installed' 'Green'
}

if ($PSCmdlet.ShouldProcess($DomainName, "Create new forest (NetBIOS $NetbiosName) with DNS and restart")) {
    $dsrm = Read-Host 'DSRM password (save it in your vault)' -AsSecureString
    Write-Step 'running' "Install-ADDSForest $DomainName. The server restarts automatically when done." 'Yellow'
    Install-ADDSForest -DomainName $DomainName -DomainNetbiosName $NetbiosName `
        -SafeModeAdministratorPassword $dsrm -InstallDns -Force
}
