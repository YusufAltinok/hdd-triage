<#
.SYNOPSIS
    Generates a self-contained, offline HTML5 Canvas surface latency map.
#>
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
    --crit: #f97316;
    --bad: #ef4444;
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
  canvas { display: block; margin: 0 auto; cursor: crosshair; image-rendering: pixelated; }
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
    <div class="leg-item"><span class="box" style="background:#22c55e"></span> &lt;25 ms (Good)</div>
    <div class="leg-item"><span class="box" style="background:#14b8a6"></span> 25-75 ms (Normal)</div>
    <div class="leg-item"><span class="box" style="background:#eab308"></span> 75-250 ms (Slow / Retry)</div>
    <div class="leg-item"><span class="box" style="background:#f97316"></span> &gt;250 ms (Critical Slow)</div>
    <div class="leg-item"><span class="box" style="background:#ef4444"></span> Bad Sector (I/O Error)</div>
    <div class="leg-item"><span class="box" style="background:#7f1d1d"></span> Crater Skipped</div>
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
  EXCELLENT: 'Good (<25 ms)',
  NORMAL: 'Normal (25-75 ms)',
  WEAK_SLOW: 'Slow / Read-Retry (75-250 ms)',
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

const kpisEl = document.getElementById('kpis');
const totalCells = flatCells.length || 1;
const healthyPct = (((counts.EXCELLENT + counts.NORMAL) / totalCells) * 100).toFixed(2);
const smartInfo = report.SmartAfter && report.SmartAfter.Available
  ? ((report.SmartAfter.Temperature ?? '-') + ' \u00B0C / ' + (report.SmartAfter.PowerOnHours ?? '-') + ' h')
  : 'N/A';

const fmtBlocks = (n) => n + (n === 1 ? ' block' : ' blocks');
[
  { l: 'Healthy Surface (<75 ms)', v: healthyPct + '% (' + (counts.EXCELLENT + counts.NORMAL) + ')', c: '#22c55e' },
  { l: 'Slow / Retry (75-250 ms)', v: fmtBlocks(counts.WEAK_SLOW), c: '#eab308' },
  { l: 'Critical Slow (>250 ms)', v: fmtBlocks(counts.CRITICAL_SLOW), c: '#f97316' },
  { l: 'Bad / Crater Skipped', v: fmtBlocks(counts.BAD + counts.CRATER_SKIPPED), c: '#ef4444' },
  { l: 'S.M.A.R.T. Temp / Hours', v: smartInfo, c: '#38bdf8' }
].forEach(k => {
  const d = document.createElement('div');
  d.className = 'kpi';
  d.innerHTML = '<div class="l">' + k.l + '</div><div class="v" style="color:' + k.c + '">' + k.v + '</div>';
  kpisEl.appendChild(d);
});

const verdictEl = document.getElementById('verdict');
const rec = report.Triage ? report.Triage.RecommendedSegment : null;
const belts = (report.Triage && report.Triage.DamagedBelts) ? report.Triage.DamagedBelts : [];
if (report.Triage && report.Triage.IsFullyHealthy) {
  verdictEl.innerHTML = '<strong>Verdict: FULLY HEALTHY</strong> — Zero bad or critical slow sectors detected across ' + report.Triage.TotalScannedGiB + ' GiB. No quarantine needed.';
} else if (rec) {
  verdictEl.classList.add('warn');
  const beltList = belts.map(b => b.StartGiB + '-' + b.EndGiB + ' GiB (max ' + b.MaxMs + ' ms)').join(', ');
  verdictEl.innerHTML = '<strong>Verdict: QUARANTINE RECOMMENDED</strong><br>' +
    '<strong>Damaged / Slow Belts:</strong> ' + beltList + '<br>' +
    '<strong>Recommended Clean Partition (with ' + report.Triage.BufferGiB + ' GiB safety margin):</strong> ' +
    '<span style="color:#38bdf8;font-weight:700">' + rec.StartGiB + ' - ' + rec.EndGiB + ' GiB (' + rec.SizeGiB + ' GiB usable)</span>';
} else {
  verdictEl.classList.add('danger');
  verdictEl.innerHTML = '<strong>Verdict: UNSAFE FOR REUSE</strong> — No sufficiently large contiguous healthy region found. Retire this drive.';
}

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
    ctx.fillStyle = (issuesOnly && !isIssue) ? '#182235' : (COLORS[c.status] || '#64748b');
    ctx.fillRect(x, y, CELL_W, CELL_H);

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
      '<strong>Range:</strong> ' + c.startGiB.toFixed(2) + ' - ' + c.endGiB.toFixed(2) + ' GiB (' + c.startMiB + '-' + c.endMiB + ' MiB)<br>' +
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
