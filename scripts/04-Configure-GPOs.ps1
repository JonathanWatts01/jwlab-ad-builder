<#
.SYNOPSIS
    Configures the JWLab file share and Group Policy: Sales share, account lockout,
    logon banner, Sales Control Panel restriction and the S: drive map.

.DESCRIPTION
    Run on the domain controller (DC01) as a domain admin.

    1. Sales share   - creates the folder and SMB share if missing; makes sure the
                       share group has Change (share) and Modify (NTFS) access.
    2. Lockout       - sets account lockout in the Default Domain Policy.
    3. Logon banner  - GPO linked to the domain root (computer setting).
    4. Sales policy  - GPO linked to the Sales OU that hides Control Panel (user setting).
    5. Drive map     - GPO linked to the root OU that maps S: with item-level
                       targeting, so only members of the share group get the drive.

    Idempotent: anything already in place is reported as "exists" and left alone.
    Supports -WhatIf.

    The GroupPolicy module has no cmdlets for drive-map preferences or account
    lockout, so this script writes those settings into SYSVOL itself and then
    raises the GPO version number so clients pick up the change.

.EXAMPLE
    .\scripts\04-Configure-GPOs.ps1 -WhatIf
    .\scripts\04-Configure-GPOs.ps1
    .\scripts\04-Configure-GPOs.ps1 -BannerGpoName 'Login Banner' -WhatIf   # match an existing GPO name
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$RootOU            = 'JWLab',

    # Share
    [string]$ShareName         = 'Sales',
    [string]$SharePath         = 'C:\Shares\Sales',
    [string]$ShareGroup        = 'Sales-Team',
    [string]$DriveLetter       = 'S',

    # GPO names
    [string]$BannerGpoName     = 'JWLab - Logon Banner',
    [string]$SalesGpoName      = 'Sales - Block Control Panel',
    [string]$DriveMapGpoName   = 'Sales - Drive Map',

    # Banner text
    [string]$BannerTitle       = 'Authorized use only',
    [string]$BannerText        = 'This system is for authorized JWLab users only. Activity may be monitored and logged.',

    # Account lockout (minutes)
    [int]$LockoutThreshold     = 5,
    [int]$LockoutDuration      = 15,
    [int]$LockoutResetMinutes  = 15
)

Import-Module ActiveDirectory, GroupPolicy -ErrorAction Stop

$domain    = Get-ADDomain
$domainDN  = $domain.DistinguishedName
$dnsRoot   = $domain.DNSRoot
$netbios   = $domain.NetBIOSName
$rootDN    = "OU=$RootOU,$domainDN"
$salesDN   = "OU=Sales,$rootDN"
$sysvol    = "\\$dnsRoot\SYSVOL\$dnsRoot\Policies"
$uncPath   = "\\$env:COMPUTERNAME\$ShareName"
$groupFull = "$netbios\$ShareGroup"

$summary = [ordered]@{ 'Created' = 0; 'Changed' = 0; 'Already in place' = 0; 'Errors' = 0 }

function Write-Step($status, $text, $color = 'Gray') {
    Write-Host ("  {0,-8} {1}" -f $status, $text) -ForegroundColor $color
    switch ($status) {
        'created' { $summary['Created']++ }
        'changed' { $summary['Changed']++ }
        'linked'  { $summary['Changed']++ }
        'exists'  { $summary['Already in place']++ }
        'ERROR'   { $summary['Errors']++ }
    }
}

# Raise a GPO's version so clients know it changed.
# AD versionNumber: user version in the high 16 bits, computer version in the low 16 bits.
function Step-GpoVersion([Guid]$GpoId, [switch]$User, [switch]$Computer) {
    $gpoDN = "CN={$GpoId},CN=Policies,CN=System,$domainDN"
    $v = [int](Get-ADObject $gpoDN -Properties versionNumber).versionNumber
    if ($User)     { $v += 65536 }
    if ($Computer) { $v += 1 }
    Set-ADObject $gpoDN -Replace @{ versionNumber = $v }

    $ini = "$sysvol\{$GpoId}\GPT.INI"
    $lines = @(Get-Content $ini)
    if ($lines -match '^Version=') { $lines = $lines -replace '^Version=\d+', "Version=$v" }
    else                           { $lines += "Version=$v" }
    Set-Content -Path $ini -Value $lines -Encoding ASCII
}

