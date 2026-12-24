<#
.SYNOPSIS
    Configures DNS and DHCP on the new JWLab domain controller.

.DESCRIPTION
    Run on DC01 as a domain admin, after 01-Build-DC.ps1 has finished.

      1. DNS forwarders (internet name resolution for the lab)
      2. Reverse lookup zone for the lab subnet
      3. DHCP role: install, security groups, authorize in AD
      4. DHCP scope with router, DNS server and DNS domain options

    Idempotent and supports -WhatIf.

    Make sure the VirtualBox NAT network's own DHCP is turned off
    (Tools > Network > NAT Networks > LabNet), or clients may get an address from it instead.

.EXAMPLE
    .\scripts\02-Configure-Services.ps1 -WhatIf
    .\scripts\02-Configure-Services.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$Forwarders  = @('1.1.1.1', '8.8.8.8'),
    [string]  $NetworkId   = '10.10.10.0',
    [int]     $PrefixLength = 24,
    [string]  $ScopeName   = 'LabNet',
    [string]  $StartRange  = '10.10.10.100',
    [string]  $EndRange    = '10.10.10.200',
    [string]  $SubnetMask  = '255.255.255.0',
    [string]  $Router      = '10.10.10.1'
)

Import-Module ActiveDirectory -ErrorAction Stop

$domain  = Get-ADDomain
$dnsRoot = $domain.DNSRoot
$fqdn    = "$env:COMPUTERNAME.$dnsRoot"
$dcIP    = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.PrefixOrigin -eq 'Manual' -and $_.IPAddress -ne '127.0.0.1' } |
            Select-Object -First 1).IPAddress
if (-not $dcIP) { throw 'No static IPv4 address found on this server. Run 01-Build-DC.ps1 first.' }

$summary = [ordered]@{ 'Created' = 0; 'Changed' = 0; 'Already in place' = 0; 'Errors' = 0 }
function Write-Step($status, $text, $color = 'Gray') {
    Write-Host ("  {0,-8} {1}" -f $status, $text) -ForegroundColor $color
    switch ($status) { 'created' { $summary['Created']++ } 'changed' { $summary['Changed']++ }
                       'exists' { $summary['Already in place']++ } 'ERROR' { $summary['Errors']++ } }
}

Write-Host "`nDomain: $dnsRoot   Server: $fqdn ($dcIP)" -ForegroundColor Cyan

# --- 1. DNS forwarders ------------------------------------------------------
Write-Host "`n[1/4] DNS forwarders" -ForegroundColor Cyan
try {
    $current = @((Get-DnsServerForwarder).IPAddress | Where-Object { $_ } | ForEach-Object { $_.IPAddressToString })
    $same    = (($current | Sort-Object) -join ',') -eq (($Forwarders | Sort-Object) -join ',')
    if ($same) {
        Write-Step 'exists' "forwarders $($Forwarders -join ', ')"
    }
    elseif ($PSCmdlet.ShouldProcess('DNS server', "Set forwarders $($Forwarders -join ', ')")) {
        Set-DnsServerForwarder -IPAddress $Forwarders
        Write-Step 'changed' "forwarders $($Forwarders -join ', ')" 'Green'
    }
}
catch { Write-Step 'ERROR' "forwarders: $($_.Exception.Message)" 'Red' }

# --- 2. Reverse lookup zone -------------------------------------------------
Write-Host "`n[2/4] Reverse lookup zone" -ForegroundColor Cyan
try {
    $o = $NetworkId.Split('.')
    $zoneName = "$($o[2]).$($o[1]).$($o[0]).in-addr.arpa"
    if (Get-DnsServerZone -Name $zoneName -ErrorAction SilentlyContinue) {
        Write-Step 'exists' "zone $zoneName"
    }
    elseif ($PSCmdlet.ShouldProcess($zoneName, 'Create AD-integrated reverse zone')) {
        Add-DnsServerPrimaryZone -NetworkId "$NetworkId/$PrefixLength" -ReplicationScope Forest
        Write-Step 'created' "zone $zoneName" 'Green'
    }
}
catch { Write-Step 'ERROR' "reverse zone: $($_.Exception.Message)" 'Red' }

