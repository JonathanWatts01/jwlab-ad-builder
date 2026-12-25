<#
.SYNOPSIS
    Read-only Active Directory audit: finds risky or unused accounts and privileged
    access, and saves the results as an HTML report and a CSV file.

.DESCRIPTION
    Run on a domain controller, or any domain-joined machine with RSAT, as any domain
    user who can read AD. The script changes nothing.

    Checks
      High    Unexpected privileged access   member of an admin group, not in -ApprovedAdmins
      High    Password not required          PasswordNotRequired flag set on an enabled account
      Medium  Disabled but still in groups   offboarding not finished
      Medium  Password never expires         enabled account exempt from password expiry
      Medium  Stale account                  enabled, no sign-in for -StaleDays days
      Low     Never signed in                enabled, created over -NewAccountDays days ago, never used
      Info    Approved privileged access     admin group members listed in -ApprovedAdmins

    Group membership is checked recursively, so access through nested groups is found too.
    Built-in system accounts (krbtgt, Guest) are excluded.

    LastLogonDate is replicated only every 9-14 days by design, so it is accurate enough
    for stale-account checks but not for "did they sign in today".

.EXAMPLE
    .\scripts\07-AD-Audit-Report.ps1
    .\scripts\07-AD-Audit-Report.ps1 -StaleDays 60 -ApprovedAdmins Administrator, arivera.adm
    .\scripts\07-AD-Audit-Report.ps1 -OutputFolder C:\Reports -NoOpen
#>
[CmdletBinding()]
param(
    [int]$StaleDays          = 90,
    [int]$NewAccountDays     = 14,
    [string[]]$ApprovedAdmins = @('Administrator', 'arivera.adm'),
    [string[]]$PrivilegedGroups = @('Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators'),
    [string]$OutputFolder    = 'C:\Scripts\Reports',
    [switch]$NoOpen
)

Import-Module ActiveDirectory -ErrorAction Stop

$domain    = Get-ADDomain
$now       = Get-Date
$stamp     = $now.ToString('yyyy-MM-dd_HHmm')
$excluded  = @('krbtgt', 'Guest')
$findings  = [System.Collections.Generic.List[object]]::new()

function Add-Finding($Severity, $Finding, $User, $Detail) {
    $findings.Add([pscustomobject]@{
        Severity       = $Severity
        Finding        = $Finding
        Name           = $User.Name
        SamAccountName = $User.SamAccountName
        Detail         = $Detail
    })
}