# Create a GPO if missing and link it to a target. Returns the GPO (or $null under -WhatIf).
function Get-OrNewGpo([string]$Name, [string]$Comment, [string]$LinkTarget) {
    $gpo = Get-GPO -Name $Name -ErrorAction SilentlyContinue
    if ($gpo) {
        Write-Step 'exists' "GPO '$Name'"
    }
    elseif ($PSCmdlet.ShouldProcess($Name, 'Create GPO')) {
        $gpo = New-GPO -Name $Name -Comment $Comment
        Write-Step 'created' "GPO '$Name'" 'Green'
    }

    if ($gpo) {
        $linked = (Get-GPInheritance -Target $LinkTarget).GpoLinks | Where-Object { $_.GpoId -eq $gpo.Id }
        if ($linked) {
            Write-Step 'exists' "link '$Name' -> $LinkTarget"
        }
        elseif ($PSCmdlet.ShouldProcess("$Name -> $LinkTarget", 'Link GPO')) {
            New-GPLink -Guid $gpo.Id -Target $LinkTarget | Out-Null
            Write-Step 'linked' "'$Name' -> $LinkTarget" 'Green'
        }
    }
    return $gpo
}

# Set a registry-based policy value only if it differs (Set-GPRegistryValue bumps the version itself).
function Set-GpoRegistryIfNeeded($Gpo, [string]$Key, [string]$ValueName, $Value, [string]$Type, [string]$Label) {
    if (-not $Gpo) { $PSCmdlet.ShouldProcess($Label, 'Set policy value') | Out-Null; return }
    $current = $null
    try { $current = (Get-GPRegistryValue -Guid $Gpo.Id -Key $Key -ValueName $ValueName -ErrorAction Stop).Value } catch { }
    if ($null -ne $current -and "$current".TrimEnd([char]0) -eq "$Value") {
        Write-Step 'exists' $Label
    }
    elseif ($PSCmdlet.ShouldProcess($Label, 'Set policy value')) {
        Set-GPRegistryValue -Guid $Gpo.Id -Key $Key -ValueName $ValueName -Value $Value -Type $Type | Out-Null
        Write-Step $(if ($null -eq $current) { 'created' } else { 'changed' }) $Label 'Green'
    }
}

Write-Host "`nDomain: $dnsRoot ($netbios)   Running on: $env:COMPUTERNAME" -ForegroundColor Cyan
if (-not (Get-ADGroup -Filter "Name -eq '$ShareGroup'")) { throw "Group '$ShareGroup' not found. Run 03-Create-Structure.ps1 first." }
if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$salesDN'")) { throw "OU $salesDN not found. Run 03-Create-Structure.ps1 first." }

