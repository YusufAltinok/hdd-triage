<#
.SYNOPSIS
    Non-destructive automated verification suite for hdd-triage.
    Tests PowerShell AST syntax across all modules, Win32 C# compilation,
    safe-range math, and HTML output.
#>
$ErrorActionPreference = 'Stop'

$repoRoot   = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repoRoot 'hdd-triage.ps1'
$srcDir     = Join-Path $repoRoot 'src'

$passed = 0
$failed = 0

function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        Write-Host ("  [PASS] $Name") -ForegroundColor Green
        $script:passed++
    } else {
        Write-Host ("  [FAIL] $Name $Detail") -ForegroundColor Red
        $script:failed++
    }
}

Write-Host "=== hdd-triage Automated Verification Suite ===" -ForegroundColor Cyan

# 1. PowerShell AST syntax check across entrypoint and all src/ modules
$allPs1 = @($scriptPath) + @(Get-ChildItem -LiteralPath $srcDir -Filter '*.ps1' | Sort-Object Name | ForEach-Object { $_.FullName })
$totalParseErrors = 0
$errSummary = ''
foreach ($f in $allPs1) {
    $errs = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$errs)
    if ($errs.Count -gt 0) {
        $totalParseErrors += $errs.Count
        $errSummary += "[$f]: " + ($errs | Out-String)
    }
}
Assert-True -Name ("PowerShell AST parses with 0 errors across all {0} files" -f $allPs1.Count) -Condition ($totalParseErrors -eq 0 -and $allPs1.Count -eq 7) -Detail $errSummary

# 2. Dot-source entrypoint and verify modular loading
. $scriptPath
Assert-True -Name "Dot-sourcing hdd-triage.ps1 loads all modular functions cleanly" -Condition (
    (Get-Command Find-OptimalSafeRange -ErrorAction SilentlyContinue) -ne $null -and
    (Get-Command Get-AutoCellSizeMB -ErrorAction SilentlyContinue) -ne $null -and
    (Get-Command New-SurfaceMapHtml -ErrorAction SilentlyContinue) -ne $null -and
    (Get-Command Invoke-SurfaceTriage -ErrorAction SilentlyContinue) -ne $null -and
    (Get-Command Invoke-QuarantinePartition -ErrorAction SilentlyContinue) -ne $null
)

# 3. Embedded Win32 C# RawDiskReader compilation & VirtualAlloc/Dispose check
$reader = [HddTriageRawReader]::new(1048576)
$readerOk = ($null -ne $reader)
$reader.Dispose()
Assert-True -Name "HddTriageRawReader compiles and allocates/frees 1 MiB page-aligned buffer" -Condition $readerOk

# 4. Auto cell size scaling
Assert-True -Name "Auto cell size for 250 GiB = 16 MiB"  -Condition ((Get-AutoCellSizeMB -SpanGiB 250)  -eq 16)
Assert-True -Name "Auto cell size for 500 GiB = 32 MiB"  -Condition ((Get-AutoCellSizeMB -SpanGiB 500)  -eq 32)
Assert-True -Name "Auto cell size for 931 GiB = 64 MiB"  -Condition ((Get-AutoCellSizeMB -SpanGiB 931)  -eq 64)
Assert-True -Name "Auto cell size for 2000 GiB = 128 MiB" -Condition ((Get-AutoCellSizeMB -SpanGiB 2000) -eq 128)
Assert-True -Name "Auto cell size for 4000 GiB = 256 MiB" -Condition ((Get-AutoCellSizeMB -SpanGiB 4000) -eq 256)

function New-SyntheticRows {
    param([int]$TotalGiB, [hashtable]$Faults = @{})
    $list = [System.Collections.Generic.List[object]]::new()
    for ($g = 0; $g -lt $TotalGiB; $g++) {
        $f = if ($Faults.ContainsKey($g)) { $Faults[$g] } else { @{ Bad = 0; Crit = 0; Weak = 0; MaxMs = 15.0 } }
        $list.Add([ordered]@{
            StartGiB  = [double]$g
            EndGiB    = [double]($g + 1)
            SpeedMiBs = 105.0
            MaxMs     = $f.MaxMs
            BadCells  = $f.Bad
            CritCells = $f.Crit
            WeakCells = $f.Weak
            Cells     = @([ordered]@{
                StartMiB = $g * 1024
                EndMiB   = ($g + 1) * 1024
                Status   = if ($f.Bad -gt 0) { 'BAD' } elseif ($f.Crit -gt 0) { 'CRITICAL_SLOW' } elseif ($f.Weak -ge 3) { 'WEAK_SLOW' } else { 'EXCELLENT' }
                MaxMs    = $f.MaxMs
                AvgMs    = 9.2
                Win32Err = 0
            })
        })
    }
    return @($list)
}

# 5. Topology A: Fully healthy 200 GiB disk
$rowsHealthy = New-SyntheticRows -TotalGiB 200
$tA = Find-OptimalSafeRange -Rows $rowsHealthy -BufferGiB 10
Assert-True -Name "Topology A (Fully healthy): IsFullyHealthy=True & full 0-200 GiB clean" -Condition (
    $tA.IsFullyHealthy -and $tA.DamagedBelts.Count -eq 0 -and $tA.RecommendedSegment.StartGiB -eq 0 -and $tA.RecommendedSegment.EndGiB -eq 200
)

