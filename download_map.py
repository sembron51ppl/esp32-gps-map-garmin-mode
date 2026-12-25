import json
import math
import os
import subprocess
import time
import requests

CACHE_DIR = os.path.join(os.path.expanduser("~"), "osm_cache")
DELAY_SEC = 1.0
HEADERS = {"User-Agent": "ESP32C3-MiniMap/1.0 (DIY personal navigation)"}
PNG_SIG = b"\x89PNG\r\n\x1a\n"


def get_current_gps():
    print("Membaca lokasi HP saat ini...")
    for provider, tout in (("gps", 12), ("network", 8)):
        try:
            r = subprocess.run(
                ["termux-location", "-p", provider, "-r", "once"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=tout,
            )
            if r.returncode == 0 and r.stdout.strip():
                data = json.loads(r.stdout)
                lat = float(data["latitude"])
                lon = float(data["longitude"])
                if math.isfinite(lat) and math.isfinite(lon) and -90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0:
                    return lat, lon, provider.upper()
        except Exception:
            pass
    return None, None, None


def parse_points(raw):
    points = []
    for part in raw.split(";"):
        part = part.strip()
        if not part:
            continue
        coords = part.split(",")
        if len(coords) != 2:
            print(f"Format tidak valid (harus lat,lon): {part}")
            return []
        try:
            lat = float(coords[0].strip())
            lon = float(coords[1].strip())
        except ValueError:
            print(f"Angka koordinat tidak valid: {part}")
            return []
        if not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0):
            print(f"Koordinat di luar batas bumi: {part}")
            return []
        points.append((lat, lon))
    return points


def parse_zooms(raw):
    if not raw.strip():
        return [16]
    zooms = []
    for tok in raw.replace(",", " ").split():
        try:
            z = int(tok)
        except ValueError:
            return []
        if not (0 <= z <= 19):
            return []
        zooms.append(z)
    return sorted(set(zooms))


def latlon_to_tile(lat, lon, zoom):
    n = 1 << zoom
    lat_rad = math.radians(max(-85.0511, min(85.0511, lat)))
    xtile = int((lon + 180.0) / 360.0 * n)
    ytile = int((1.0 - math.log(math.tan(lat_rad) + 1.0 / math.cos(lat_rad)) / math.pi) / 2.0 * n)
    return max(0, min(n - 1, xtile)), max(0, min(n - 1, ytile))


def collect_tiles(points, radius_km, zooms):
    tiles = set()
    for lat, lon in points:
        dlat = radius_km / 111.32
        dlon = radius_km / (111.32 * max(0.01, math.cos(math.radians(lat))))
        for z in zooms:
            x1, y1 = latlon_to_tile(lat + dlat, lon - dlon, z)
            x2, y2 = latlon_to_tile(lat - dlat, lon + dlon, z)
            for x in range(min(x1, x2), max(x1, x2) + 1):
                for y in range(min(y1, y2), max(y1, y2) + 1):
                    tiles.add((z, x, y))
    return sorted(tiles)


def tile_path(z, x, y):
    return os.path.join(CACHE_DIR, str(z), str(x), f"{y}.png")


def main():
    print("=== Download Peta Offline (osm_cache) ===")
    print("1. Pakai lokasi GPS HP sekarang")
    print("2. Tempel koordinat dari Google Maps")
    pilihan = input("Pilih (1/2) [default 1]: ").strip() or "1"

    points = []
    if pilihan == "1":
        lat, lon, src = get_current_gps()
        if lat is None:
            print("Gagal baca lokasi. Pastikan GPS aktif atau pilih opsi 2.")
            return
        print(f"Lokasi terdeteksi ({src}): {lat:.5f}, {lon:.5f}")
        points = [(lat, lon)]
    elif pilihan == "2":
        print("Contoh 1 titik : -8.10000, 112.15000")
        print("Contoh rute    : -8.10000, 112.15000; -8.08000, 112.19000")
        raw = input("Tempel koordinat: ").strip()
        points = parse_points(raw)
        if not points:
            return
    else:
        print("Pilihan tidak dikenali.")
        return

    raw_rad = input("Radius kotak dalam km [default 3]: ").strip().replace(",", ".")
    try:
        radius_km = float(raw_rad) if raw_rad else 3.0
    except ValueError:
        print("Radius harus berupa angka.")
        return
    if not (0.2 <= radius_km <= 50.0):
        print("Gunakan radius antara 0.2 sampai 50 km.")
        return

    raw_zoom = input("Level zoom (mis. 16 atau 15,16) [default 16]: ").strip()
    zooms = parse_zooms(raw_zoom)
    if not zooms:
        print("Level zoom tidak valid (gunakan angka 0-19, disarankan 15-16).")
        return

    tiles = collect_tiles(points, radius_km, zooms)
    to_download = [
        t for t in tiles
        if not (os.path.exists(tile_path(*t)) and os.path.getsize(tile_path(*t)) > 0)
    ]

    total = len(tiles)
    baru = len(to_download)
    est_mb = (baru * 25) / 1024
    est_min = (baru * (DELAY_SEC + 0.3)) / 60

    print(f"\nTotal tile : {total} (sudah ada: {total - baru}, baru: {baru})")
    print(f"Perkiraan  : ~{est_mb:.1f} MB | waktu ~{est_min:.1f} menit")

    if baru == 0:
        print("Semua tile area ini sudah tersimpan di osm_cache.")
        return
    if baru > 1000:
        print("PERINGATAN: Lebih dari 1000 tile! Perkecil radius atau zoom agar tidak diblokir OSM.")
    if input("Lanjut download lewat Wi-Fi/Data? (y/n): ").strip().lower() != "y":
        print("Dibatalkan.")
        return

    session = requests.Session()
    session.headers.update(HEADERS)
    ok = 0
    gagal = 0

    try:
        for i, (z, x, y) in enumerate(to_download, start=1):
            fpath = tile_path(z, x, y)
            os.makedirs(os.path.dirname(fpath), exist_ok=True)
            url = f"https://tile.openstreetmap.org/{z}/{x}/{y}.png"
            tmp_path = fpath + ".tmp"

            try:
                resp = session.get(url, timeout=(3.0, 10.0))
                if resp.status_code in (403, 429):
                    print(f"\nDihentikan: server membalas HTTP {resp.status_code} (rate limit).")
                    break
                ctype = resp.headers.get("Content-Type", "").lower()
                if (
                    resp.status_code == 200
                    and len(resp.content) > 64
                    and resp.content.startswith(PNG_SIG)
                    and "image" in ctype
                ):
                    with open(tmp_path, "wb") as f:
                        f.write(resp.content)
                    os.replace(tmp_path, fpath)
                    ok += 1
                else:
                    gagal += 1
                    print(f"[{i}/{baru}] Lewat {z}/{x}/{y} (HTTP {resp.status_code})")
            except Exception as e:
                gagal += 1
                print(f"[{i}/{baru}] Gagal {z}/{x}/{y}: {e}")
            finally:
                if os.path.exists(tmp_path):
                    try:
                        os.remove(tmp_path)
                    except OSError:
                        pass

            if i % 20 == 0 or i == baru:
                print(f"Progres: {i}/{baru} (berhasil: {ok}, gagal: {gagal})")

            if i < baru:
                time.sleep(DELAY_SEC)
    except KeyboardInterrupt:
        print("\nDihentikan sementara. Jalankan ulang nanti untuk melanjutkan (resume).")

    print(f"\nSelesai! Berhasil disimpan: {ok}, gagal: {gagal}")


if __name__ == "__main__":
    main()