# --- 1. Sales share ---------------------------------------------------------
Write-Host "`n[1/5] File share \\$env:COMPUTERNAME\$ShareName" -ForegroundColor Cyan
try {
    $share = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
    if ($share) {
        $SharePath = $share.Path
        Write-Step 'exists' "share $ShareName -> $SharePath"
    }
    elseif ($PSCmdlet.ShouldProcess("$ShareName -> $SharePath", 'Create folder and SMB share')) {
        New-Item -Path $SharePath -ItemType Directory -Force | Out-Null
        New-SmbShare -Name $ShareName -Path $SharePath -FullAccess "$netbios\Domain Admins" -ChangeAccess $groupFull | Out-Null
        Write-Step 'created' "share $ShareName -> $SharePath" 'Green'
        $share = Get-SmbShare -Name $ShareName
    }

    if ($share) {
        # Share permission
        $shareAce = Get-SmbShareAccess -Name $ShareName | Where-Object { $_.AccountName -eq $groupFull -and $_.AccessControlType -eq 'Allow' }
        if ($shareAce) {
            Write-Step 'exists' "share permission $groupFull ($($shareAce.AccessRight))"
        }
        elseif ($PSCmdlet.ShouldProcess($groupFull, 'Grant Change on share')) {
            Grant-SmbShareAccess -Name $ShareName -AccountName $groupFull -AccessRight Change -Force | Out-Null
            Write-Step 'changed' "share permission $groupFull Change" 'Green'
        }

        # NTFS permission
        $ntfsAce = (Get-Acl $SharePath).Access | Where-Object { $_.IdentityReference.Value -eq $groupFull -and $_.AccessControlType -eq 'Allow' }
        if ($ntfsAce) {
            Write-Step 'exists' "NTFS permission $groupFull ($($ntfsAce.FileSystemRights | Select-Object -First 1))"
        }
        elseif ($PSCmdlet.ShouldProcess($groupFull, "Grant Modify on $SharePath")) {
            icacls $SharePath /grant "${groupFull}:(OI)(CI)M" | Out-Null
            Write-Step 'changed' "NTFS permission $groupFull Modify" 'Green'
        }
    }
}
catch { Write-Step 'ERROR' "share: $($_.Exception.Message)" 'Red' }

# --- 2. Account lockout (Default Domain Policy) -----------------------------
Write-Host "`n[2/5] Account lockout policy" -ForegroundColor Cyan
try {
    $ddpId  = [Guid]'31B2F340-016D-11D2-945F-00C04FB984F9'   # Default Domain Policy, same GUID in every domain
    $inf    = "$sysvol\{$ddpId}\MACHINE\Microsoft\Windows NT\SecEdit\GptTmpl.inf"
    $wanted = [ordered]@{ LockoutBadCount = $LockoutThreshold; ResetLockoutCount = $LockoutResetMinutes; LockoutDuration = $LockoutDuration }

    $lines = [System.Collections.Generic.List[string]](Get-Content $inf -Encoding Unicode)
    $start = $lines.IndexOf('[System Access]')
    if ($start -lt 0) { throw "[System Access] section not found in $inf" }
    $end = $start + 1
    while ($end -lt $lines.Count -and $lines[$end] -notmatch '^\[') { $end++ }

    $toChange = @()
    foreach ($key in $wanted.Keys) {
        $idx = -1
        for ($i = $start + 1; $i -lt $end; $i++) { if ($lines[$i] -match "^\s*$key\s*=") { $idx = $i; break } }
        $current = if ($idx -ge 0) { ($lines[$idx] -split '=', 2)[1].Trim() } else { $null }
        if ($current -eq "$($wanted[$key])") { Write-Step 'exists' "$key = $current" }
        else { $toChange += [pscustomobject]@{ Key = $key; Index = $idx; Old = $current; New = $wanted[$key] } }
    }

    if ($toChange -and $PSCmdlet.ShouldProcess('Default Domain Policy', "Set $(($toChange.Key) -join ', ')")) {
        foreach ($c in $toChange) {
            if ($c.Index -ge 0) { $lines[$c.Index] = "$($c.Key) = $($c.New)" }
            else { $lines.Insert($start + 1, "$($c.Key) = $($c.New)"); $end++ }
            Write-Step 'changed' "$($c.Key): $(if ($null -eq $c.Old) { 'not set' } else { $c.Old }) -> $($c.New)" 'Green'
        }
        Set-Content -Path $inf -Value $lines -Encoding Unicode
        Step-GpoVersion -GpoId $ddpId -Computer
    }
}
catch { Write-Step 'ERROR' "lockout: $($_.Exception.Message)" 'Red' }

# --- 3. Logon banner (all computers) ----------------------------------------
Write-Host "`n[3/5] Logon banner GPO" -ForegroundColor Cyan
try {
    $gpo = Get-OrNewGpo -Name $BannerGpoName -Comment 'Legal notice shown before sign-in' -LinkTarget $domainDN
    $key = 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System'
    Set-GpoRegistryIfNeeded $gpo $key 'LegalNoticeCaption' $BannerTitle 'String' "banner title '$BannerTitle'"
    Set-GpoRegistryIfNeeded $gpo $key 'LegalNoticeText'    $BannerText  'String' 'banner text'
}
catch { Write-Step 'ERROR' "banner: $($_.Exception.Message)" 'Red' }

