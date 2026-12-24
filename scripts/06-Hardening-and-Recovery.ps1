<#
.SYNOPSIS
    Recovery and admin setup for the JWLab domain controller.

.DESCRIPTION
    Run on DC01 as a domain admin, after scripts 01-04.

      1. AD Recycle Bin  - enables it (deleted users/groups can be restored with
                           their attributes and memberships). Cannot be turned off later.
      2. Admin account   - creates a separate admin account (default arivera.adm) in the
                           IT OU and adds it to Domain Admins. Day-to-day work uses a
                           normal account; this one is only for elevated tasks.
      3. Backup disk     - finds a blank (RAW) disk, initializes it and formats it as
                           an NTFS volume labelled 'Backup'. Add the disk in VirtualBox first.
      4. Server Backup   - installs Windows Server Backup and creates a scheduled task
                           that runs a system state backup every night.
                           Use -BackupNow to also run one immediately (10-20 minutes).

    Idempotent and supports -WhatIf. Passwords are prompted at run time, never stored.

.EXAMPLE
    .\scripts\06-Hardening-and-Recovery.ps1 -WhatIf
    .\scripts\06-Hardening-and-Recovery.ps1
    .\scripts\06-Hardening-and-Recovery.ps1 -BackupNow
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$RootOU          = 'JWLab',
    [string]$AdminSam        = 'arivera.adm',
    [string]$AdminFirstName  = 'Alex',
    [string]$AdminLastName   = 'Rivera',
    [string]$AdminOU         = 'IT',
    [string]$BackupLabel     = 'Backup',
    [string]$BackupTime      = '21:00',
    [string]$TaskName        = 'JWLab System State Backup',
    [switch]$BackupNow
)

Import-Module ActiveDirectory -ErrorAction Stop

$domain   = Get-ADDomain
$domainDN = $domain.DistinguishedName
$dnsRoot  = $domain.DNSRoot

$summary = [ordered]@{ 'Created' = 0; 'Changed' = 0; 'Already in place' = 0; 'Skipped' = 0; 'Errors' = 0 }
function Write-Step($status, $text, $color = 'Gray') {
    Write-Host ("  {0,-8} {1}" -f $status, $text) -ForegroundColor $color
    switch ($status) {
        'created' { $summary['Created']++ }  'changed' { $summary['Changed']++ }
        'added'   { $summary['Changed']++ }  'exists'  { $summary['Already in place']++ }
        'skipped' { $summary['Skipped']++ }  'ERROR'   { $summary['Errors']++ }
    }
}

Write-Host "`nDomain: $dnsRoot   Running on: $env:COMPUTERNAME" -ForegroundColor Cyan

# --- 1. AD Recycle Bin -------------------------------------------------------
Write-Host "`n[1/4] AD Recycle Bin" -ForegroundColor Cyan
try {
    $feature = Get-ADOptionalFeature -Filter "Name -eq 'Recycle Bin Feature'"
    if ($feature.EnabledScopes.Count -gt 0) {
        Write-Step 'exists' 'Recycle Bin enabled'
    }
    elseif ($PSCmdlet.ShouldProcess($dnsRoot, 'Enable AD Recycle Bin (permanent)')) {
        Enable-ADOptionalFeature 'Recycle Bin Feature' -Scope ForestOrConfigurationSet -Target $dnsRoot -Confirm:$false
        Write-Step 'changed' 'Recycle Bin enabled (cannot be disabled)' 'Green'
    }
}
catch { Write-Step 'ERROR' "Recycle Bin: $($_.Exception.Message)" 'Red' }

# --- 2. Separate admin account -----------------------------------------------
Write-Host "`n[2/4] Admin account $AdminSam" -ForegroundColor Cyan
try {
    $ouDN = "OU=$AdminOU,OU=$RootOU,$domainDN"
    $user = Get-ADUser -Filter "SamAccountName -eq '$AdminSam'"
    if ($user) {
        Write-Step 'exists' "user $AdminSam"
    }
    elseif ($PSCmdlet.ShouldProcess($AdminSam, "Create admin account in $AdminOU")) {
        $pw   = Read-Host "Password for $AdminSam (save it in your vault)" -AsSecureString
        $name = "$AdminFirstName $AdminLastName (Admin)"
        New-ADUser -Name $name -GivenName $AdminFirstName -Surname $AdminLastName -DisplayName $name `
            -SamAccountName $AdminSam -UserPrincipalName "$AdminSam@$dnsRoot" -Path $ouDN `
            -Description 'Admin account - elevated tasks only' -AccountPassword $pw -Enabled $true -ErrorAction Stop
        Write-Step 'created' "user $AdminSam in $AdminOU" 'Green'
    }

    $isMember = Get-ADGroupMember 'Domain Admins' | Where-Object SamAccountName -eq $AdminSam
    if ($isMember) {
        Write-Step 'exists' "$AdminSam in Domain Admins"
    }
    elseif ($PSCmdlet.ShouldProcess("$AdminSam -> Domain Admins", 'Add to group')) {
        Add-ADGroupMember 'Domain Admins' -Members $AdminSam -ErrorAction Stop
        Write-Step 'added' "$AdminSam to Domain Admins" 'Green'
    }
}
catch { Write-Step 'ERROR' "admin account: $($_.Exception.Message)" 'Red' }

