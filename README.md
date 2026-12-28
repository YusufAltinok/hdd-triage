<a id="english"></a>

# hdd-triage

**English** | [Türkçe](#turkce)

A Windows PowerShell tool that checks old mechanical hard drives (HDDs) for slow or bad sectors, builds an interactive HTML map, and helps you isolate damaged areas by leaving them unallocated.

![hdd-triage interactive HTML5 surface latency map example](docs/surface-map-example.png)

---

## Why this exists

Windows Full Format only flags sectors that fail completely. If a worn-out sector takes 1.5 seconds to respond but eventually succeeds, Windows treats it as healthy. When that happens near the start of a partition, the NTFS file table can land right on a dying area and cause freezes or USB disconnects later.

Most existing tools either do not show response times per block, get stuck when a USB enclosure hits bad sectors, or require installing closed-source `.exe` apps.

`hdd-triage` has no external dependencies and runs from a single entrypoint (`.\hdd-triage.ps1`):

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
3. Run the tool:
   ```powershell
   .\hdd-triage.ps1
   ```

Your OS/system drive (`C:`) is automatically locked and cannot be selected. When the scan finishes, `surface-map-diskN.html` opens in your browser and the tool prints the recommended healthy range. Nothing is erased or partitioned unless you confirm by typing `QUARANTINE DISK <N>`.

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

## Project structure

```text
hdd-triage/
├── hdd-triage.ps1            # CLI entrypoint (loads src/ modules)
├── src/
│   ├── RawDiskReader.ps1     # Win32 C# unbuffered read-only disk reader
│   ├── DiskChecks.ps1        # OS disk lock, SSD detection, S.M.A.R.T., disk menu
│   ├── SurfaceScanner.ps1    # Block scan loop, crater skip, USB reconnect
│   ├── TriageMath.ps1        # Damaged-belt clustering and safe range math
│   ├── HtmlReport.ps1        # Offline HTML5 Canvas map generator
│   └── Quarantine.ps1        # Confirmation-locked GPT partitioning & formatting
├── docs/
│   └── surface-map-example.png
├── tests/
│   └── Test-HddTriage.ps1    # Non-destructive automated test suite
├── LICENSE
└── README.md
```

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

Run the non-destructive test script to check syntax across all modules, C# compilation, safe-range math, and HTML generation without touching any drive:

```powershell
.\tests\Test-HddTriage.ps1
```

## License

MIT — see [LICENSE](LICENSE).

---
---

<a id="turkce"></a>

# hdd-triage (Türkçe)

[English](#english) | **Türkçe**

Eski mekanik harddisklerde (HDD) yavaşlayan veya bozulan sektörleri tespit eden, görsel HTML harita çıkaran ve hasarlı bölgeleri ayrılmamış (*unallocated*) alanda bırakarak sağlam kısmı kullanıma açan Windows PowerShell aracı.

![hdd-triage örnek HTML5 yüzey gecikme haritası](docs/surface-map-example.png)

---

## Neden böyle bir araca ihtiyaç var?

Windows'un Tam Biçimlendirme (`format.com`) işlemi yalnızca yazmanın tamamen başarısız olduğu bozuk sektörleri ayırır. Ölmek üzere olan ama 1,5 saniye takılıp zorla cevap veren bir sektörü sağlam kabul eder. Böyle bir alan bölümün başına denk geldiğinde NTFS dosya tablosu yorgun yüzeye oturur ve zamanla donma ya da USB kopmaları yaşanır.

Mevcut araçların çoğu ya blok bazında milisaniye gecikmesi göstermez, ya USB üzerinden bozuk sektöre denk gelince kilitlenir, ya da kapalı kaynak `.exe` kurulumu ister.

`hdd-triage`, harici bağımlılığı olmadan tek komutla (`.\hdd-triage.ps1`) çalışır ve arkasında kolay okunabilir modüler `src/` dosyalarını kullanır:

- **Gerçek okuma gecikmesi:** Diski Windows önbelleğini devre dışı bırakarak (`FILE_FLAG_NO_BUFFERING`) salt-okunur okur ve gerçek plak yanıt süresini milisaniye cinsinden ölçer.
- **USB dostu koruma:** Bozuk veya aşırı yavaş bloklardan sonra kısa soğuma molası verir, ağır hasarlı 1 GiB dilimlerde kafayı yormadan ilerler ve USB köprüsü koparsa otomatik yeniden bağlanır.
- **Çevrimdışı HTML harita:** Her tarayıcıda çalışan tek bir `surface-map-diskN.html` dosyası üretir. Kutuların üzerine gelince gecikme ve hız detayını gösterir; *"Issues Only"* butonuyla sadece sorunlu blokları öne çıkarır.
- **Sağlam bölge önerisi ve karantina bölümleme:** Hasarlı kuşakların etrafına güvenlik payı ekleyerek en geniş kesintisiz sağlam aralığı hesaplar; isterseniz bozuk alanları ayrılmamış bırakıp yalnızca temiz aralığı NTFS olarak biçimlendirir.

---

## Gerçek bir örnek (1 TB USB HDD)

Geliştirme sırasında test edilen yaşlı bir 1 TB 2.5" 5400 RPM USB diskte:

1. `120-840 GiB` aralığına yapılan sıfırlamalı Windows Tam Biçimlendirmesi **`0 KB bozuk sektör`** ve `0` sistem hatasıyla bitti.
2. Hemen ardından çalıştırılan `hdd-triage` taraması şu noktaları yakaladı:
   - `95-98 GiB`: 1 okunamaz bozuk sektör ve `1.365 ms` okuma takılması.
   - `121-126 GiB`: `120 GiB` başlangıcının hemen içinde 8 adet çok yavaş blok (`318-1.474 ms`).
   - `840-931,5 GiB`: `0` bozuk sektör ve `0` kritik gecikme (`%99,3` `<75 ms`).
3. Bölüm başlangıcı `126 GiB` sonrasına (+ güvenlik payı) kaydırılınca tüm hasarlı izler ayrılmamış alanda kaldı ve yaklaşık 800 GiB temiz alan elde edildi.

---

## Renk ve gecikme rehberi

| Sembol | Renk | Okuma süresi | Anlamı |
| :---: | :--- | :--- | :--- |
| `█` | Yeşil | `< 25 ms` | Sağlam |
| `▓` | Turkuaz | `25-75 ms` | Normal |
| `▒` | Sarı | `75-250 ms` | Yavaş (disk tekrar okuma yapıyor) |
| `░` | Turuncu | `> 250 ms` | Çok yavaş / riskli (karantinaya alınır) |
| `X` | Kırmızı | I/O Hatası | Bozuk sektör / okunamadı (karantinaya alınır) |
| `!` | Koyu Kırmızı | Atlandı | Ağır hasarlı 1 GiB dilimde kalan bloklar atlandı |

---

## Gereksinimler

- Windows 10 veya Windows 11 (64-bit)
- PowerShell 7+ (`pwsh`) veya Windows PowerShell 5.1
- Yönetici (Administrator) yetkisi (ham disk okuma ve bölümleme için gereklidir)
- Ek paket veya kurulum gerekmez

---

## Hızlı başlangıç

1. Repoyu klonlayın veya indirin:
   ```powershell
   git clone https://github.com/YusufAltinok/hdd-triage.git
   cd hdd-triage
   ```
2. **Terminal (Yönetici)** veya **PowerShell (Yönetici)** açın (`Win + X`).
3. Aracı çalıştırın:
   ```powershell
   .\hdd-triage.ps1
   ```

Sistem diskiniz (`C:`) otomatik olarak kilitlenir ve seçilemez. Tarama bitince `surface-map-diskN.html` tarayıcıda açılır ve önerilen sağlam aralık ekranda gösterilir. `QUARANTINE DISK <N>` onayını açıkça yazmadığınız sürece diskte hiçbir değişiklik yapılmaz.

---

## Kullanım örnekleri

```powershell
# Disk #2'yi 15 GiB güvenlik payıyla sadece salt-okunur tara (bölümleme sorma)
.\hdd-triage.ps1 -DiskNumber 2 -BufferGiB 15 -SkipPartitionPrompt

# Sadece ilk 150 GiB aralığını 32 MiB kutucuklarla tara
.\hdd-triage.ps1 -DiskNumber 2 -StartGiB 0 -EndGiB 150 -CellSizeMB 32 -SkipPartitionPrompt

# Bilinen temiz sınırlarla doğrudan karantina bölümleme uygula
.\hdd-triage.ps1 -DiskNumber 2 -IsolateOnly -StartGiB 136 -EndGiB 931 -DriveLetter E -VolumeLabel Archive

# Hızlı biçimlendirme yerine sıfırlamalı Tam Biçimlendirme (format.com /P:0) kullan
.\hdd-triage.ps1 -DiskNumber 2 -IsolateOnly -StartGiB 136 -EndGiB 931 -DriveLetter E -FullFormat
```

### Temel parametreler

| Parametre | Varsayılan | Açıklama |
| :--- | :--- | :--- |
| `-DiskNumber` | Etkileşimli menü | Taranacak fiziksel disk numarası (sistem diskleri hariç). |
| `-StartGiB` | `0` | Başlangıç noktası (GiB). |
| `-EndGiB` | Disk sonu | Bitiş noktası (GiB). |
| `-CellSizeMB` | Otomatik (`16-256`) | Harita kutu boyutu (`16`, `32`, `64`, `128`, `256` MiB). Gerçek okumalar daima `1 MiB` yapılır. |
| `-BufferGiB` | `10` | Her hasarlı bölgenin önüne ve arkasına eklenen güvenlik payı (GiB). |
| `-OutputDir` | Mevcut klasör | HTML harita, JSON rapor ve log dosyalarının kaydedileceği klasör. |
| `-SkipPartitionPrompt` | `$false` | Yalnızca tarama yapar, sonunda bölümleme sormaz. |
| `-IsolateOnly` | `$false` | Taramayı atlayıp verilen `-StartGiB` ve `-EndGiB` sınırlarıyla doğrudan bölümleme yapar. |
| `-FullFormat` | `$false` | Hızlı biçimlendirme yerine sıfırlamalı Tam Biçimlendirme uygular. |
| `-DriveLetter` | Otomatik | Yeni temiz bölüm için sürücü harfi. |
| `-VolumeLabel` | `HealthyHDD` | Yeni NTFS bölümü için etiket adı. |

---

## Proje yapısı

```text
hdd-triage/
├── hdd-triage.ps1            # Komut satırı giriş noktası (src/ modüllerini yükler)
├── src/
│   ├── RawDiskReader.ps1     # Win32 C# önbelleksiz salt-okunur disk okuyucu
│   ├── DiskChecks.ps1        # Sistem diski kilidi, SSD algılama, S.M.A.R.T., disk menüsü
│   ├── SurfaceScanner.ps1    # Blok tarama döngüsü, krater atlama ve USB kurtarma
│   ├── TriageMath.ps1        # Hasarlı kuşak birleştirme ve sağlam aralık hesabı
│   ├── HtmlReport.ps1        # Çevrimdışı HTML5 Canvas harita üreticisi
│   └── Quarantine.ps1        # Onay kilitli GPT bölümleme ve NTFS biçimlendirme
├── docs/
│   └── surface-map-example.png
├── tests/
│   └── Test-HddTriage.ps1    # Diske dokunmayan otomatik test paketi
├── LICENSE
└── README.md
```

---

## HDD ile SSD / NVMe farkı

Karantina bölümleme **yalnızca mekanik HDD'lerde işe yarar**. HDD'de her GB adresi plaktaki aynı fiziksel bölgeye karşılık geldiği için bozuk alanı ayrılmamış bırakmak kafanın oraya gitmesini engeller.

SSD ve NVMe diskler veriyi NAND yongaları arasında sürekli yer değiştirerek (*wear leveling*) saklar; bu yüzden belirli bir GB aralığını boş bırakmak bozuk yongayı izole etmez. SSD veya NVMe seçerseniz araç sizi uyarır ve bölümlemeyi kapatır, ama isterseniz salt-okunur gecikme taraması yine yapılabilir.

---

## Güvenlik notları

- Tarama modu diski yalnızca okuma yetkisiyle (`GENERIC_READ`) açar; tek bayt yazmaz.
- Önyükleme (Boot), Sistem ve `C:` diskleri hem menüde hem bölümlemede engellenir.
- Bölümleme işlemi hedef diskteki verileri siler; devam etmek için `QUARANTINE DISK <N>` yazmanız gerekir.
- Önemli verilerinizi her zaman önce yedekleyin. Karantinaya alınmış eski bir diski tek yedeğiniz olarak değil, ikincil veya telafi edilebilir dosyalar için kullanın.

---

## Testler

Herhangi bir diske dokunmadan tüm modüllerin sözdizimini, C# derlemesini, güvenli aralık hesabını ve HTML harita üretimini doğrulamak için:

```powershell
.\tests\Test-HddTriage.ps1
```

## Lisans

MIT — detaylar için [LICENSE](LICENSE) dosyasına bakın.
