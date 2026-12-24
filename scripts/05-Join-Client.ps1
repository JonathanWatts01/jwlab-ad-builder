<#
.SYNOPSIS
    Renames a fresh Windows 11 PC and joins it to the JWLab domain.

.DESCRIPTION
    Run on the new client as its local administrator, after DC01 is built and
    scripts 01-04 have run (the Workstations OU must exist).

      1. Checks the PC got an address and DNS from the DC (DHCP) and can find the domain
      2. Renames the PC and joins the domain in one step, placing it in OU=Workstations
      3. Restarts

    Asks for domain admin credentials at run time (e.g. JWLAB\Administrator).

.EXAMPLE
    .\scripts\05-Join-Client.ps1 -WhatIf
    .\scripts\05-Join-Client.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ComputerName = 'CLIENT01',
    [string]$DomainName   = 'jwlab.internal',
    [string]$OUPath       = 'OU=Workstations,OU=JWLab,DC=jwlab,DC=internal',
    [string]$DnsServer    = '10.10.10.10'
)

function Write-Step($status, $text, $color = 'Gray') {
    Write-Host ("  {0,-8} {1}" -f $status, $text) -ForegroundColor $color
}

$cs = Get-CimInstance Win32_ComputerSystem
Write-Host "`nComputer: $env:COMPUTERNAME   Domain: $(if ($cs.PartOfDomain) { $cs.Domain } else { 'WORKGROUP' })" -ForegroundColor Cyan

if ($cs.PartOfDomain -and $cs.Domain -eq $DomainName) {
    Write-Step 'exists' "$env:COMPUTERNAME is already joined to $DomainName" 'Green'
    return
}

# --- 1. Network checks -------------------------------------------------------
Write-Host "`n[1/2] Network checks" -ForegroundColor Cyan
$adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Sort-Object ifIndex | Select-Object -First 1
$ip  = (Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).IPAddress
$dns = (Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4).ServerAddresses
Write-Step 'info' "IP $ip   DNS $($dns -join ', ')"

if ($ip -like '169.254.*') {
    Write-Step 'ERROR' 'APIPA address (169.254.x.x): no DHCP lease. Check the DHCP scope on DC01 and that the VM is on LabNet.' 'Red'
    return
}
if ($dns -notcontains $DnsServer) {
    Write-Step 'warning' "DNS is not $DnsServer. Domain lookups need the DC as DNS server." 'Yellow'
    if ($PSCmdlet.ShouldProcess("'$($adapter.Name)'", "Set DNS server to $DnsServer")) {
        Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $DnsServer
        Write-Step 'changed' "DNS -> $DnsServer" 'Green'
    }
}
try {
    Resolve-DnsName "_ldap._tcp.dc._msdcs.$DomainName" -Type SRV -ErrorAction Stop | Out-Null
    Write-Step 'ok' "domain controller found for $DomainName (DNS SRV record)" 'Green'
}
catch {
    Write-Step 'ERROR' "Can't find a domain controller for $DomainName in DNS: $($_.Exception.Message)" 'Red'
    if (-not $WhatIfPreference) { return }
}

# --- 2. Rename and join ------------------------------------------------------
Write-Host "`n[2/2] Join $DomainName" -ForegroundColor Cyan
$newName = if ($env:COMPUTERNAME -ne $ComputerName) { $ComputerName } else { $null }
$action  = "Join $DomainName in $OUPath" + $(if ($newName) { " and rename to $newName" } else { '' })

if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, $action)) {
    $cred = Get-Credential -Message "Domain admin for $DomainName" -UserName "$($DomainName.Split('.')[0].ToUpper())\Administrator"
    $params = @{ DomainName = $DomainName; OUPath = $OUPath; Credential = $cred; Force = $true }
    if ($newName) { $params['NewName'] = $newName }
    try {
        Add-Computer @params -ErrorAction Stop
        Write-Step 'joined' "$action. Restarting in 10 seconds..." 'Green'
        Start-Sleep -Seconds 10
        Restart-Computer -Force
    }
    catch { Write-Step 'ERROR' $_.Exception.Message 'Red' }
}
