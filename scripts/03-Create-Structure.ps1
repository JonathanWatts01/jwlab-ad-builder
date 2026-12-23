<#
.SYNOPSIS
    Creates the JWLab OU structure, security groups and user accounts from a CSV file.

.DESCRIPTION
    - Creates the root OU (JWLab) and the department OUs if they don't exist.
    - Creates any security groups listed in the CSV that don't exist yet.
    - Creates users that don't exist yet; existing users are skipped (never changed).
    - Adds users to their groups if they aren't members already.

    Safe to run more than once. Use -WhatIf to preview every change without making it.
    The initial password is asked for once at run time and is never stored in a file.

.PARAMETER CsvPath
    Path to the CSV. Columns: FirstName, LastName, SamAccountName, Department, Title, OU, Groups
    Groups can hold several names separated by semicolons, e.g. Sales-Team;VPN-Users

.EXAMPLE
    .\scripts\03-Create-Structure.ps1 -CsvPath .\data\users.csv -WhatIf
    .\scripts\03-Create-Structure.ps1 -CsvPath .\data\users.csv
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$CsvPath,

    [string]$RootOU = 'JWLab',

    [string[]]$DepartmentOUs = @('IT', 'Sales', 'HR', 'Workstations', 'Disabled Users')
)

Import-Module ActiveDirectory -ErrorAction Stop

$domain    = Get-ADDomain
$domainDN  = $domain.DistinguishedName
$upnSuffix = $domain.DNSRoot
$rootDN    = "OU=$RootOU,$domainDN"

$summary = [ordered]@{
    'OUs created'         = 0
    'Groups created'      = 0
    'Users created'       = 0
    'Users skipped'       = 0
    'Memberships added'   = 0
    'Errors'              = 0
}

function Write-Step($status, $text, $color = 'Gray') {
    Write-Host ("  {0,-8} {1}" -f $status, $text) -ForegroundColor $color
}

