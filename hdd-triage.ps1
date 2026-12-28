<#
.SYNOPSIS
    hdd-triage — Raw physical surface latency scanner, interactive HTML map generator,
    and bad-sector quarantine partitioner for aging Windows HDDs.

.DESCRIPTION
    Measures true physical platter read latency on Windows HDDs using direct unbuffered
    Win32 I/O (GENERIC_READ + FILE_FLAG_NO_BUFFERING + page-aligned VirtualAlloc).
    Detects not only unreadable bad sectors, but also severely degraded/slow sectors
    (>250 ms) that Windows Full Format silently passes over.

    Features:
      - Zero external dependencies (single PowerShell script + inline Win32 C# reader)
      - System/boot/OS-drive hard protection locks
      - Smart crater skipping, USB bridge cooldown, and automatic USB reconnect recovery
      - Self-contained offline HTML5 Canvas interactive surface latency map
      - Automatic calculation of the largest contiguous healthy LBA range (with safety buffer)
      - Optional quarantine partitioning leaving damaged zones Unallocated (HDD-only)

.PARAMETER DiskNumber
    Physical disk number to scan (e.g. 2). If omitted, displays a safe interactive menu
    of eligible non-system disks.

.PARAMETER StartGiB
    Optional scan start offset in GiB (default: 0).

.PARAMETER EndGiB
    Optional scan end offset in GiB (default: full disk capacity).

.PARAMETER CellSizeMB
    Visual grid cell size in MiB (must divide 1024 evenly: 16, 32, 64, 128, or 256).
    If 0 (default), automatically scales based on disk capacity.

.PARAMETER BufferGiB
    Safety padding in GiB added before and after every damaged/critical belt when
    calculating the recommended clean partition range (default: 10).

.PARAMETER OutputDir
    Directory where HTML map, JSON report, and log files are saved (default: current directory).

.PARAMETER SkipPartitionPrompt
    Run read-only surface triage only; do not offer quarantine partitioning at the end.

.PARAMETER IsolateOnly
    Skip scanning and jump directly to quarantine partitioning using explicit
    -DiskNumber, -StartGiB, and -EndGiB bounds.

.PARAMETER FullFormat
    When quarantine partitioning is executed, run a full zero-fill format (format.com /P:0)
    instead of Quick Format.

.PARAMETER DriveLetter
    Drive letter to assign to the newly created healthy partition (default: next available
    or user-chosen during prompt).

.PARAMETER VolumeLabel
    NTFS volume label for the new healthy partition (default: HealthyHDD).

.EXAMPLE
    .\hdd-triage.ps1
    Launches the interactive disk selector and runs a full read-only surface triage.

.EXAMPLE
    .\hdd-triage.ps1 -DiskNumber 2 -BufferGiB 15 -SkipPartitionPrompt
    Scans Disk #2 read-only, generates the HTML latency map, and calculates safe bounds
    with a 15 GiB safety buffer around any damaged belt.

.EXAMPLE
    .\hdd-triage.ps1 -DiskNumber 2 -IsolateOnly -StartGiB 136 -EndGiB 931 -DriveLetter E -VolumeLabel Archive
    Quarantines 0-136 GiB and tail as Unallocated, creating a clean NTFS partition on E:.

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

#region Embedded Win32 Unbuffered Raw Disk Reader
if (-not ('HddTriageRawReader' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

public sealed class HddTriageRawReader : IDisposable {
    private const uint GENERIC_READ = 0x80000000;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_FLAG_NO_BUFFERING = 0x20000000;

    private const uint MEM_COMMIT = 0x1000;
    private const uint MEM_RESERVE = 0x2000;
    private const uint MEM_RELEASE = 0x8000;
    private const uint PAGE_READWRITE = 0x04;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFilePointerEx(
        IntPtr hFile,
        long liDistanceToMove,
        out long lpNewFilePointer,
        uint dwMoveMethod);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(
        IntPtr hFile,
        IntPtr lpBuffer,
        uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead,
        IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr VirtualAlloc(
        IntPtr lpAddress,
        UIntPtr dwSize,
        uint flAllocationType,
        uint flProtect);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool VirtualFree(
        IntPtr lpAddress,
        UIntPtr dwSize,
        uint dwFreeType);

    private IntPtr _handle = new IntPtr(-1);
    private IntPtr _buffer = IntPtr.Zero;

    public HddTriageRawReader(uint blockSizeBytes) {
        _buffer = VirtualAlloc(IntPtr.Zero, (UIntPtr)blockSizeBytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (_buffer == IntPtr.Zero) {
            throw new InvalidOperationException("VirtualAlloc failed with Win32 error " + Marshal.GetLastWin32Error());
        }
    }

    public void OpenReadOnly(int diskNumber) {
        CloseDisk();
        string path = @"\\.\PhysicalDrive" + diskNumber;
        _handle = CreateFileW(
            path,
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            IntPtr.Zero,
            OPEN_EXISTING,
            FILE_FLAG_NO_BUFFERING,
            IntPtr.Zero);
        if (_handle == new IntPtr(-1)) {
            int err = Marshal.GetLastWin32Error();
            throw new InvalidOperationException("Failed to open " + path + " read-only (Win32 Error " + err + ").");
        }
    }

    public bool ReadBlock(long byteOffset, uint bytesToRead, out double elapsedMs, out int win32Error) {
        long newPos;
        if (!SetFilePointerEx(_handle, byteOffset, out newPos, 0)) {
            win32Error = Marshal.GetLastWin32Error();
            elapsedMs = 0;
            return false;
        }
        Stopwatch sw = Stopwatch.StartNew();
        uint bytesRead;
        bool ok = ReadFile(_handle, _buffer, bytesToRead, out bytesRead, IntPtr.Zero);
        sw.Stop();
        elapsedMs = sw.Elapsed.TotalMilliseconds;
        if (!ok) {
            win32Error = Marshal.GetLastWin32Error();
            return false;
        }
        if (bytesRead != bytesToRead) {
            win32Error = -2;
            return false;
        }
        win32Error = 0;
        return true;
    }

    public void CloseDisk() {
        if (_handle != new IntPtr(-1) && _handle != IntPtr.Zero) {
            CloseHandle(_handle);
            _handle = new IntPtr(-1);
        }
    }

    public void Dispose() {
        CloseDisk();
        if (_buffer != IntPtr.Zero) {
            VirtualFree(_buffer, UIntPtr.Zero, MEM_RELEASE);
            _buffer = IntPtr.Zero;
        }
    }
}
"@
}
#endregion

#region Core Helper & Analysis Functions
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

function Get-AutoCellSizeMB {
    param([Parameter(Mandatory = $true)][double]$SpanGiB)
    if ($SpanGiB -le 300)  { return 16 }
    if ($SpanGiB -le 600)  { return 32 }
    if ($SpanGiB -le 1500) { return 64 }
    if ($SpanGiB -le 3000) { return 128 }
    return 256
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

function Find-OptimalSafeRange {
    <#
    .SYNOPSIS
        Computes damaged belts and the largest contiguous healthy GiB segment(s)
        after applying a safety buffer around every bad/critical/heavily-weak row.
    #>
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $false)][int]$BufferGiB = 10,
        [Parameter(Mandatory = $false)][double]$MinSegmentGiB = 16.0
    )

    $sorted = @($Rows | Sort-Object { [double]$_.StartGiB })
    if ($sorted.Count -eq 0) {
        return [ordered]@{
            TotalScannedGiB    = 0
            DamagedBelts       = @()
            CleanSegments      = @()
            RecommendedSegment = $null
            IsFullyHealthy     = $false
        }
    }

    $unsafeMask = New-Object bool[] $sorted.Count
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $r = $sorted[$i]
        if ([int]$r.BadCells -gt 0 -or [int]$r.CritCells -gt 0 -or [int]$r.WeakCells -ge 3) {
            $unsafeMask[$i] = $true
        }
    }

    # Build contiguous damaged belts (merging rows separated by <= 2 GiB for concise reporting)
    $damagedBelts = [System.Collections.Generic.List[object]]::new()
    $bIdx = 0
    while ($bIdx -lt $sorted.Count) {
        if (-not $unsafeMask[$bIdx]) { $bIdx++; continue }
        $beltStart = [double]$sorted[$bIdx].StartGiB
        $beltEnd   = [double]$sorted[$bIdx].EndGiB
        $badSum    = [int]$sorted[$bIdx].BadCells
        $critSum   = [int]$sorted[$bIdx].CritCells
        $maxMs     = [double]$sorted[$bIdx].MaxMs
        $j = $bIdx + 1
        while ($j -lt $sorted.Count) {
            if ($unsafeMask[$j]) {
                $beltEnd = [double]$sorted[$j].EndGiB
                $badSum  += [int]$sorted[$j].BadCells
                $critSum += [int]$sorted[$j].CritCells
                if ([double]$sorted[$j].MaxMs -gt $maxMs) { $maxMs = [double]$sorted[$j].MaxMs }
                $j++
            } elseif (($j + 1 -lt $sorted.Count -and $unsafeMask[$j + 1]) -or ($j + 2 -lt $sorted.Count -and $unsafeMask[$j + 2])) {
                $j++
            } else {
                break
            }
        }
        $damagedBelts.Add([ordered]@{
            StartGiB  = [Math]::Round($beltStart, 2)
            EndGiB    = [Math]::Round($beltEnd, 2)
            BadCells  = $badSum
            CritCells = $critSum
            MaxMs     = [Math]::Round($maxMs, 1)
        })
        $bIdx = $j
    }

    # Apply quarantine safety buffer around every unsafe row
    $quarantineMask = New-Object bool[] $sorted.Count
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        if ($unsafeMask[$i]) {
            $uStart = [double]$sorted[$i].StartGiB - $BufferGiB
            $uEnd   = [double]$sorted[$i].EndGiB + $BufferGiB
            for ($k = 0; $k -lt $sorted.Count; $k++) {
                if ([double]$sorted[$k].EndGiB -gt $uStart -and [double]$sorted[$k].StartGiB -lt $uEnd) {
                    $quarantineMask[$k] = $true
                }
            }
        }
    }

    # Extract contiguous clean segments
    $cleanSegments = [System.Collections.Generic.List[object]]::new()
    $cIdx = 0
    while ($cIdx -lt $sorted.Count) {
        if ($quarantineMask[$cIdx]) { $cIdx++; continue }
        $segStart = [double]$sorted[$cIdx].StartGiB
        $segEnd   = [double]$sorted[$cIdx].EndGiB
        $k = $cIdx + 1
        while ($k -lt $sorted.Count -and -not $quarantineMask[$k]) {
            # Ensure physical contiguity between rows
            if ([Math]::Abs([double]$sorted[$k].StartGiB - $segEnd) -gt 0.05) { break }
            $segEnd = [double]$sorted[$k].EndGiB
            $k++
        }
        $segSize = [Math]::Round($segEnd - $segStart, 2)
        if ($segSize -ge $MinSegmentGiB) {
            $cleanSegments.Add([ordered]@{
                StartGiB = [Math]::Round($segStart, 2)
                EndGiB   = [Math]::Round($segEnd, 2)
                SizeGiB  = $segSize
            })
        }
        $cIdx = $k
    }

    $orderedClean = @($cleanSegments | Sort-Object { [double]$_.SizeGiB } -Descending)
    $recommended  = if ($orderedClean.Count -gt 0) { $orderedClean[0] } else { $null }
    $totalScanned = [Math]::Round(([double]$sorted[$sorted.Count - 1].EndGiB - [double]$sorted[0].StartGiB), 2)

    return [ordered]@{
        TotalScannedGiB    = $totalScanned
        BufferGiB          = $BufferGiB
        DamagedBelts       = @($damagedBelts)
        CleanSegments      = $orderedClean
        RecommendedSegment = $recommended
        IsFullyHealthy     = ($damagedBelts.Count -eq 0)
    }
}