function Get-ShortGroups($dns) { ($dns | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' }) -join ', ' }

Write-Host "`nAuditing $($domain.DNSRoot)..." -ForegroundColor Cyan

# One query for all users, then every check filters this list (fast on big domains)
$props = 'Enabled', 'LastLogonDate', 'WhenCreated', 'PasswordNeverExpires', 'PasswordNotRequired', 'MemberOf', 'PasswordLastSet'
$users = Get-ADUser -Filter * -Properties $props | Where-Object { $_.SamAccountName -notin $excluded }
$enabled = $users | Where-Object Enabled

# --- Privileged access (recursive) -------------------------------------------
$privileged = @{}
foreach ($g in $PrivilegedGroups) {
    try {
        Get-ADGroupMember $g -Recursive -ErrorAction Stop | Where-Object objectClass -eq 'user' | ForEach-Object {
            if (-not $privileged[$_.SamAccountName]) { $privileged[$_.SamAccountName] = [System.Collections.Generic.List[string]]::new() }
            $privileged[$_.SamAccountName].Add($g)
        }
    }
    catch { Write-Host "  Could not read group '$g': $($_.Exception.Message)" -ForegroundColor Yellow }
}
foreach ($sam in $privileged.Keys) {
    $u = $users | Where-Object SamAccountName -eq $sam | Select-Object -First 1
    if (-not $u) { continue }
    $groups = ($privileged[$sam] | Sort-Object -Unique) -join ', '
    if ($sam -in $ApprovedAdmins) { Add-Finding 'Info' 'Approved privileged access' $u $groups }
    else                          { Add-Finding 'High' 'Unexpected privileged access' $u $groups }
}

# --- Password not required ---------------------------------------------------
$enabled | Where-Object PasswordNotRequired | ForEach-Object {
    Add-Finding 'High' 'Password not required' $_ 'Account can have a blank password'
}

# --- Disabled but still in groups --------------------------------------------
$users | Where-Object { -not $_.Enabled -and $_.MemberOf } | ForEach-Object {
    Add-Finding 'Medium' 'Disabled but still in groups' $_ (Get-ShortGroups $_.MemberOf)
}

# --- Password never expires --------------------------------------------------
$enabled | Where-Object PasswordNeverExpires | ForEach-Object {
    $last = if ($_.PasswordLastSet) { "Password last set $($_.PasswordLastSet.ToString('yyyy-MM-dd'))" } else { 'Password never set' }
    Add-Finding 'Medium' 'Password never expires' $_ $last
}

# --- Stale accounts ----------------------------------------------------------
$staleCutoff = $now.AddDays(-$StaleDays)
$enabled | Where-Object { $_.LastLogonDate -and $_.LastLogonDate -lt $staleCutoff } | ForEach-Object {
    $days = [int]($now - $_.LastLogonDate).TotalDays
    Add-Finding 'Medium' 'Stale account' $_ "Last sign-in $($_.LastLogonDate.ToString('yyyy-MM-dd')) ($days days ago)"
}

# --- Never signed in ---------------------------------------------------------
$newCutoff = $now.AddDays(-$NewAccountDays)
$enabled | Where-Object { -not $_.LastLogonDate -and $_.WhenCreated -lt $newCutoff } | ForEach-Object {
    Add-Finding 'Low' 'Never signed in' $_ "Created $($_.WhenCreated.ToString('yyyy-MM-dd'))"
}

# --- Sort and summarize ------------------------------------------------------
$order  = @{ High = 1; Medium = 2; Low = 3; Info = 4 }
$sorted = $findings | Sort-Object { $order[$_.Severity] }, Finding, Name
$counts = [ordered]@{}
foreach ($s in 'High', 'Medium', 'Low', 'Info') { $counts[$s] = @($sorted | Where-Object Severity -eq $s).Count }

Write-Host ("  Users checked: {0}   High: {1}   Medium: {2}   Low: {3}   Info: {4}" -f `
    $users.Count, $counts.High, $counts.Medium, $counts.Low, $counts.Info) -ForegroundColor Cyan
$sorted | Format-Table Severity, Finding, SamAccountName, Detail -AutoSize | Out-Host

# --- Save CSV and HTML -------------------------------------------------------
New-Item $OutputFolder -ItemType Directory -Force | Out-Null
$csvPath  = Join-Path $OutputFolder "AD-Audit_$stamp.csv"
$htmlPath = Join-Path $OutputFolder "AD-Audit_$stamp.html"
$sorted | Export-Csv $csvPath -NoTypeInformation -Encoding UTF8

$css = @'
<style>
 body { font-family: Segoe UI, Arial, sans-serif; margin: 32px; color: #1f2937; }
 h1 { color: #1F4E79; margin-bottom: 4px; }
 .meta { color: #6b7280; margin-bottom: 20px; }
 .cards { display: flex; gap: 12px; margin-bottom: 24px; }
 .card { padding: 12px 18px; border-radius: 8px; color: #fff; min-width: 90px; }
 .card b { display: block; font-size: 26px; }
 .High { background: #b91c1c; } .Medium { background: #d97706; } .Low { background: #2563eb; } .Info { background: #6b7280; }
 table { border-collapse: collapse; width: 100%; font-size: 14px; }
 th { background: #1F4E79; color: #fff; text-align: left; padding: 8px; }
 td { padding: 7px 8px; border-bottom: 1px solid #e5e7eb; }
 tr:nth-child(even) td { background: #f9fafb; }
 .sev { color: #fff; padding: 2px 8px; border-radius: 10px; font-size: 12px; }
</style>
'@

$enc = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
$cards = ($counts.Keys | ForEach-Object { "<div class='card $_'><b>$($counts[$_])</b>$_</div>" }) -join ''
$rows  = ($sorted | ForEach-Object {
    "<tr><td><span class='sev $($_.Severity)'>$($_.Severity)</span></td><td>$(& $enc $_.Finding)</td>" +
    "<td>$(& $enc $_.Name)</td><td>$(& $enc $_.SamAccountName)</td><td>$(& $enc $_.Detail)</td></tr>"
}) -join "`n"
if (-not $rows) { $rows = "<tr><td colspan='5'>No findings.</td></tr>" }

$html = @"
<!DOCTYPE html><html><head><meta charset='utf-8'><title>AD Audit - $($domain.DNSRoot)</title>$css</head><body>
<h1>Active Directory Audit</h1>
<div class='meta'>Domain $($domain.DNSRoot) &middot; generated $($now.ToString('yyyy-MM-dd HH:mm')) on $env:COMPUTERNAME &middot;
$($users.Count) users checked &middot; stale after $StaleDays days</div>
<div class='cards'>$cards</div>
<table><tr><th>Severity</th><th>Finding</th><th>Name</th><th>Account</th><th>Detail</th></tr>
$rows
</table></body></html>
"@
$html | Out-File $htmlPath -Encoding UTF8

Write-Host "  Saved: $htmlPath" -ForegroundColor Green
Write-Host "  Saved: $csvPath" -ForegroundColor Green
if (-not $NoOpen) { Start-Process $htmlPath }
