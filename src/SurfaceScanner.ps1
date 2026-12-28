<#
.SYNOPSIS
    Read-only unbuffered surface scan engine with USB cooldown, crater skip,
    and automatic reconnect recovery.
#>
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
    Write-Host "Legend: [█ <25ms] [▓ 25-75ms] [▒ 75-250ms Slow] [░ >250ms Critical] [X Bad Sector] [! Crater Skip]" -ForegroundColor Gray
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
