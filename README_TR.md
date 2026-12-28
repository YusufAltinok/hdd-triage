# hdd-triage

Eski mekanik harddisklerde (HDD) yavaşlayan veya bozulan sektörleri tespit eden, görsel HTML harita çıkaran ve hasarlı bölgeleri ayrılmamış (*unallocated*) alanda bırakarak sağlam kısmı kullanıma açan tek dosyalık Windows PowerShell aracı.

[English](README.md) | [Türkçe](README_TR.md)

---

## Neden böyle bir araca ihtiyaç var?

Windows'un Tam Biçimlendirme (`format.com`) işlemi yalnızca yazmanın tamamen başarısız olduğu bozuk sektörleri ayırır. Ölmek üzere olan ama 1,5 saniye takılıp zorla cevap veren bir sektörü sağlam kabul eder. Böyle bir alan bölümün başına denk geldiğinde NTFS dosya tablosu yorgun yüzeye oturur ve zamanla donma ya da USB kopmaları yaşanır.

Mevcut araçların çoğu ya blok bazında milisaniye gecikmesi göstermez, ya USB üzerinden bozuk sektöre denk gelince kilitlenir, ya da kapalı kaynak `.exe` kurulumu ister.

`hdd-triage`, tüm bu işi harici bağımlılığı olmayan tek bir açık kaynak PowerShell betiğinde (`hdd-triage.ps1`) toplar:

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
3. Betiği çalıştırın:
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

Herhangi bir diske dokunmadan sözdizimi, C# derlemesi, güvenli aralık hesabı ve HTML harita üretimini doğrulamak için:

```powershell
.\tests\Test-HddTriage.ps1
```

## Lisans

MIT — detaylar için [LICENSE](LICENSE) dosyasına bakın.
