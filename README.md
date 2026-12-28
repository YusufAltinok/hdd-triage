# hdd-triage

A single-file PowerShell script for Windows that checks old mechanical hard drives (HDDs) for slow or bad sectors, builds an interactive HTML map, and helps you isolate damaged areas by leaving them unallocated.

[English](README.md) | [Türkçe](README_TR.md)

---

## Why this exists

Windows Full Format only flags sectors that fail completely. If a worn-out sector takes 1.5 seconds to respond but eventually succeeds, Windows treats it as healthy. When that happens near the start of a partition, the NTFS file table can land right on a dying area and cause freezes or USB disconnects later.

Most existing tools either do not show response times per block, get stuck when a USB enclosure hits bad sectors, or require installing closed-source `.exe` apps.

`hdd-triage` puts the whole workflow into one readable PowerShell script (`hdd-triage.ps1`) with no external dependencies:

- **Real hardware read times:** Opens the physical drive in read-only mode without Windows caching (`FILE_FLAG_NO_BUFFERING`) to measure true latency in milliseconds.
- **USB-friendly error handling:** Pauses briefly after bad or very slow blocks, skips through heavily damaged 1 GiB zones instead of hammering the drive heads, and reconnects automatically if a USB bridge resets.
- **Offline HTML map:** Generates a single `surface-map-diskN.html` file that opens in any browser, with hover details for every block and an *"Issues Only"* filter.
- **Safe range suggestion & quarantine partitioning:** Finds the largest healthy continuous range (leaving a safety margin around damaged zones) and can optionally format just that clean range while keeping the bad areas unallocated.

---

## Real example (1 TB USB HDD)

On an aging 1 TB 2.5" 5400 RPM USB drive tested during development:

1. A full zero-fill Windows format over `120-840 GiB` finished with **`0 KB in bad sectors`** and no system errors.
2. Scanning the same drive with `hdd-triage` immediately uncovered:
   - `95-98 GiB`: 1 unreadable bad sector and a `1,365 ms` read stall.
   - `121-126 GiB`: 8 slow blocks (`318-1,474 ms`) right at the start of the `120 GiB` partition.
   - `840-931.5 GiB`: 0 bad sectors and 0 critical stalls (`99.3%` under `75 ms`).
3. Moving the partition start past `126 GiB` (plus a safety buffer) kept all damaged tracks unallocated and left ~800 GiB of clean space.

---

## Color and latency guide

| Symbol | Color | Read time | What it means |
| :---: | :--- | :--- | :--- |
| `█` | Green | `< 25 ms` | Good |
| `▓` | Teal | `25-75 ms` | Normal |
| `▒` | Yellow | `75-250 ms` | Slow (drive is retrying reads) |
| `░` | Orange | `> 250 ms` | Very slow / high risk (quarantined) |
| `X` | Red | I/O Error | Bad sector / unreadable (quarantined) |
| `!` | Dark Red | Skipped | Remaining blocks skipped inside a heavily damaged 1 GiB zone |

---

## Requirements

- Windows 10 or Windows 11 (64-bit)
- PowerShell 7+ (`pwsh`) or Windows PowerShell 5.1
- Administrator privileges (Windows requires this for raw disk reads and partitioning)
- No extra modules or downloads needed

---

## Quick start

1. Clone or download this repo:
   ```powershell
   git clone https://github.com/YusufAltinok/hdd-triage.git
   cd hdd-triage
   ```
2. Open **Terminal (Administrator)** or **PowerShell (Administrator)** (`Win + X`).
3. Run the script:
   ```powershell
   .\hdd-triage.ps1
   ```

Your OS/system drive (`C:`) is automatically locked and cannot be selected. When the scan finishes, `surface-map-diskN.html` opens in your browser and the script prints the recommended healthy range. Nothing is erased or partitioned unless you confirm by typing `QUARANTINE DISK <N>`.

---

## Usage examples

```powershell
# Scan Disk #2 read-only with a 15 GiB safety buffer (skip partition prompt)
.\hdd-triage.ps1 -DiskNumber 2 -BufferGiB 15 -SkipPartitionPrompt

# Scan only the first 150 GiB using 32 MiB map cells
.\hdd-triage.ps1 -DiskNumber 2 -StartGiB 0 -EndGiB 150 -CellSizeMB 32 -SkipPartitionPrompt

# Partition Disk #2 directly using known clean bounds (leaves other areas unallocated)
.\hdd-triage.ps1 -DiskNumber 2 -IsolateOnly -StartGiB 136 -EndGiB 931 -DriveLetter E -VolumeLabel Archive

# Same as above, but run a Full Format (zero-fill) instead of Quick Format
.\hdd-triage.ps1 -DiskNumber 2 -IsolateOnly -StartGiB 136 -EndGiB 931 -DriveLetter E -FullFormat
```

### Main parameters

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `-DiskNumber` | Interactive menu | Physical disk number to scan (non-system disks only). |
| `-StartGiB` | `0` | Start offset in GiB. |
| `-EndGiB` | End of disk | End offset in GiB. |
| `-CellSizeMB` | Auto (`16-256`) | Map block size (`16`, `32`, `64`, `128`, or `256` MiB). Actual reads are always `1 MiB`. |
| `-BufferGiB` | `10` | Safety margin (in GiB) added before and after each damaged zone. |
| `-OutputDir` | Current folder | Where to save the HTML map, JSON report, and log file. |
| `-SkipPartitionPrompt` | `$false` | Scan only; do not ask to partition afterward. |
| `-IsolateOnly` | `$false` | Skip scanning and go straight to partitioning with `-StartGiB` and `-EndGiB`. |
| `-FullFormat` | `$false` | Use Full Format (`format.com /P:0`) instead of Quick Format. |
| `-DriveLetter` | Auto | Drive letter for the new partition. |
| `-VolumeLabel` | `HealthyHDD` | NTFS label for the new partition. |

---

## HDD vs. SSD / NVMe

Quarantine partitioning **only works on mechanical HDDs**. On an HDD, each GiB address stays on the same physical part of the platter, so leaving a bad range unallocated keeps the drive heads away from it.

SSDs and NVMe drives move data across NAND chips internally (wear leveling), so leaving an address range unallocated does not isolate a bad chip. If you select an SSD or NVMe drive, `hdd-triage` warns you and disables quarantine partitioning while still letting you run a read-only latency scan.

---

## Safety notes

- Scanning opens the drive read-only (`GENERIC_READ`). It never writes to the disk.
- Boot, System, and OS (`C:`) drives are blocked in both the menu and the partitioner.
- Partitioning wipes existing data on the target disk and requires typing `QUARANTINE DISK <N>` to continue.
- Always back up your files first. Use a quarantined old HDD for secondary or replaceable files, not as your only backup.

---

## Tests

You can run the non-destructive test script to check syntax, C# compilation, safe-range math, and HTML generation without touching any drive:

```powershell
.\tests\Test-HddTriage.ps1
```

## License

MIT — see [LICENSE](LICENSE).