# --- 3. Backup disk ----------------------------------------------------------
Write-Host "`n[3/4] Backup volume '$BackupLabel'" -ForegroundColor Cyan
$backupLetter = $null
try {
    $vol = Get-Volume -FileSystemLabel $BackupLabel -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($vol) {
        $backupLetter = $vol.DriveLetter
        Write-Step 'exists' "volume $BackupLabel on $($backupLetter): ($([math]::Round($vol.Size/1GB)) GB)"
    }
    else {
        $raw = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Sort-Object Number | Select-Object -First 1
        if (-not $raw) {
            Write-Step 'skipped' 'no blank disk found. Add a disk to the VM (VirtualBox Settings > Storage), then re-run.' 'Yellow'
        }
        elseif ($PSCmdlet.ShouldProcess("Disk $($raw.Number) ($([math]::Round($raw.Size/1GB)) GB)", "Initialize and format as '$BackupLabel'")) {
            $part = $raw | Initialize-Disk -PartitionStyle GPT -PassThru |
                    New-Partition -AssignDriveLetter -UseMaximumSize
            $part | Format-Volume -FileSystem NTFS -NewFileSystemLabel $BackupLabel -Confirm:$false | Out-Null
            $backupLetter = $part.DriveLetter
            Write-Step 'created' "volume $BackupLabel on $($backupLetter): (disk $($raw.Number))" 'Green'
        }
    }
}
catch { Write-Step 'ERROR' "backup disk: $($_.Exception.Message)" 'Red' }

# --- 4. Windows Server Backup and nightly task -------------------------------
Write-Host "`n[4/4] Windows Server Backup" -ForegroundColor Cyan
try {
    if ((Get-WindowsFeature Windows-Server-Backup).Installed) {
        Write-Step 'exists' 'Windows Server Backup installed'
    }
    elseif ($PSCmdlet.ShouldProcess('Windows-Server-Backup', 'Install feature')) {
        Install-WindowsFeature Windows-Server-Backup | Out-Null
        Write-Step 'created' 'Windows Server Backup installed' 'Green'
    }

    if (-not $backupLetter) {
        Write-Step 'skipped' 'nightly backup task (no backup volume yet)' 'Yellow'
    }
    else {
        $wbArgs = "start systemstatebackup -backupTarget:$($backupLetter): -quiet"
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task) {
            Write-Step 'exists' "task '$TaskName'"
        }
        elseif ($PSCmdlet.ShouldProcess($TaskName, "Schedule daily system state backup at $BackupTime to $($backupLetter):")) {
            $action    = New-ScheduledTaskAction -Execute 'wbadmin.exe' -Argument $wbArgs
            $trigger   = New-ScheduledTaskTrigger -Daily -At $BackupTime
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
                -Description 'Nightly system state backup of the domain controller' | Out-Null
            Write-Step 'created' "task '$TaskName' daily at $BackupTime -> $($backupLetter):" 'Green'
        }

        if ($BackupNow -and $PSCmdlet.ShouldProcess("$($backupLetter):", 'Run system state backup now (10-20 minutes)')) {
            Write-Step 'running' 'system state backup... (10-20 minutes)' 'Yellow'
            wbadmin start systemstatebackup -backupTarget:"$($backupLetter):" -quiet
            if ($LASTEXITCODE -eq 0) { Write-Step 'created' 'system state backup completed' 'Green' }
            else { Write-Step 'ERROR' "wbadmin exit code $LASTEXITCODE" 'Red' }
        }
    }
}
catch { Write-Step 'ERROR' "server backup: $($_.Exception.Message)" 'Red' }

# --- Summary -----------------------------------------------------------------
Write-Host "`nSummary$(if ($WhatIfPreference) { ' (WhatIf: nothing was changed)' })" -ForegroundColor Cyan
$summary.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-17} {1}" -f $_.Key, $_.Value) }
if ($backupLetter) {
    Write-Host "`nCheck backups any time with: wbadmin get versions" -ForegroundColor Yellow
}