function New-SurfaceMapHtml {
    param(
        [Parameter(Mandatory = $true)]$ReportObject
    )

    $jsonInline = $ReportObject | ConvertTo-Json -Depth 6 -Compress
    $safeModel  = [System.Net.WebUtility]::HtmlEncode([string]$ReportObject.DiskModel)
    $scanMin    = $ReportObject.TotalMinutes
    $cellMB     = $ReportObject.CellSizeMB
    $diskGiB    = $ReportObject.DiskSizeGiB

    $html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>hdd-triage — Surface Latency Map ($safeModel)</title>
<style>
  :root {
    --bg: #0b1120;
    --panel: #131c31;
    --border: #24324d;
    --text: #e2e8f0;
    --muted: #94a3b8;
    --accent: #38bdf8;
    --ok: #22c55e;
    --norm: #14b8a6;
    --weak: #eab308;
    --crit: #f97316;
    --bad: #ef4444;
    --skip: #7f1d1d;
  }
  * { box-sizing: border-box; }
  body { background: var(--bg); color: var(--text); font-family: 'Segoe UI', system-ui, -apple-system, sans-serif; margin: 24px; line-height: 1.45; }
  h1 { font-size: 21px; margin: 0 0 6px 0; color: var(--accent); letter-spacing: -0.01em; }
  .sub { color: var(--muted); font-size: 13px; margin-bottom: 18px; }
  .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(165px, 1fr)); gap: 10px; margin-bottom: 16px; }
  .kpi { background: var(--panel); border: 1px solid var(--border); border-radius: 10px; padding: 12px 14px; }
  .kpi .l { font-size: 12px; color: var(--muted); }
  .kpi .v { font-size: 20px; font-weight: 700; margin-top: 3px; }
  .verdict { background: var(--panel); border: 1px solid #10b981; border-left: 4px solid #10b981; border-radius: 10px; padding: 14px 16px; margin-bottom: 16px; font-size: 13.5px; }
  .verdict.warn { border-color: var(--crit); border-left-color: var(--crit); }
  .verdict.danger { border-color: var(--bad); border-left-color: var(--bad); }
  .toolbar { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; background: var(--panel); border: 1px solid var(--border); padding: 12px 16px; border-radius: 10px; margin-bottom: 16px; }
  .legend { display: flex; flex-wrap: wrap; gap: 12px; font-size: 12.5px; }
  .leg-item { display: flex; align-items: center; gap: 6px; }
  .box { width: 13px; height: 13px; border-radius: 2px; display: inline-block; }
  .controls { display: flex; gap: 8px; }
  button { background: #1e293b; color: var(--text); border: 1px solid #334155; border-radius: 6px; padding: 6px 12px; font-size: 12.5px; cursor: pointer; }
  button.active, button:hover { background: #0284c7; border-color: #38bdf8; color: #fff; }
  .map-wrap { background: var(--panel); border: 1px solid var(--border); border-radius: 10px; padding: 16px; overflow-x: auto; }
  canvas { display: block; cursor: crosshair; image-rendering: pixelated; }
  #tip { position: fixed; pointer-events: none; display: none; background: #020617; border: 1px solid #475569; color: #f8fafc; padding: 9px 11px; border-radius: 7px; font-size: 12px; z-index: 99; box-shadow: 0 10px 26px rgba(0,0,0,0.6); max-width: 300px; }
</style>
</head>
<body>
<h1>hdd-triage — Physical Surface Latency Map</h1>
<div class="sub">Drive: <strong>$safeModel</strong> ($diskGiB GiB) &nbsp;|&nbsp; Cell Resolution: <strong>$cellMB MiB</strong> &nbsp;|&nbsp; Mode: Unbuffered Read-Only (<code>NO_BUFFERING</code>) &nbsp;|&nbsp; Scan Time: <strong>$scanMin min</strong></div>

<div class="kpis" id="kpis"></div>
<div class="verdict" id="verdict"></div>

<div class="toolbar">
  <div class="legend">
    <div class="leg-item"><span class="box" style="background:#22c55e"></span> &lt;25 ms (Excellent)</div>
    <div class="leg-item"><span class="box" style="background:#14b8a6"></span> 25–75 ms (Normal)</div>
    <div class="leg-item"><span class="box" style="background:#eab308"></span> 75–250 ms (Weak / Retry)</div>
    <div class="leg-item"><span class="box" style="background:#f97316"></span> &gt;250 ms (Critical Slow)</div>
    <div class="leg-item"><span class="box" style="background:#ef4444"></span> Bad Sector (I/O Error)</div>
    <div class="leg-item"><span class="box" style="background:#7f1d1d"></span> Crater Protected (Skipped)</div>
    <div class="leg-item"><span class="box" style="background:transparent;border:2px solid #38bdf8"></span> Recommended Safe Zone</div>
  </div>
  <div class="controls">
    <button id="btnAll" class="active">All Blocks</button>
    <button id="btnIssues">Highlight Issues Only</button>
  </div>
</div>

<div class="map-wrap">
  <canvas id="mapCanvas"></canvas>
</div>
<div id="tip"></div>

<script>
const report = $jsonInline;
const COLORS = {
  EXCELLENT: '#22c55e',
  NORMAL: '#14b8a6',
  WEAK_SLOW: '#eab308',
  CRITICAL_SLOW: '#f97316',
  BAD: '#ef4444',
  CRATER_SKIPPED: '#7f1d1d'
};
const LABELS = {
  EXCELLENT: 'Excellent (<25 ms)',
  NORMAL: 'Normal (25-75 ms)',
  WEAK_SLOW: 'Weak / Read-Retry (75-250 ms)',
  CRITICAL_SLOW: 'Critical Slow (>250 ms)',
  BAD: 'BAD SECTOR (I/O Error)',
  CRATER_SKIPPED: 'Crater Protection (Skipped)'
};

const flatCells = [];
const counts = { EXCELLENT: 0, NORMAL: 0, WEAK_SLOW: 0, CRITICAL_SLOW: 0, BAD: 0, CRATER_SKIPPED: 0 };

(report.Rows || []).forEach(r => {
  (r.Cells || []).forEach(c => {
    counts[c.Status] = (counts[c.Status] || 0) + 1;
    flatCells.push({
      startGiB: c.StartMiB / 1024,
      endGiB: c.EndMiB / 1024,
      startMiB: c.StartMiB,
      endMiB: c.EndMiB,
      status: c.Status,
      maxMs: c.MaxMs,
      avgMs: c.AvgMs,
      err: c.Win32Err || 0,
      rowSpeed: r.SpeedMiBs
    });
  });
});

// Render KPIs
const kpisEl = document.getElementById('kpis');
const totalCells = flatCells.length || 1;
const healthyPct = (((counts.EXCELLENT + counts.NORMAL) / totalCells) * 100).toFixed(2);
const smartInfo = report.SmartAfter && report.SmartAfter.Available
  ? ((report.SmartAfter.Temperature ?? '-') + ' \u00B0C / ' + (report.SmartAfter.PowerOnHours ?? '-') + ' h')
  : 'N/A';

[
  { l: 'Healthy Surface (<75 ms)', v: healthyPct + '% (' + (counts.EXCELLENT + counts.NORMAL) + ')', c: '#22c55e' },
  { l: 'Weak / Retry (75-250 ms)', v: counts.WEAK_SLOW + ' blocks', c: '#eab308' },
  { l: 'Critical Slow (>250 ms)', v: counts.CRITICAL_SLOW + ' blocks', c: '#f97316' },
  { l: 'Bad / Crater Skipped', v: (counts.BAD + counts.CRATER_SKIPPED) + ' blocks', c: '#ef4444' },
  { l: 'S.M.A.R.T. Temp / Hours', v: smartInfo, c: '#38bdf8' }
].forEach(k => {
  const d = document.createElement('div');
  d.className = 'kpi';
  d.innerHTML = '<div class="l">' + k.l + '</div><div class="v" style="color:' + k.c + '">' + k.v + '</div>';
  kpisEl.appendChild(d);
});

// Render Triage Verdict
const verdictEl = document.getElementById('verdict');
const rec = report.Triage ? report.Triage.RecommendedSegment : null;
const belts = (report.Triage && report.Triage.DamagedBelts) ? report.Triage.DamagedBelts : [];
if (report.Triage && report.Triage.IsFullyHealthy) {
  verdictEl.innerHTML = '<strong>Triage Verdict: FULLY HEALTHY</strong> — Zero bad or critical slow sectors detected across ' + report.Triage.TotalScannedGiB + ' GiB. No quarantine needed.';
} else if (rec) {
  verdictEl.classList.add('warn');
  const beltList = belts.map(b => b.StartGiB + '–' + b.EndGiB + ' GiB (max ' + b.MaxMs + ' ms)').join(', ');
  verdictEl.innerHTML = '<strong>Triage Verdict: QUARANTINE RECOMMENDED</strong><br>' +
    '<strong>Damaged / Critical Belts:</strong> ' + beltList + '<br>' +
    '<strong>Recommended Clean Partition (with ' + report.Triage.BufferGiB + ' GiB safety buffer):</strong> ' +
    '<span style="color:#38bdf8;font-weight:700">' + rec.StartGiB + ' – ' + rec.EndGiB + ' GiB (' + rec.SizeGiB + ' GiB usable)</span>';
} else {
  verdictEl.classList.add('danger');
  verdictEl.innerHTML = '<strong>Triage Verdict: UNSAFE FOR REUSE</strong> — No sufficiently large contiguous healthy region found. Retire this drive.';
}

// Render HTML5 Canvas Grid
const canvas = document.getElementById('mapCanvas');
const ctx = canvas.getContext('2d');
const COLS = 64;
const CELL_W = 14;
const CELL_H = 10;
const GAP = 2;
const ROWS = Math.max(1, Math.ceil(flatCells.length / COLS));

canvas.width  = COLS * (CELL_W + GAP) + GAP;
canvas.height = ROWS * (CELL_H + GAP) + GAP;

let issuesOnly = false;

function drawMap() {
  ctx.fillStyle = '#0b1120';
  ctx.fillRect(0, 0, canvas.width, canvas.height);

  for (let i = 0; i < flatCells.length; i++) {
    const c = flatCells[i];
    const col = i % COLS;
    const row = Math.floor(i / COLS);
    const x = GAP + col * (CELL_W + GAP);
    const y = GAP + row * (CELL_H + GAP);

    const isIssue = (c.status === 'WEAK_SLOW' || c.status === 'CRITICAL_SLOW' || c.status === 'BAD' || c.status === 'CRATER_SKIPPED');
    if (issuesOnly && !isIssue) {
      ctx.fillStyle = '#182235';
    } else {
      ctx.fillStyle = COLORS[c.status] || '#64748b';
    }
    ctx.fillRect(x, y, CELL_W, CELL_H);

    // Subtle top accent border on blocks inside the recommended safe partition range
    if (rec && c.startGiB >= rec.StartGiB && c.endGiB <= rec.EndGiB + 0.05) {
      ctx.fillStyle = 'rgba(56, 189, 248, 0.35)';
      ctx.fillRect(x, y, CELL_W, 2);
    }
  }
}

drawMap();

document.getElementById('btnAll').onclick = () => {
  issuesOnly = false;
  document.getElementById('btnAll').classList.add('active');
  document.getElementById('btnIssues').classList.remove('active');
  drawMap();
};
document.getElementById('btnIssues').onclick = () => {
  issuesOnly = true;
  document.getElementById('btnIssues').classList.add('active');
  document.getElementById('btnAll').classList.remove('active');
  drawMap();
};

const tip = document.getElementById('tip');
canvas.addEventListener('mousemove', (e) => {
  const rect = canvas.getBoundingClientRect();
  const mx = (e.clientX - rect.left) * (canvas.width / rect.width);
  const my = (e.clientY - rect.top) * (canvas.height / rect.height);
  const col = Math.floor((mx - GAP) / (CELL_W + GAP));
  const row = Math.floor((my - GAP) / (CELL_H + GAP));
  const idx = row * COLS + col;
  if (col >= 0 && col < COLS && idx >= 0 && idx < flatCells.length) {
    const c = flatCells[idx];
    const inSafe = rec && c.startGiB >= rec.StartGiB && c.endGiB <= rec.EndGiB + 0.05;
    tip.style.display = 'block';
    tip.style.left = Math.min(window.innerWidth - 310, e.clientX + 14) + 'px';
    tip.style.top  = Math.min(window.innerHeight - 150, e.clientY + 14) + 'px';
    tip.innerHTML =
      '<strong>Range:</strong> ' + c.startGiB.toFixed(2) + ' – ' + c.endGiB.toFixed(2) + ' GiB (' + c.startMiB + '–' + c.endMiB + ' MiB)<br>' +
      '<strong>Status:</strong> ' + (LABELS[c.status] || c.status) + '<br>' +
      (c.maxMs >= 0 ? '<strong>Max Latency:</strong> ' + c.maxMs + ' ms (Avg: ' + c.avgMs + ' ms)<br>' : '') +
      '<strong>Row Read Speed:</strong> ' + c.rowSpeed + ' MiB/s' +
      (c.err ? '<br><strong>Win32 Error:</strong> ' + c.err : '') +
      (inSafe ? '<br><span style="color:#38bdf8">Inside Recommended Safe Zone</span>' : '');
  } else {
    tip.style.display = 'none';
  }
});
canvas.addEventListener('mouseleave', () => { tip.style.display = 'none'; });
</script>
</body>
</html>
"@
    return $html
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

    # Hard safety locks
    if (Test-IsProtectedSystemDisk -DiskObject $disk) {
        throw "SAFETY ABORT: Disk #$dNum is a protected System/Boot/OS drive!"
    }
    $mediaKind = Get-DiskMediaKind -DiskNumber $dNum
    if ($mediaKind -eq 'SSD' -or $disk.BusType -eq 'NVMe') {
        throw "SAFETY ABORT: Disk #$dNum is an SSD/NVMe. Physical LBA quarantine partitioning only works on mechanical HDDs (SSDs remap LBAs dynamically via FTL wear-leveling)."
    }

    $diskGiB    = [Math]::Round($disk.Size / 1GB, 2)
    $maxSafeEnd = [Math]::Floor(($disk.Size - 256MB) / 1GB)
    $startGiB   = [Math]::Floor([Math]::Max(0, $CleanStartGiB))
    $endGiB     = [Math]::Floor([Math]::Min($maxSafeEnd, $CleanEndGiB))
    $sizeGiB   = $endGiB - $startGiB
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
    $sizeBytes = [uint64]($sizeGiB * 1GB)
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

function Invoke-SurfaceTriage {
    param(
        [Parameter(Mandatory = $true)]$TargetDisk,
        [Parameter(Mandatory = $true)][double]$ScanStartGiB,
        [Parameter(Mandatory = $true)][double]$ScanEndGiB,
        [Parameter(Mandatory = $true)][int]$ResolvedCellMB,
        [Parameter(Mandatory = $true)][int]$SafetyBufferGiB,
        [Parameter(Mandatory = $true)][string]$OutDir
    )

    $dNum       = [int]$TargetDisk.Number
    $diskModel  = [string]$TargetDisk.FriendlyName
    $diskSerial = [string]$TargetDisk.SerialNumber
    $diskBus    = [string]$TargetDisk.BusType
    $diskGiB    = [Math]::Round($TargetDisk.Size / 1GB, 2)

    $MB         = [int64]1048576
    $GB         = [int64]1073741824
    $CELL_BYTES = [int64]($ResolvedCellMB * $MB)
    $diskMaxAl  = [int64]([Math]::Floor($TargetDisk.Size / $MB) * $MB)

    $startBytes = [int64]([Math]::Floor(($ScanStartGiB * $GB) / $MB) * $MB)
    $endBytes   = if ($ScanEndGiB -gt 0) {
        [Math]::Min($diskMaxAl, [int64]([Math]::Floor(($ScanEndGiB * $GB) / $MB) * $MB))
    } else {
        $diskMaxAl
    }
    if ($endBytes -le $startBytes) {
        throw "Invalid scan range: StartGiB ($ScanStartGiB) must be less than EndGiB ($ScanEndGiB)."
    }

    $logPath  = Join-Path $OutDir "scan-disk$dNum.log"
    $jsonPath = Join-Path $OutDir "scan-report-disk$dNum.json"
    $htmlPath = Join-Path $OutDir "surface-map-disk$dNum.html"

    Write-Utf8NoBom -Path $logPath -Content ("[$( (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') )] hdd-triage started on Disk #$dNum ($diskModel, $diskGiB GiB)`n")

    $smartBefore = Read-DiskSmartSummary -DiskNumber $dNum
    $totalRows   = [int][Math]::Ceiling(($endBytes - $startBytes) / $GB)

    Write-Host ""
    Write-Host "================================================================================" -ForegroundColor Cyan
    Write-Host ("  hdd-triage — Unbuffered Read-Only Surface Latency Scan (Disk #{0})" -f $dNum) -ForegroundColor Cyan
    Write-Host ("  Model: {0} | Bus: {1} | Range: {2:N2} - {3:N2} GiB | Cell: {4} MiB" -f $diskModel, $diskBus, ($startBytes / 1GB), ($endBytes / 1GB), $ResolvedCellMB) -ForegroundColor Cyan
    Write-Host "================================================================================" -ForegroundColor Cyan
    Write-Host "Legend: [█ <25ms] [▓ 25-75ms] [▒ 75-250ms Weak] [░ >250ms Critical] [X Bad Sector] [! Crater Skip]" -ForegroundColor Gray
    Write-Host ""

    $scanner   = [HddTriageRawReader]::new([uint32]$MB)
    $allRows   = [System.Collections.Generic.List[object]]::new()
    $scanStart = Get-Date
    $rowsDone  = 0

    try {
        $scanner.OpenReadOnly($dNum)
        $curRowStart = $startBytes

        while ($curRowStart -lt $endBytes) {
            $curRowEnd  = [Math]::Min($curRowStart + $GB, $endBytes)
            $gbStartIdx = [Math]::Round($curRowStart / 1GB, 2)
            $gbEndIdx   = [Math]::Round($curRowEnd / 1GB, 2)

            Write-Host ("[{0,6:N1}-{1,6:N1} GiB] [" -f $gbStartIdx, $gbEndIdx) -NoNewline

            $cells             = [System.Collections.Generic.List[object]]::new()
            $rowBytesRead      = [int64]0
            $rowReadTimeMs     = [double]0.0
            $rowMaxMs          = [double]0.0
            $rowBadCells       = 0
            $rowStalledCells   = 0
            $rowWeakCells      = 0
            $rowCritCells      = 0
            $craterSkipped     = $false
            $usbFastFailStreak = 0

            $cellStart = $curRowStart
            while ($cellStart -lt $curRowEnd) {
                $cellEnd = [Math]::Min($cellStart + $CELL_BYTES, $curRowEnd)

                if ($craterSkipped) {
                    Write-Host "!" -ForegroundColor DarkRed -NoNewline
                    $cells.Add([ordered]@{
                        StartMiB = [int64]($cellStart / $MB)
                        EndMiB   = [int64]($cellEnd / $MB)
                        Status   = 'CRATER_SKIPPED'
                        MaxMs    = -1
                        AvgMs    = -1
                        Win32Err = 0
                    })
                    $cellStart = $cellEnd
                    continue
                }

                $cellMaxMs   = [double]0.0
                $cellSumMs   = [double]0.0
                $cellBlocks  = 0
                $cellFailed  = $false
                $cellErrCode = 0

                $blkOffset = $cellStart
                while ($blkOffset -lt $cellEnd) {
                    $elMs = [double]0.0
                    $wErr = [int]0
                    $ok   = $scanner.ReadBlock($blkOffset, [uint32]$MB, [ref]$elMs, [ref]$wErr)

                    if (-not $ok) {
                        $cellFailed  = $true
                        $cellErrCode = $wErr
                        if ($elMs -gt $cellMaxMs) { $cellMaxMs = $elMs }

                        if ($wErr -in @(55, 433, 1167) -or ($elMs -lt 3.0 -and $wErr -in @(21, 31, 1117))) {
                            $usbFastFailStreak++
                        } else {
                            $usbFastFailStreak = 0
                        }

                        if ($usbFastFailStreak -ge 2 -or $wErr -in @(55, 433, 1167)) {
                            $scanner.CloseDisk()
                            $reconnected = $false
                            for ($retry = 1; $retry -le 12; $retry++) {
                                Start-Sleep -Seconds 2
                                $chk = Get-Disk | Where-Object {
                                    $_.FriendlyName -eq $diskModel -and
                                    $_.SerialNumber -eq $diskSerial -and
                                    $_.BusType -eq $diskBus -and
                                    $_.Size -eq $TargetDisk.Size
                                } | Select-Object -First 1
                                if ($chk) {
                                    $dNum = [int]$chk.Number
                                    try {
                                        $scanner.OpenReadOnly($dNum)
                                        $reconnected = $true
                                        $usbFastFailStreak = 0
                                        break
                                    } catch {}
                                }
                            }
                            if (-not $reconnected) {
                                throw "Target drive disconnected and did not return within 24 seconds."
                            }
                        } else {
                            Start-Sleep -Milliseconds 150
                        }
                        break
                    }

                    $usbFastFailStreak = 0
                    $cellBlocks++
                    $cellSumMs     += $elMs
                    $rowBytesRead  += $MB
                    $rowReadTimeMs += $elMs
                    if ($elMs -gt $cellMaxMs) { $cellMaxMs = $elMs }
                    if ($elMs -gt $rowMaxMs)  { $rowMaxMs  = $elMs }

                    if ($elMs -ge 1500.0) {
                        $rowStalledCells++
                        Start-Sleep -Milliseconds 150
                        break
                    }

                    $blkOffset += $MB
                }

                $cellAvgMs    = if ($cellBlocks -gt 0) { [Math]::Round($cellSumMs / $cellBlocks, 2) } else { 0.0 }
                $cellMaxRound = [Math]::Round($cellMaxMs, 1)

                $cellStatus = 'EXCELLENT'
                if ($cellFailed) {
                    $cellStatus = 'BAD'
                    $rowBadCells++
                    Write-Host "X" -ForegroundColor White -BackgroundColor DarkRed -NoNewline
                } elseif ($cellMaxMs -ge 250.0) {
                    $cellStatus = 'CRITICAL_SLOW'
                    $rowCritCells++
                    Write-Host "░" -ForegroundColor Red -NoNewline
                } elseif ($cellMaxMs -ge 75.0) {
                    $cellStatus = 'WEAK_SLOW'
                    $rowWeakCells++
                    Write-Host "▒" -ForegroundColor Yellow -NoNewline
                } elseif ($cellMaxMs -ge 25.0) {
                    $cellStatus = 'NORMAL'
                    Write-Host "▓" -ForegroundColor DarkGreen -NoNewline
                } else {
                    $cellStatus = 'EXCELLENT'
                    Write-Host "█" -ForegroundColor Green -NoNewline
                }

                $cells.Add([ordered]@{
                    StartMiB = [int64]($cellStart / $MB)
                    EndMiB   = [int64]($cellEnd / $MB)
                    Status   = $cellStatus
                    MaxMs    = $cellMaxRound
                    AvgMs    = $cellAvgMs
                    Win32Err = $cellErrCode
                })

                if (($rowBadCells + $rowStalledCells) -ge 3) {
                    $craterSkipped = $true
                    Start-Sleep -Milliseconds 250
                }

                $cellStart = $cellEnd
            }

            $rowsDone++
            $speedMiBs = if ($rowReadTimeMs -gt 0) { [Math]::Round(($rowBytesRead / $MB) / ($rowReadTimeMs / 1000.0), 1) } else { 0.0 }

            $verdict = 'HEALTHY'
            $vColor  = 'Green'
            if ($rowBadCells -gt 0) {
                $verdict = "DAMAGED (Bad:$rowBadCells)"
                $vColor  = 'Red'
            } elseif ($rowCritCells -gt 0) {
                $verdict = "CRITICAL (Slow:$rowCritCells)"
                $vColor  = 'Red'
            } elseif ($rowWeakCells -ge 3) {
                $verdict = "AGING (Weak:$rowWeakCells)"
                $vColor  = 'Yellow'
            } elseif ($rowWeakCells -gt 0) {
                $verdict = "ACCEPTABLE (Minor:$rowWeakCells)"
                $vColor  = 'DarkYellow'
            }

            $etaText = ''
            if ($rowsDone % 10 -eq 0 -and $rowsDone -lt $totalRows) {
                $elMin   = ((Get-Date) - $scanStart).TotalMinutes
                $etaMin  = [Math]::Round(($elMin / $rowsDone) * ($totalRows - $rowsDone), 0)
                $etaText = " [ETA: ~${etaMin}m]"
            }

            Write-Host ("] {0,5:N1} MiB/s | Max:{1,6:N1}ms | " -f $speedMiBs, $rowMaxMs) -NoNewline
            Write-Host ($verdict + $etaText) -ForegroundColor $vColor

            $logLine = "[{0}] [{1,6:N2}-{2,6:N2} GiB] Speed={3,5:N1} MiB/s MaxMs={4,6:N1} Bad={5} Crit={6} Weak={7} -> {8}" -f (Get-Date).ToString('HH:mm:ss'), $gbStartIdx, $gbEndIdx, $speedMiBs, $rowMaxMs, $rowBadCells, $rowCritCells, $rowWeakCells, $verdict
            Add-Content -LiteralPath $logPath -Value $logLine -Encoding UTF8

            $allRows.Add([ordered]@{
                StartGiB  = $gbStartIdx
                EndGiB    = $gbEndIdx
                SpeedMiBs = $speedMiBs
                MaxMs     = [Math]::Round($rowMaxMs, 1)
                BadCells  = $rowBadCells
                CritCells = $rowCritCells
                WeakCells = $rowWeakCells
                Verdict   = $verdict
                Cells     = $cells
            })

            $curRowStart = $curRowEnd
        }
    } finally {
        $scanner.Dispose()
    }

    $smartAfter = Read-DiskSmartSummary -DiskNumber $dNum
    $totalMin   = [Math]::Round(((Get-Date) - $scanStart).TotalMinutes, 1)
    $triage     = Find-OptimalSafeRange -Rows @($allRows) -BufferGiB $SafetyBufferGiB

    $report = [ordered]@{
        Tool         = 'hdd-triage'
        CompletedAt  = (Get-Date).ToString('o')
        TotalMinutes = $totalMin
        DiskModel    = $diskModel
        BusType      = $diskBus
        DiskSizeGiB  = $diskGiB
        CellSizeMB   = $ResolvedCellMB
        SmartBefore  = $smartBefore
        SmartAfter   = $smartAfter
        Triage       = $triage
        Rows         = @($allRows)
    }

    Write-Utf8NoBom -Path $jsonPath -Content ($report | ConvertTo-Json -Depth 6)
    Write-Utf8NoBom -Path $htmlPath -Content (New-SurfaceMapHtml -ReportObject $report)

    return [ordered]@{
        Report   = $report
        LogPath  = $logPath
        JsonPath = $jsonPath
        HtmlPath = $htmlPath
    }
}
#endregion

#region Main Entrypoint (skipped when dot-sourced for automated unit tests)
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
#endregion
