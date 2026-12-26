## Jika proyek ini bermanfaat, Anda bisa memberikan donasi melalui [Saweria](https://saweria.co/sembron51)

## Bahan :
- Esp32 C3 Super mini
- Display TFT 2.8' SPI
- GY-BMP280 (Temperature sensor)
- Tact micro switch
- Resistor 2x 100k
- Software android
- Termux
- Termux.api
- termux.widget
- Api Key (openweatermap)
- Googgle Maps

## Fitur :
- Date and Clock
- Themperature real time (bmp280)
- Altimeter (bmp280)
- Weather Prediction (Via-openweathermap)
- GPS MINI MAPS (Auto) Termux Android
- Setting Wifi (Webportal)
- Battery Indicator (R100k)
- Display brightness level (TactSwitch)
  
# esp32-gps-map-garmin-mode

Program Termux dan installer peta navigasi, notifikasi Google Maps, serta cuaca OpenWeatherMap untuk ESP32-C3.

![Pratinjau Peta](./preview_map.png)

## Isi Repositori

| File / Folder | Fungsi |
| :--- | :--- |
| `installer_esp32.sh` | Skrip installer terpadu untuk Termux (dependensi, skrip utama, dan pintasan widget) |
| `map_sender.py` | Skrip utama pengirim frame peta, sinkronisasi waktu, navigasi Google Maps, dan cuaca ke ESP32-C3 melalui TCP port `5000` |
| `download_map.py` | Skrip pengunduh *tile* peta OpenStreetMap (OSM) untuk kebutuhan mode *offline* |
| `esp32_sim.py` | Simulator ESP32 di Termux untuk pengujian tanpa perangkat keras fisik |
| `preview_map.png` | Gambar pratinjau tampilan peta |
| `shortcuts/` | Pintasan Termux:Widget (`1_Peta_Online.sh`, `2_Download_Peta_Offline.sh`) |
| `shortcuts/tasks/` | Pintasan latar belakang Termux:Widget (`3_Stop_Peta.sh`) |

## Prasyarat

- Aplikasi **Termux**, **Termux:API**, dan **Termux:Widget** (pasang ketiganya dari sumber distribusi yang sama agar tanda tangan aplikasi cocok).
- Izin penyimpanan, lokasi, dan **Akses Notifikasi** untuk **Termux:API** di pengaturan Android (diperlukan agar notifikasi navigasi Google Maps dapat terbaca).
- **API Key OpenWeatherMap** milik sendiri (bisa dibuat melalui akun OpenWeatherMap).

## Instalasi Cepat di Termux

Jalankan satu perintah berikut di Termux untuk mengunduh dan menjalankan installer:

```bash
curl -fsSL [https://raw.githubusercontent.com/sembron51ppl/esp32-gps-map-garmin-mode/main/installer_esp32.sh](https://raw.githubusercontent.com/sembron51ppl/esp32-gps-map-garmin-mode/main/installer_esp32.sh) -o installer_esp32.sh && bash installer_esp32.sh
```

> **Catatan:** Jalankan perintah ini pada instalasi Termux baru atau bersih. Jika program sudah berjalan dan terkonfigurasi sebelumnya, cadangkan dulu file `map_sender.py` agar API key tidak tertimpa.

## Mengatur API Key OpenWeatherMap

Jika saat instalasi belum mengisi API key, buka `map_sender.py` di Termux:

```bash
nano ~/map_sender.py
```

Cari baris `OWM_API_KEY`, lalu ganti tulisan `MASUKKAN_API_KEY_OPENWEATHERMAP` dengan API key OpenWeatherMap Anda:

```python
OWM_API_KEY = "API_KEY_ANDA"
```

Simpan dengan menekan **CTRL + O** → **Enter**, lalu keluar dengan **CTRL + X**.

## Penggunaan lewat Termux:Widget

Tambahkan widget **Termux:Widget** ke layar utama HP. Tiga pintasan yang tersedia:

- **`1_Peta_Online.sh`** (`~/.shortcuts/`) — menjalankan pengirim data peta, navigasi, dan cuaca di layar terminal.
- **`2_Download_Peta_Offline.sh`** (`~/.shortcuts/`) — mengunduh *tile* peta OSM secara *offline* berdasarkan koordinat atau lokasi GPS.
- **`tasks/3_Stop_Peta.sh`** (`~/.shortcuts/tasks/`) — menghentikan layanan peta di latar belakang tanpa membuka jendela terminal.

## Peta Offline (`osm_cache`)

Folder `~/osm_cache` dibuat otomatis oleh `map_sender.py` saat pertama kali dijalankan dan akan mengisi *tile* peta secara otomatis ketika perangkat terhubung ke internet. Jika ingin menyiapkan peta *offline* sebelum bepergian, jalankan `download_map.py` atau pintasan `2_Download_Peta_Offline.sh`.
