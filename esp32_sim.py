import datetime, os, socket, struct, threading, time
from PIL import Image

HOST, TCP_PORT, UDP_PORT = "127.0.0.1", 5000, 5001
OUT_PNG = os.path.expanduser("~/storage/downloads/tes_peta_esp32.png")
stop = threading.Event()

def recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("map_sender menutup koneksi")
        buf.extend(chunk)
    return bytes(buf)

def save_rgb565_png(raw, w, h, path):
    rgb = bytearray(w * h * 3)
    j = 0
    for i in range(0, len(raw), 2):
        v = (raw[i] << 8) | raw[i + 1]
        rgb[j] = ((v >> 11) & 0x1F) * 255 // 31
        rgb[j + 1] = ((v >> 5) & 0x3F) * 255 // 63
        rgb[j + 2] = (v & 0x1F) * 255 // 31
        j += 3
    Image.frombytes("RGB", (w, h), bytes(rgb)).save(path)

def udp_beacon():
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    while not stop.is_set():
        u.sendto(b"ESP32MAP", (HOST, UDP_PORT))
        time.sleep(1.5)
    u.close()

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind((HOST, TCP_PORT))
srv.listen(1)
threading.Thread(target=udp_beacon, daemon=True).start()
print(f"[SIM] Menunggu map_sender.py di {HOST}:{TCP_PORT}...")

conn = None
try:
    conn, addr = srv.accept()
    stop.set()
    print(f"[SIM] Tersambung dari {addr[0]}:{addr[1]}")
    conn.sendall(b"2")
    print("[SIM] Kirim tombol: pindah ke Tampilan 2 (Peta)")
    while True:
        magic = recv_exact(conn, 4)
        if magic == b"TIM1":
            (ep,) = struct.unpack("<I", recv_exact(conn, 4))
            ts = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc)
            print(f"[TIM1] Jam lokal: {ts.strftime('%Y-%m-%d %H:%M:%S')}")
        elif magic == b"WTH1":
            wid, night, ln = struct.unpack("<HBB", recv_exact(conn, 4))
            lbl = recv_exact(conn, ln).decode("ascii", "ignore")
            print(f"[WTH1] Cuaca ID={wid} | {'MALAM' if night else 'SIANG'} | {lbl}")
        elif magic == b"MAP1":
            w, h = struct.unpack("<HH", recv_exact(conn, 4))
            raw = recv_exact(conn, w * h * 2)
            save_rgb565_png(raw, w, h, OUT_PNG)
            print(f"[MAP1] Peta {w}x{h} ({len(raw)} byte) -> {OUT_PNG}")
        else:
            print(f"[?] Header tidak dikenal: {magic!r}")
            break
except KeyboardInterrupt:
    print("\n[SIM] Dihentikan.")
finally:
    stop.set()
    if conn is not None:
        conn.close()
    srv.close()