# 6. Topology B: Real-world front damage (95-98 GiB + 121-126 GiB on 931 GiB disk, Buffer=10 GiB)
$faultsB = @{
    95  = @{ Bad = 0; Crit = 1; Weak = 0; MaxMs = 1364.7 }
    97  = @{ Bad = 1; Crit = 1; Weak = 2; MaxMs = 364.6 }
    121 = @{ Bad = 0; Crit = 3; Weak = 1; MaxMs = 1474.0 }
    124 = @{ Bad = 0; Crit = 3; Weak = 0; MaxMs = 697.8 }
    125 = @{ Bad = 0; Crit = 1; Weak = 1; MaxMs = 362.8 }
}
$rowsB = New-SyntheticRows -TotalGiB 931 -Faults $faultsB
$tB = Find-OptimalSafeRange -Rows $rowsB -BufferGiB 10
Assert-True -Name "Topology B (Front craters): Detects 2 damaged belts & recommends 136-931 GiB (795 GiB)" -Condition (
    (-not $tB.IsFullyHealthy) -and
    $tB.DamagedBelts.Count -eq 2 -and
    $tB.RecommendedSegment.StartGiB -eq 136 -and
    $tB.RecommendedSegment.EndGiB -eq 931 -and
    $tB.RecommendedSegment.SizeGiB -eq 795
) -Detail ("Got belts=$($tB.DamagedBelts.Count) rec=$($tB.RecommendedSegment.StartGiB)-$($tB.RecommendedSegment.EndGiB)")

# 7. Topology C: Tail damage (180-199 GiB on 200 GiB disk, Buffer=10 GiB -> clean 0-170 GiB)
$faultsC = @{ 180 = @{ Bad = 2; Crit = 0; Weak = 0; MaxMs = 2000.0 } }
$rowsC = New-SyntheticRows -TotalGiB 200 -Faults $faultsC
$tC = Find-OptimalSafeRange -Rows $rowsC -BufferGiB 10
Assert-True -Name "Topology C (Tail crater): Recommends 0-170 GiB" -Condition (
    $tC.RecommendedSegment.StartGiB -eq 0 -and $tC.RecommendedSegment.EndGiB -eq 170
)

# 8. Topology D: Middle split (crater at 100 GiB on 300 GiB disk -> 2 segments: 111-300 & 0-90)
$faultsD = @{ 100 = @{ Bad = 1; Crit = 0; Weak = 0; MaxMs = 999.0 } }
$rowsD = New-SyntheticRows -TotalGiB 300 -Faults $faultsD
$tD = Find-OptimalSafeRange -Rows $rowsD -BufferGiB 10
Assert-True -Name "Topology D (Middle split): Finds 2 clean segments and recommends larger (111-300 GiB)" -Condition (
    $tD.CleanSegments.Count -eq 2 -and
    $tD.RecommendedSegment.StartGiB -eq 111 -and
    $tD.RecommendedSegment.EndGiB -eq 300
)

# 9. Topology E: Clustered WeakCells >= 3 triggers quarantine even with 0 Bad / 0 Crit
$faultsE = @{ 50 = @{ Bad = 0; Crit = 0; Weak = 4; MaxMs = 190.0 } }
$rowsE = New-SyntheticRows -TotalGiB 150 -Faults $faultsE
$tE = Find-OptimalSafeRange -Rows $rowsE -BufferGiB 10
Assert-True -Name "Topology E (Clustered weak >= 3): Quarantines 40-61 GiB & recommends 61-150 GiB" -Condition (
    (-not $tE.IsFullyHealthy) -and $tE.RecommendedSegment.StartGiB -eq 61 -and $tE.RecommendedSegment.EndGiB -eq 150
)

# 10. Topology F: Heavily damaged disk with no clean segment >= 16 GiB
$faultsF = @{}
for ($g = 5; $g -lt 100; $g += 15) { $faultsF[$g] = @{ Bad = 1; Crit = 0; Weak = 0; MaxMs = 500.0 } }
$rowsF = New-SyntheticRows -TotalGiB 100 -Faults $faultsF
$tF = Find-OptimalSafeRange -Rows $rowsF -BufferGiB 10
Assert-True -Name "Topology F (Unrecoverable disk): Returns RecommendedSegment=null" -Condition ($null -eq $tF.RecommendedSegment)

# 11. HTML5 Canvas Map Generator Smoke Test (offline / zero external URLs)
$mockReport = [ordered]@{
    Tool         = 'hdd-triage'
    CompletedAt  = (Get-Date).ToString('o')
    TotalMinutes = 12.4
    DiskModel    = 'DEMO-HDD-1TB'
    BusType      = 'USB'
    DiskSizeGiB  = 931.0
    CellSizeMB   = 64
    SmartBefore  = [ordered]@{ Available = $true; Temperature = 28; PowerOnHours = 12000 }
    SmartAfter   = [ordered]@{ Available = $true; Temperature = 35; PowerOnHours = 12000 }
    Triage       = $tB
    Rows         = $rowsB
}
$htmlOut = New-SurfaceMapHtml -ReportObject $mockReport
Assert-True -Name "HTML map contains Canvas element, embedded data, and zero external CDN links" -Condition (
    $htmlOut -match '<canvas id="mapCanvas">' -and
    $htmlOut -match 'const report = \{' -and
    $htmlOut -notmatch 'https?://'
)

Write-Host ""
Write-Host ("=== Results: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
if ($failed -gt 0) { exit 1 }
exit 0
