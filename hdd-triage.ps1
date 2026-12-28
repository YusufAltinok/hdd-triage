<#
.SYNOPSIS
    hdd-triage — Raw physical HDD surface latency scanner, interactive HTML map
    generator, and bad-sector quarantine partitioner for Windows.

.EXAMPLE
    .\hdd-triage.ps1
    Launches the interactive disk selector and runs a full read-only surface triage.

.EXAMPLE
    .\hdd-triage.ps1 -DiskNumber 2 -BufferGiB 15 -SkipPartitionPrompt

.EXAMPLE
    .\hdd-triage.ps1 -DiskNumber 2 -IsolateOnly -StartGiB 136 -EndGiB 931 -DriveLetter E -VolumeLabel Archive

.NOTES
    License: MIT
    Requires: Administrator privileges for raw physical disk access and partitioning.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [Nullable[int]]$DiskNumber = $null,

    [Parameter(Mandatory = $false)]
    [double]$StartGiB = 0,

    [Parameter(Mandatory = $false)]
    [double]$EndGiB = 0,

    [Parameter(Mandatory = $false)]
    [ValidateSet(0, 16, 32, 64, 128, 256)]
    [int]$CellSizeMB = 0,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 100)]
    [int]$BufferGiB = 10,

    [Parameter(Mandatory = $false)]
    [string]$OutputDir = (Get-Location).Path,

    [Parameter(Mandatory = $false)]
    [switch]$SkipPartitionPrompt,

    [Parameter(Mandatory = $false)]
    [switch]$IsolateOnly,

    [Parameter(Mandatory = $false)]
    [switch]$FullFormat,

    [Parameter(Mandatory = $false)]
    [string]$DriveLetter = '',

    [Parameter(Mandatory = $false)]
    [string]$VolumeLabel = 'HealthyHDD'
)

$ErrorActionPreference = 'Stop'

# Load modular components from src/
$srcDir = Join-Path $PSScriptRoot 'src'
foreach ($moduleFile in @(
    'RawDiskReader.ps1',
    'DiskChecks.ps1',
    'TriageMath.ps1',
    'HtmlReport.ps1',
    'SurfaceScanner.ps1',
    'Quarantine.ps1'
)) {
    . (Join-Path $srcDir $moduleFile)
}