# --- 4. Sales: hide Control Panel (users in the Sales OU) -------------------
Write-Host "`n[4/5] Sales Control Panel restriction GPO" -ForegroundColor Cyan
try {
    $gpo = Get-OrNewGpo -Name $SalesGpoName -Comment 'Prohibit access to Control Panel and PC settings' -LinkTarget $salesDN
    Set-GpoRegistryIfNeeded $gpo 'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoControlPanel' 1 'DWord' 'NoControlPanel = 1'
}
catch { Write-Step 'ERROR' "sales policy: $($_.Exception.Message)" 'Red' }

# --- 5. Drive map with item-level targeting --------------------------------
Write-Host "`n[5/5] $($DriveLetter): drive map GPO (targeted to $ShareGroup)" -ForegroundColor Cyan
try {
    $gpo = Get-OrNewGpo -Name $DriveMapGpoName -Comment "Maps $($DriveLetter): to $uncPath for members of $ShareGroup" -LinkTarget $rootDN

    if ($gpo) {
        $drivesDir = "$sysvol\{$($gpo.Id)}\User\Preferences\Drives"
        $drivesXml = "$drivesDir\Drives.xml"

        if (Test-Path $drivesXml) {
            Write-Step 'exists' "drive map in $DriveMapGpoName (Drives.xml present, not changed)"
        }
        elseif ($PSCmdlet.ShouldProcess("$($DriveLetter): -> $uncPath", 'Write drive map preference')) {
            $sid     = (Get-ADGroup $ShareGroup).SID.Value
            $changed = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')
            $uid     = "{$(([Guid]::NewGuid()).ToString().ToUpper())}"
            $xml = @"
<?xml version="1.0" encoding="utf-8"?>
<Drives clsid="{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}">
  <Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="$($DriveLetter):" status="$($DriveLetter):" image="2" changed="$changed" uid="$uid" bypassErrors="1">
    <Properties action="U" thisDrive="NOCHANGE" allDrives="NOCHANGE" userName="" path="$uncPath" label="$ShareName" persistent="1" useLetter="1" letter="$DriveLetter"/>
    <Filters>
      <FilterGroup bool="AND" not="0" name="$groupFull" sid="$sid" userContext="1" primaryGroup="0" localGroup="0"/>
    </Filters>
  </Drive>
</Drives>
"@
            New-Item -Path $drivesDir -ItemType Directory -Force | Out-Null
            Set-Content -Path $drivesXml -Value $xml -Encoding UTF8

            # Tell clients this GPO contains Drive Maps preferences (CSE + tool GUIDs, sorted).
            $gpoDN = "CN={$($gpo.Id)},CN=Policies,CN=System,$domainDN"
            $ext   = '[{00000000-0000-0000-0000-000000000000}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}]' +
                     '[{5794DAFD-BE60-433F-88A2-1A31939AC01F}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}]'
            Set-ADObject $gpoDN -Replace @{ gPCUserExtensionNames = $ext }
            Step-GpoVersion -GpoId $gpo.Id -User
            Write-Step 'created' "$($DriveLetter): -> $uncPath, only for $groupFull" 'Green'
        }
    }
}
catch { Write-Step 'ERROR' "drive map: $($_.Exception.Message)" 'Red' }

# --- Summary ----------------------------------------------------------------
Write-Host "`nSummary$(if ($WhatIfPreference) { ' (WhatIf: nothing was changed)' })" -ForegroundColor Cyan
$summary.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-17} {1}" -f $_.Key, $_.Value) }
if (-not $WhatIfPreference -and ($summary['Created'] + $summary['Changed']) -gt 0) {
    Write-Host "`nNext: run 'gpupdate /force' here and on clients (users sign out and back in for user settings)." -ForegroundColor Yellow
}