function Test-OUExists($dn) {
    [bool](Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$dn'" -ErrorAction SilentlyContinue)
}

function Split-Groups($text) {
    if (-not $text) { return @() }
    $text -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
}

# --- Read and check the CSV -------------------------------------------------
if (-not (Test-Path $CsvPath)) { throw "CSV not found: $CsvPath" }
$users = @(Import-Csv -Path $CsvPath)
if ($users.Count -eq 0) { throw "CSV has no rows: $CsvPath" }

$required = 'FirstName', 'LastName', 'SamAccountName', 'Department', 'Title', 'OU', 'Groups'
$columns  = $users[0].PSObject.Properties.Name
$missing  = $required | Where-Object { $_ -notin $columns }
if ($missing) { throw "CSV is missing column(s): $($missing -join ', ')" }

Write-Host "`nDomain: $upnSuffix   Root OU: $rootDN   Rows: $($users.Count)" -ForegroundColor Cyan

# --- 1. OUs -----------------------------------------------------------------
Write-Host "`n[1/3] Organizational units" -ForegroundColor Cyan
if (Test-OUExists $rootDN) {
    Write-Step 'exists' "OU $RootOU"
}
elseif ($PSCmdlet.ShouldProcess($rootDN, 'Create OU')) {
    New-ADOrganizationalUnit -Name $RootOU -Path $domainDN -ProtectedFromAccidentalDeletion $true
    $summary['OUs created']++
    Write-Step 'created' "OU $RootOU" 'Green'
}

$allOUs = @($DepartmentOUs) + @($users.OU) | Where-Object { $_ } | Sort-Object -Unique
foreach ($ou in $allOUs) {
    $dn = "OU=$ou,$rootDN"
    if (Test-OUExists $dn) {
        Write-Step 'exists' "OU $ou"
    }
    elseif ($PSCmdlet.ShouldProcess($dn, 'Create OU')) {
        New-ADOrganizationalUnit -Name $ou -Path $rootDN -ProtectedFromAccidentalDeletion $true
        $summary['OUs created']++
        Write-Step 'created' "OU $ou" 'Green'
    }
}

# --- 2. Groups --------------------------------------------------------------
Write-Host "`n[2/3] Security groups" -ForegroundColor Cyan
$groupNames = $users | ForEach-Object { Split-Groups $_.Groups } | Sort-Object -Unique
foreach ($g in $groupNames) {
    if (Get-ADGroup -Filter "Name -eq '$g'") {
        Write-Step 'exists' "group $g"
    }
    elseif ($PSCmdlet.ShouldProcess($g, "Create global security group in $RootOU")) {
        New-ADGroup -Name $g -GroupScope Global -GroupCategory Security -Path $rootDN
        $summary['Groups created']++
        Write-Step 'created' "group $g" 'Green'
    }
}

# --- 3. Users and memberships -----------------------------------------------
Write-Host "`n[3/3] Users" -ForegroundColor Cyan

# Ask for the initial password only if at least one user will really be created.
$newUsers = $users | Where-Object { -not (Get-ADUser -Filter "SamAccountName -eq '$($_.SamAccountName.Trim())'") }
$initialPassword = $null
if ($newUsers -and -not $WhatIfPreference) {
    $initialPassword = Read-Host "Initial password for $(@($newUsers).Count) new user(s) (they must change it at first sign-in)" -AsSecureString
}

foreach ($u in $users) {
    $sam  = $u.SamAccountName.Trim()
    $name = "$($u.FirstName.Trim()) $($u.LastName.Trim())"
    $ouDN = "OU=$($u.OU.Trim()),$rootDN"

    $existing = Get-ADUser -Filter "SamAccountName -eq '$sam'"
    if ($existing) {
        Write-Step 'exists' "user $sam ($name), not changed"
        $summary['Users skipped']++
    }
    elseif ($PSCmdlet.ShouldProcess("$sam ($name)", "Create user in $($u.OU)")) {
        $params = @{
            Name                  = $name
            GivenName             = $u.FirstName.Trim()
            Surname               = $u.LastName.Trim()
            DisplayName           = $name
            SamAccountName        = $sam
            UserPrincipalName     = "$sam@$upnSuffix"
            Department            = $u.Department
            Title                 = $u.Title
            Path                  = $ouDN
            AccountPassword       = $initialPassword
            Enabled               = $true
            ChangePasswordAtLogon = $true
        }
        try {
            New-ADUser @params -ErrorAction Stop
            $summary['Users created']++
            Write-Step 'created' "user $sam ($name) in $($u.OU)" 'Green'
        }
        catch {
            $summary['Errors']++
            Write-Step 'ERROR' "user ${sam}: $($_.Exception.Message)" 'Red'
            continue
        }
    }

    # Group memberships
    $memberOf = @()
    $userObj = Get-ADUser -Filter "SamAccountName -eq '$sam'" -Properties MemberOf
    if ($userObj) { $memberOf = @($userObj.MemberOf) }

    foreach ($g in (Split-Groups $u.Groups)) {
        $group = Get-ADGroup -Filter "Name -eq '$g'"
        if ($group -and $memberOf -contains $group.DistinguishedName) {
            Write-Step 'exists' "$sam in $g"
        }
        elseif ($PSCmdlet.ShouldProcess("$sam -> $g", 'Add to group')) {
            try {
                Add-ADGroupMember -Identity $g -Members $sam -ErrorAction Stop
                $summary['Memberships added']++
                Write-Step 'added' "$sam to $g" 'Green'
            }
            catch {
                $summary['Errors']++
                Write-Step 'ERROR' "$sam to ${g}: $($_.Exception.Message)" 'Red'
            }
        }
    }
}

# --- Summary ----------------------------------------------------------------
Write-Host "`nSummary$(if ($WhatIfPreference) { ' (WhatIf: nothing was changed)' })" -ForegroundColor Cyan
$summary.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-18} {1}" -f $_.Key, $_.Value) }
