<#
.SYNOPSIS
    Pure analytical functions for cell sizing, damaged-belt clustering,
    and optimal contiguous healthy GiB range calculation.
#>
function Get-AutoCellSizeMB {
    param([Parameter(Mandatory = $true)][double]$SpanGiB)
    if ($SpanGiB -le 300)  { return 16 }
    if ($SpanGiB -le 600)  { return 32 }
    if ($SpanGiB -le 1500) { return 64 }
    if ($SpanGiB -le 3000) { return 128 }
    return 256
}

function Find-OptimalSafeRange {
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $false)][int]$BufferGiB = 10,
        [Parameter(Mandatory = $false)][double]$MinSegmentGiB = 16.0
    )

    $sorted = @($Rows | Sort-Object { [double]$_.StartGiB })
    if ($sorted.Count -eq 0) {
        return [ordered]@{
            TotalScannedGiB    = 0
            BufferGiB          = $BufferGiB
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

    # Merge nearby damaged rows (<= 2 GiB gap) into human-readable belts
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

    # Apply safety padding around every unsafe row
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