# Run CLI workflow (skipped when dot-sourced by automated tests)
if ($MyInvocation.InvocationName -ne '.') {
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8

        if (-not (Test-IsAdministrator)) {
            throw "Administrator privileges are required. Open an elevated PowerShell (Run as Administrator) and re-run hdd-triage.ps1."
        }

        $targetDisk = $null
        if ($null -ne $DiskNumber) {
            $targetDisk = Get-Disk -Number $DiskNumber -ErrorAction Stop
            if (Test-IsProtectedSystemDisk -DiskObject $targetDisk) {
                throw "SAFETY ABORT: Disk #$DiskNumber is a protected System/Boot/OS drive and cannot be targeted."
            }
        } else {
            $targetDisk = Select-TargetDiskInteractive
            if (-not $targetDisk) {
                Write-Host "Cancelled." -ForegroundColor Yellow
                exit 0
            }
        }

        $mediaKind = Get-DiskMediaKind -DiskNumber $targetDisk.Number
        $isSsd     = ($mediaKind -eq 'SSD' -or $targetDisk.BusType -eq 'NVMe')
        if ($isSsd) {
            Write-Host ""
            Write-Host "[NOTICE] Selected disk (#$($targetDisk.Number): $($targetDisk.FriendlyName)) is detected as an SSD/NVMe." -ForegroundColor Yellow
            Write-Host "         Physical LBA quarantine partitioning only applies to mechanical HDDs (SSDs remap blocks via FTL)." -ForegroundColor Yellow
            Write-Host "         Read-only latency scanning is still allowed, but quarantine partitioning will be disabled." -ForegroundColor Yellow
        }

        if ($IsolateOnly) {
            if ($EndGiB -le $StartGiB) {
                throw "-IsolateOnly requires explicit -StartGiB and -EndGiB bounds (e.g., -StartGiB 136 -EndGiB 931)."
            }
            Invoke-QuarantinePartition -TargetDisk $targetDisk -CleanStartGiB $StartGiB -CleanEndGiB $EndGiB -TargetDriveLetter $DriveLetter -TargetLabel $VolumeLabel -UseFullFormat:$FullFormat
            exit 0
        }

        $diskGiB      = [Math]::Round($targetDisk.Size / 1GB, 2)
        $effectiveEnd = if ($EndGiB -gt 0) { [Math]::Min($diskGiB, $EndGiB) } else { $diskGiB }
        $spanGiB      = $effectiveEnd - $StartGiB
        $resolvedCell = if ($CellSizeMB -gt 0) { $CellSizeMB } else { Get-AutoCellSizeMB -SpanGiB $spanGiB }

        $res    = Invoke-SurfaceTriage -TargetDisk $targetDisk -ScanStartGiB $StartGiB -ScanEndGiB $effectiveEnd -ResolvedCellMB $resolvedCell -SafetyBufferGiB $BufferGiB -OutDir $OutputDir
        $triage = $res.Report.Triage

        Write-Host ""
        Write-Host "============================== TRIAGE SUMMARY ==============================" -ForegroundColor Cyan
        Write-Host ("  Scan Duration : {0} min" -f $res.Report.TotalMinutes)
        Write-Host ("  HTML Map      : {0}" -f $res.HtmlPath) -ForegroundColor Cyan
        Write-Host ("  JSON Report   : {0}" -f $res.JsonPath)
        Write-Host ("  Text Log      : {0}" -f $res.LogPath)

        if ($triage.IsFullyHealthy) {
            Write-Host "  Verdict       : FULLY HEALTHY (0 bad/critical sectors detected)" -ForegroundColor Green
        } else {
            Write-Host ("  Damaged Belts : {0}" -f (($triage.DamagedBelts | ForEach-Object { "$($_.StartGiB)-$($_.EndGiB) GiB (max $($_.MaxMs)ms)" }) -join ', ')) -ForegroundColor Red
            if ($triage.RecommendedSegment) {
                $rec = $triage.RecommendedSegment
                Write-Host ("  Recommended   : {0} - {1} GiB ({2} GiB clean, with {3} GiB safety buffer)" -f $rec.StartGiB, $rec.EndGiB, $rec.SizeGiB, $triage.BufferGiB) -ForegroundColor Green
                if ($triage.CleanSegments.Count -gt 1) {
                    $others = @($triage.CleanSegments | Select-Object -Skip 1 | ForEach-Object { "$($_.StartGiB)-$($_.EndGiB) GiB ($($_.SizeGiB) GiB)" }) -join ', '
                    Write-Host ("  Other Clean   : {0}" -f $others) -ForegroundColor DarkCyan
                }
            } else {
                Write-Host "  Verdict       : NO SAFE CONTIGUOUS RANGE FOUND — RETIRE THIS DRIVE" -ForegroundColor Red
            }
        }
        Write-Host "============================================================================" -ForegroundColor Cyan

        try { Start-Process -FilePath $res.HtmlPath -ErrorAction SilentlyContinue } catch {}

        if (-not $SkipPartitionPrompt -and -not $isSsd -and -not $triage.IsFullyHealthy -and $triage.RecommendedSegment) {
            Write-Host ""
            $ans = Read-Host "Apply quarantine partitioning using the recommended clean range ($($triage.RecommendedSegment.StartGiB)-$($triage.RecommendedSegment.EndGiB) GiB)? [y/N]"
            if ($ans -match '^(?i)y(es)?$') {
                Invoke-QuarantinePartition -TargetDisk $targetDisk -CleanStartGiB $triage.RecommendedSegment.StartGiB -CleanEndGiB $triage.RecommendedSegment.EndGiB -TargetDriveLetter $DriveLetter -TargetLabel $VolumeLabel -UseFullFormat:$FullFormat
            }
        }

        exit 0
    } catch {
        Write-Host ("[ERROR] " + $_.Exception.Message) -ForegroundColor Red
        exit 1
    }
}
