<#
.SYNOPSIS
    Confirmation-locked GPT quarantine partitioning and NTFS formatting for HDDs.
#>
function Invoke-QuarantinePartition {
    param(
        [Parameter(Mandatory = $true)]$TargetDisk,
        [Parameter(Mandatory = $true)][double]$CleanStartGiB,
        [Parameter(Mandatory = $true)][double]$CleanEndGiB,
        [Parameter(Mandatory = $false)][string]$TargetDriveLetter = '',
        [Parameter(Mandatory = $false)][string]$TargetLabel = 'HealthyHDD',
        [Parameter(Mandatory = $false)][switch]$UseFullFormat
    )

    $dNum = [int]$TargetDisk.Number
    $disk = Get-Disk -Number $dNum -ErrorAction Stop

    if (Test-IsProtectedSystemDisk -DiskObject $disk) {
        throw "SAFETY ABORT: Disk #$dNum is a protected System/Boot/OS drive!"
    }
    $mediaKind = Get-DiskMediaKind -DiskNumber $dNum
    if ($mediaKind -eq 'SSD' -or $disk.BusType -eq 'NVMe') {
        throw "SAFETY ABORT: Disk #$dNum is an SSD/NVMe. Physical LBA quarantine partitioning only works on mechanical HDDs."
    }

    $diskGiB    = [Math]::Round($disk.Size / 1GB, 2)
    $maxSafeEnd = [Math]::Floor(($disk.Size - 256MB) / 1GB)
    $startGiB   = [Math]::Floor([Math]::Max(0, $CleanStartGiB))
    $endGiB     = [Math]::Floor([Math]::Min($maxSafeEnd, $CleanEndGiB))
    $sizeGiB    = $endGiB - $startGiB
    if ($sizeGiB -lt 8) {
        throw "Clean partition size ($sizeGiB GiB) is too small (minimum 8 GiB)."
    }

    $tailGiB = [Math]::Round($diskGiB - $endGiB, 2)

    Write-Host ""
    Write-Host "======================== QUARANTINE PARTITION PREVIEW ========================" -ForegroundColor Yellow
    Write-Host ("  Target Disk        : Disk #{0} ({1} | {2} | {3:N2} GiB)" -f $dNum, $disk.FriendlyName, $disk.BusType, $diskGiB)
    Write-Host ("  Front Quarantine   : 0.00 - {0:N2} GiB (Unallocated)" -f $startGiB) -ForegroundColor Red
    Write-Host ("  New Clean Partition: {0:N2} - {1:N2} GiB ({2:N2} GiB NTFS, Label='{3}')" -f $startGiB, $endGiB, $sizeGiB, $TargetLabel) -ForegroundColor Green
    Write-Host ("  Tail Quarantine    : {0:N2} - {1:N2} GiB (Unallocated)" -f $endGiB, $diskGiB) -ForegroundColor Red
    Write-Host ("  Format Mode        : {0}" -f $(if ($UseFullFormat) { 'FULL FORMAT (Zero-fill, slow)' } else { 'QUICK FORMAT (~5 sec)' }))
    Write-Host "==============================================================================" -ForegroundColor Yellow
    Write-Host "WARNING: ALL EXISTING PARTITIONS AND DATA ON DISK #$dNum WILL BE PERMANENTLY ERASED!" -ForegroundColor Red

    $expectedConfirm = "QUARANTINE DISK $dNum"
    $typed = Read-Host "Type '$expectedConfirm' exactly to proceed (anything else aborts)"
    if ($typed -cne $expectedConfirm) {
        Write-Host "[ABORTED] Confirmation mismatch. No changes were made to Disk #$dNum." -ForegroundColor Yellow
        return
    }

    Write-Host "[1/4] Removing existing data partitions on Disk #$dNum..." -ForegroundColor Cyan
    $oldParts = @(Get-Partition -DiskNumber $dNum -ErrorAction SilentlyContinue | Where-Object { $_.Type -ne 'Reserved' })
    foreach ($op in $oldParts) {
        Remove-Partition -DiskNumber $dNum -PartitionNumber $op.PartitionNumber -Confirm:$false
    }

    if ((Get-Disk -Number $dNum).PartitionStyle -ne 'GPT') {
        Initialize-Disk -Number $dNum -PartitionStyle GPT -ErrorAction SilentlyContinue
    }

    Write-Host "[2/4] Creating isolated GPT partition ($startGiB - $endGiB GiB)..." -ForegroundColor Cyan
    $sizeBytes  = [uint64]($sizeGiB * 1GB)
    $partParams = @{ DiskNumber = $dNum; Size = $sizeBytes }
    if (-not [string]::IsNullOrWhiteSpace($TargetDriveLetter)) {
        $partParams['DriveLetter'] = $TargetDriveLetter.Trim().Substring(0, 1).ToUpperInvariant()
    } else {
        $partParams['AssignDriveLetter'] = $true
    }

    $createdPart = $null
    if ($startGiB -gt 0) {
        $offsetBytes = [uint64]($startGiB * 1GB)
        try {
            $partParamsWithOffset = $partParams.Clone()
            $partParamsWithOffset['Offset'] = $offsetBytes
            $createdPart = New-Partition @partParamsWithOffset
        } catch {
            Write-Host "  Direct offset fallback: creating temporary $startGiB GiB spacer..." -ForegroundColor DarkYellow
            $spacer      = New-Partition -DiskNumber $dNum -Size $offsetBytes
            $createdPart = New-Partition @partParams
            Remove-Partition -DiskNumber $dNum -PartitionNumber $spacer.PartitionNumber -Confirm:$false
        }
    } else {
        $createdPart = New-Partition @partParams
    }

    $assignedLetter = [string]$createdPart.DriveLetter
    if ([string]::IsNullOrWhiteSpace($assignedLetter)) {
        throw "Partition created but no drive letter was assigned."
    }

    Write-Host "[3/4] Formatting ${assignedLetter}: as NTFS ('$TargetLabel')..." -ForegroundColor Cyan
    if ($UseFullFormat) {
        & format.com "${assignedLetter}:" /FS:NTFS "/V:$TargetLabel" /P:0 /X /Y
        if ($LASTEXITCODE -ne 0) {
            throw "format.com exited with code $LASTEXITCODE"
        }
    } else {
        Format-Volume -DriveLetter $assignedLetter -FileSystem NTFS -NewFileSystemLabel $TargetLabel -Confirm:$false | Out-Null
    }

    Write-Host "[4/4] Disabling Windows Search background indexing on ${assignedLetter}:..." -ForegroundColor Cyan
    try {
        $wmiVol = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter = '${assignedLetter}:'" -ErrorAction SilentlyContinue
        if ($wmiVol -and $wmiVol.IndexingEnabled) {
            Set-CimInstance -InputObject $wmiVol -Property @{ IndexingEnabled = $false } -ErrorAction SilentlyContinue
        }
    } catch {}

    $volInfo = [System.IO.DriveInfo]::new($assignedLetter)
    Write-Host ""
    Write-Host ("[QUARANTINE_COMPLETE] Drive {0}: ('{1}') is ready! Free: {2:N2} GiB | Front Quarantine: {3:N1} GiB | Tail Quarantine: {4:N1} GiB" -f $assignedLetter, $volInfo.VolumeLabel, ($volInfo.AvailableFreeSpace / 1GB), $startGiB, $tailGiB) -ForegroundColor Green
}
