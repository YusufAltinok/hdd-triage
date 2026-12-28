<#
.SYNOPSIS
    Host privilege checks, OS/System drive safety locks, S.M.A.R.T. telemetry,
    file output helper, and interactive disk selector.
#>
function Test-IsAdministrator {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Test-IsProtectedSystemDisk {
    param([Parameter(Mandatory = $true)]$DiskObject)
    if ($DiskObject.IsSystem -or $DiskObject.IsBoot) { return $true }
    $osDriveLetter = if ($env:SystemDrive) { $env:SystemDrive.Substring(0, 1).ToUpperInvariant() } else { 'C' }
    $parts = @(Get-Partition -DiskNumber $DiskObject.Number -ErrorAction SilentlyContinue)
    foreach ($p in $parts) {
        if ($p.DriveLetter -and $p.DriveLetter.ToString().ToUpperInvariant() -eq $osDriveLetter) {
            return $true
        }
    }
    return $false
}

function Get-DiskMediaKind {
    param([Parameter(Mandatory = $true)][int]$DiskNumber)
    try {
        $pd = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DeviceId -eq "$DiskNumber" } | Select-Object -First 1
        if ($pd -and $pd.MediaType -and $pd.MediaType -ne 'Unspecified') {
            return [string]$pd.MediaType
        }
    } catch {}
    try {
        $d = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
        if ($d -and $d.BusType -eq 'NVMe') { return 'SSD' }
    } catch {}
    return 'Unspecified'
}

function Read-DiskSmartSummary {
    param([Parameter(Mandatory = $true)][int]$DiskNumber)
    $smart = [ordered]@{
        Available             = $false
        Temperature           = $null
        PowerOnHours          = $null
        ReadErrorsTotal       = $null
        ReadErrorsUncorrected = $null
    }
    try {
        $rel = Get-Disk -Number $DiskNumber | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        if ($rel -and ($null -ne $rel.Temperature -or $null -ne $rel.PowerOnHours -or $null -ne $rel.ReadErrorsTotal)) {
            $smart.Available             = $true
            $smart.Temperature           = $rel.Temperature
            $smart.PowerOnHours          = $rel.PowerOnHours
            $smart.ReadErrorsTotal       = $rel.ReadErrorsTotal
            $smart.ReadErrorsUncorrected = $rel.ReadErrorsUncorrected
        }
    } catch {}
    return $smart
}

function Select-TargetDiskInteractive {
    $allDisks = @(Get-Disk | Sort-Object Number)
    $eligible = [System.Collections.Generic.List[object]]::new()

    Write-Host ""
    Write-Host "Connected Physical Disks (System / OS drives are automatically locked):" -ForegroundColor Cyan
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkGray

    foreach ($d in $allDisks) {
        $isProtected = Test-IsProtectedSystemDisk -DiskObject $d
        $mediaKind   = Get-DiskMediaKind -DiskNumber $d.Number
        $letters     = @((Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter }).DriveLetter) -join ','
        if (-not $letters) { $letters = 'None' }
        $sizeGiB     = [Math]::Round($d.Size / 1GB, 2)

        if ($isProtected) {
            Write-Host ("  [LOCKED] Disk #{0,-2} | {1,-28} | {2,7:N1} GiB | {3,-4} | {4,-3} | Drives: {5} (OS/System)" -f $d.Number, $d.FriendlyName, $sizeGiB, $d.BusType, $mediaKind, $letters) -ForegroundColor DarkGray
        } else {
            Write-Host ("  [READY ] Disk #{0,-2} | {1,-28} | {2,7:N1} GiB | {3,-4} | {4,-3} | Drives: {5}" -f $d.Number, $d.FriendlyName, $sizeGiB, $d.BusType, $mediaKind, $letters) -ForegroundColor Green
            $eligible.Add($d)
        }
    }
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkGray

    if ($eligible.Count -eq 0) {
        throw "No eligible non-system disks found."
    }

    $choice = Read-Host "Enter target Disk Number to triage (or press Enter to cancel)"
    if ([string]::IsNullOrWhiteSpace($choice)) { return $null }
    $parsedNum = -1
    if (-not [int]::TryParse($choice.Trim(), [ref]$parsedNum)) {
        throw "Invalid disk number: '$choice'."
    }
    $selected = $eligible | Where-Object { $_.Number -eq $parsedNum } | Select-Object -First 1
    if (-not $selected) {
        throw "Disk #$parsedNum is either locked (OS/System) or does not exist."
    }
    return $selected
}