# --- 3. DHCP role and authorization ----------------------------------------
Write-Host "`n[3/4] DHCP server" -ForegroundColor Cyan
try {
    if ((Get-WindowsFeature DHCP).Installed) {
        Write-Step 'exists' 'DHCP role installed'
    }
    elseif ($PSCmdlet.ShouldProcess('DHCP', 'Install role with management tools')) {
        Install-WindowsFeature DHCP -IncludeManagementTools | Out-Null
        Write-Step 'created' 'DHCP role installed' 'Green'
    }

    if ((Get-WindowsFeature DHCP).Installed) {
        # Post-install steps Server Manager normally nags about
        if (-not (Get-ADGroup -Filter "Name -eq 'DHCP Administrators'" -ErrorAction SilentlyContinue)) {
            if ($PSCmdlet.ShouldProcess('DHCP', 'Create DHCP Administrators / DHCP Users groups')) {
                netsh dhcp add securitygroups | Out-Null
                Restart-Service DHCPServer
                Write-Step 'created' 'DHCP security groups' 'Green'
            }
        }
        else { Write-Step 'exists' 'DHCP security groups' }

        if (Get-DhcpServerInDC | Where-Object { $_.DnsName -eq $fqdn }) {
            Write-Step 'exists' "DHCP authorized in AD ($fqdn)"
        }
        elseif ($PSCmdlet.ShouldProcess($fqdn, 'Authorize DHCP server in AD')) {
            Add-DhcpServerInDC -DnsName $fqdn -IPAddress $dcIP
            Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\ServerManager\Roles\12' -Name ConfigurationState -Value 2 -ErrorAction SilentlyContinue
            Write-Step 'created' "DHCP authorized in AD ($fqdn)" 'Green'
        }
    }
}
catch { Write-Step 'ERROR' "DHCP role: $($_.Exception.Message)" 'Red' }

# --- 4. DHCP scope -----------------------------------------------------------
Write-Host "`n[4/4] DHCP scope $ScopeName" -ForegroundColor Cyan
try {
    if (-not (Get-WindowsFeature DHCP).Installed) {
        $PSCmdlet.ShouldProcess($ScopeName, "Create scope $StartRange-$EndRange") | Out-Null
    }
    else {
        $scope = Get-DhcpServerv4Scope -ScopeId $NetworkId -ErrorAction SilentlyContinue
        if ($scope) {
            Write-Step 'exists' "scope $NetworkId ($($scope.StartRange)-$($scope.EndRange)), state $($scope.State)"
        }
        elseif ($PSCmdlet.ShouldProcess($ScopeName, "Create scope $StartRange-$EndRange")) {
            Add-DhcpServerv4Scope -Name $ScopeName -StartRange $StartRange -EndRange $EndRange -SubnetMask $SubnetMask -State Active
            Write-Step 'created' "scope $ScopeName $StartRange-$EndRange" 'Green'
        }

        if (Get-DhcpServerv4Scope -ScopeId $NetworkId -ErrorAction SilentlyContinue) {
            $opts   = Get-DhcpServerv4OptionValue -ScopeId $NetworkId -ErrorAction SilentlyContinue
            $have   = @{}; foreach ($op in $opts) { $have[[int]$op.OptionId] = ($op.Value -join ',') }   # OptionId is UInt32; cast so it matches the int keys below
            $wanted = @{ 3 = $Router; 6 = $dcIP; 15 = $dnsRoot }
            $same   = ($have[3] -eq $wanted[3]) -and ($have[6] -eq $wanted[6]) -and ($have[15] -eq $wanted[15])
            if ($same) {
                Write-Step 'exists' "options: router $Router, DNS $dcIP, domain $dnsRoot"
            }
            elseif ($PSCmdlet.ShouldProcess($NetworkId, "Set router $Router, DNS $dcIP, domain $dnsRoot")) {
                Set-DhcpServerv4OptionValue -ScopeId $NetworkId -Router $Router -DnsServer $dcIP -DnsDomain $dnsRoot
                Write-Step 'changed' "options: router $Router, DNS $dcIP, domain $dnsRoot" 'Green'
            }
        }
    }
}
catch { Write-Step 'ERROR' "scope: $($_.Exception.Message)" 'Red' }

Write-Host "`nSummary$(if ($WhatIfPreference) { ' (WhatIf: nothing was changed)' })" -ForegroundColor Cyan
$summary.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-17} {1}" -f $_.Key, $_.Value) }
Write-Host "`nNext: 03-Create-Structure.ps1, then 04-Configure-GPOs.ps1" -ForegroundColor Yellow
