#!/data/data/com.termux/files/usr/bin/bash
# Installer Lengkap ESP32-C3 MiniMap v3.1 BUGFIX (All-in-One)
# Mencakup:
#   - Track-Up OSM + Notifikasi Google Maps + OpenWeatherMap + Download Offline + Widget Shortcuts
#   - Panah navigasi biru bergradasi (patch-Blue-Navigation_Termux.txt)
#   - Reset state["page"] = 1 saat koneksi putus / OSError (patch-terbaru_termux_2.sh)
#   - Cache cuaca TTL 15 menit + simpan atomik dengan timestamp (patch-termux-v2.2_2.sh)
#   - HeadingTracker.slow_anchor untuk deteksi arah gerak pelan/jalan kaki 1 Hz (patch-termux-v2.2_2.sh)
#   - Perbaikan regex SLIGHT_LEFT saat nama jalan memuat kata "kanan" (patch-termux-v2.2_2.sh)
#   - Self-test lengkap (--uji) termasuk uji panah biru, TTL cache, slow_anchor & SLIGHT_LEFT
#   - Perbaikan v3.1: clip_text_px banner speedometer & NO GPS, timer time.monotonic(),
#     GPS_STALE_AFTER_S=35s, auto-clear kartu nav GMaps saat Termux:API error berturut-turut,
#     clamp math.asin di haversine_m, serta guard tipe bool/field opsional di parse_location_output

if ! command -v python >/dev/null 2>&1; then
    echo "Python belum tersedia. Memasang Python..."
    pkg install python -y || exit 1
fi

if ! python -c "import requests, PIL" >/dev/null 2>&1; then
    echo "Memasang dependensi Python (requests & Pillow)..."
    python -m pip install requests pillow || {
        echo "Gagal memasang requests/Pillow. Periksa koneksi internet dan pip."
        exit 1
    }
fi

if ! command -v termux-location >/dev/null 2>&1 || ! command -v termux-notification-list >/dev/null 2>&1; then
    echo "Memasang paket pendamping Termux:API..."
    pkg install termux-api -y || true
fi

OLD_OWM_KEY=""
if [ -f ~/map_sender.py ]; then
    OLD_OWM_KEY="$(python - << 'PYEOF'
import ast, os, re
p = os.path.expanduser("~/map_sender.py")
try:
    tree = ast.parse(open(p, "r", encoding="utf-8").read())
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for t in node.targets:
                if isinstance(t, ast.Name) and t.id == "OWM_API_KEY":
                    val = ast.literal_eval(node.value)
                    if isinstance(val, str):
                        val = val.strip()
                        if "MASUKKAN_" not in val and re.fullmatch(r"[A-Za-z0-9_-]{8,128}", val):
                            print(val)
except Exception:
    pass
PYEOF
)"
fi

if [ -f ~/map_sender.py ] && [ ! -f ~/map_sender_backup_v3.py ]; then
    cp ~/map_sender.py ~/map_sender_backup_v3.py && echo "Backup disimpan ke ~/map_sender_backup_v3.py"
fi

cat << 'EOF' > ~/map_sender.py
import calendar
from collections import deque
import io
import ipaddress
import json
import math
import os
import re
import select
import socket
import struct
import subprocess
import sys
import threading
import time
import unicodedata
import requests
from PIL import Image, ImageDraw, ImageFont

# === ISI API KEY OPENWEATHERMAP DI SINI ===
OWM_API_KEY = "MASUKKAN_API_KEY_OPENWEATHERMAP"
# ==========================================

TCP_PORT = 5000
UDP_PORT = 5001

WIDTH, HEIGHT = 240, 290
ZOOM = 16
MIN_MOVE_M = 5.0
GPS_STALE_AFTER_S = 35.0  # Batas umur fix (di atas 2 siklus retry gps 8s + network 5s) agar tidak berkedip palsu
WEATHER_INTERVAL_S = 900
WEATHER_CACHE_TTL_S = WEATHER_INTERVAL_S  # Cache >15 mnt tidak langsung dikirim agar ESP32 menunggu data baru
MIN_TILE_REQUEST_INTERVAL_S = 1.0  # Batasi request tile OSM maks 1/detik
MAX_TILE_QUEUE = 24

# === SETELAN TRACK-UP ===
TRACK_UP = True                  # True = peta ikut arah gerak, False = Utara di atas
HEADING_MIN_SPEED_KMH = 4.0      # Di bawah 4 km/j, tahan arah terakhir
HEADING_MIN_MOVE_M = 6.0         # Jarak gerak minimal utk validasi/fallback arah GPS
HEADING_MAX_ACC_M = 40.0         # Abaikan lonjakan GPS tidak akurat (> 40 m)
HEADING_REDRAW_DEG = 4.0         # Kirim frame baru bila arah berubah >= 4 derajat
HEADING_MIN_SEND_GAP_S = 0.40    # Cegah spam frame TCP saat berbelok
# ========================

GMAPS_PKG = "com.google.android.apps.maps"
NAV_POLL_ACTIVE_S = 1.0
NAV_POLL_IDLE_S = 3.0
NAV_CLEAR_MISSES = 3       # Anti-kedip saat Google Maps memperbarui belokan
NAV_ERROR_CLEAR_MISSES = 2 # Bersihkan kartu nav bila Termux:API error berturut-turut
NAV_MIN_SEND_GAP_S = 0.35  # Cegah spam frame TCP saat jarak berubah cepat

HOME_DIR = os.path.expanduser("~")
CACHE_DIR = os.path.join(HOME_DIR, "osm_cache")
LAST_IP_FILE = os.path.join(HOME_DIR, ".last_esp_ip")
WEATHER_CACHE_FILE = os.path.join(HOME_DIR, ".last_weather.json")
HEADERS = {"User-Agent": "ESP32C3-MiniMap/1.0 (DIY personal navigation)"}
PNG_SIG = b"\x89PNG\r\n\x1a\n"

AFFINE_MODE = getattr(getattr(Image, "Transform", Image), "AFFINE")
BILINEAR_FILTER = getattr(getattr(Image, "Resampling", Image), "BILINEAR")


def build_nav_arrow_sprite(size=28):
    S = 128

    def _qbez(p0, p1, p2, steps=10):
        pts = []
        for i in range(steps + 1):
            t = i / steps
            mt = 1.0 - t
            pts.append((
                mt * mt * p0[0] + 2.0 * mt * t * p1[0] + t * t * p2[0],
                mt * mt * p0[1] + 2.0 * mt * t * p1[1] + t * t * p2[1],
            ))
        return pts

    outer = []
    outer += _qbez((58.5, 22.0), (64.0, 9.0), (69.5, 22.0), 10)
    outer += _qbez((104.5, 98.0), (112.0, 115.0), (96.0, 110.5), 10)
    outer += _qbez((69.0, 102.0), (64.0, 100.0), (59.0, 102.0), 6)
    outer += _qbez((32.0, 110.5), (16.0, 115.0), (23.5, 98.0), 10)

    mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(mask).polygon(outer, fill=255)

    grad = Image.new("RGB", (S, S))
    gpx = grad.load()
    y_top, y_bot = 14, 114
    for y in range(S):
        t = max(0.0, min(1.0, (y - y_top) / (y_bot - y_top)))
        r = int(round(36 * (1.0 - t)))
        g = int(round(220 * (1.0 - t) + 148 * t))
        b = int(round(255 * (1.0 - t) + 234 * t))
        for x in range(S):
            gpx[x, y] = (r, g, b)

    gdraw = ImageDraw.Draw(grad)
    gdraw.polygon([(16, 114), (64, 79), (64, 104), (16, 118)], fill=(0, 114, 222))
    gdraw.polygon([(112, 114), (64, 79), (64, 104), (112, 118)], fill=(0, 102, 206))

    rgba = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    rgba.paste(grad, (0, 0), mask)
    resamp = getattr(getattr(Image, "Resampling", Image), "LANCZOS")
    return rgba.resize((size, size), resamp)


NAV_ARROW_SPRITE = build_nav_arrow_sprite(28)


def draw_nav_arrow(canvas, mx, my, arrow_deg):
    deg = arrow_deg % 360.0
    if deg < 0.1 or deg > 359.9:
        spr = NAV_ARROW_SPRITE
    else:
        spr = NAV_ARROW_SPRITE.rotate(-deg, resample=BILINEAR_FILTER, expand=True)
    canvas.paste(spr, (int(round(mx - spr.width / 2.0)), int(round(my - spr.height / 2.0))), spr)

os.makedirs(CACHE_DIR, exist_ok=True)
tile_session = requests.Session()
tile_session.headers.update(HEADERS)

lock = threading.Lock()
tile_queue = deque()
tile_pending = set()
state = {
    "stop": False,
    "page": 1,
    "lat": None,
    "lon": None,
    "loc_ts": None,  # time.monotonic() saat fix terakhir yang valid diterima
    "speed_kmh": 0.0,
    "heading": 0.0,
    "heading_valid": False,
    "src": "",
    "weather": None,
    "weather_seq": 0,
    "tile_seq": 0,
    "nav": None,
    "nav_seq": 0,
    "osm_retry_after": 0.0,
    "net_down_until": 0.0,
}

frame_had_missing = False


def _safe_float(val):
    if isinstance(val, bool) or val is None:
        return None
    try:
        out = float(val)
    except (TypeError, ValueError):
        return None
    return out if math.isfinite(out) else None


def is_location_stale(loc_ts, now_ts):
    """True jika belum pernah ada fix valid atau fix terakhir melewati batas umur."""
    ts = _safe_float(loc_ts)
    now_value = _safe_float(now_ts)
    if ts is None or now_value is None:
        return True
    return ts <= 0.0 or now_value < ts or (now_value - ts) > GPS_STALE_AFTER_S


def load_font(size):
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


FONT_BIG    = load_font(20)
FONT_STREET = load_font(13)
FONT_SM     = load_font(12)
FONT_XS     = load_font(11)

GMAPS_IGNORE_KEYWORDS = (
    "mengunduh",
    "download",
    "memperbarui peta",
    "updating map",
    "peta offline",
    "offline map",
    "berbagi lokasi",
    "location sharing",
    "linimasa",
    "timeline",
    "ulasan",
    "ulas ",
    "bagaimana pengalaman",
    "bagaimana tempat",
    "rate this",
    "leave a review",
    "kontribusi",
    "contribute",
    "terjadi kemacetan",
    "info lalu lintas",
    "traffic alert",
    "update lalu lintas",
)

MANEUVER_LABEL = {
    "STRAIGHT":     "Lurus terus",
    "LEFT":         "Belok kiri",
    "RIGHT":        "Belok kanan",
    "SLIGHT_LEFT":  "Agak ke kiri",
    "SLIGHT_RIGHT": "Agak ke kanan",
    "SHARP_LEFT":   "Tajam ke kiri",
    "SHARP_RIGHT":  "Tajam ke kanan",
    "UTURN_LEFT":   "Putar balik",
    "UTURN_RIGHT":  "Putar balik",
    "ROUNDABOUT":   "Bundaran",
    "EXIT":         "Jalur keluar",
    "ARRIVE":       "Sampai tujuan",
    "REROUTE":      "Hitung ulang",
}

MANEUVER_SHORT = {
    "STRAIGHT":     "LURUS",
    "LEFT":         "KIRI",
    "RIGHT":        "KANAN",
    "SLIGHT_LEFT":  "KIRI",
    "SLIGHT_RIGHT": "KANAN",
    "SHARP_LEFT":   "TAJAM",
    "SHARP_RIGHT":  "TAJAM",
    "UTURN_LEFT":   "PUTAR",
    "UTURN_RIGHT":  "PUTAR",
    "ROUNDABOUT":   "BUNDAR",
    "EXIT":         "KELUAR",
    "ARRIVE":       "TIBA",
    "REROUTE":      "RUTE..",
}

ARRIVE_PHRASES = (
    "anda telah tiba",
    "telah tiba",
    "sampai di tujuan",
    "tujuan anda ada di",
    "tujuan ada di",
    "you have arrived",
    "arrived at",
    "destination is on",
    "destination will be",
)

REROUTE_PHRASES = (
    "menghitung ulang",
    "mencari rute",
    "rerouting",
    "recalculating",
)

UTURN_PHRASES = (
    "putar balik",
    "berputar balik",
    "balik arah",
    "belok u",
    "u-turn",
    "uturn",
)

ETA_PAREN_RE = re.compile(r"\(([^)]*)\)")
ETA_RE = re.compile(
    r"\b((?:\d+\s*(?:jam|hr)\s*)?\d+\s*(?:mnt|menit|min)|\d+\s*(?:jam|hr)|\d+\s*j\s+\d+\s*(?:mnt|min|menit))\b",
    re.IGNORECASE,
)
DIST_RE = re.compile(
    r"\b(\d+(?:[.,]\d+)?)\s*(km|meter|mtr|m|mi|ft|yd)\b",
    re.IGNORECASE,
)
CLOCK_ETA_RE = re.compile(r"^\d{1,2}[:.]\d{2}$")
SEG_SPLIT_RE = re.compile(r"\s*[|\n]\s*|\s+[-\u2013\u2014]\s+")
LEAD_ACTION_RE = re.compile(
    r"^(?:"
    r"di\s+bundaran,?\s*(?:ambil\s+(?:jalur|jalan)\s+keluar(?:\s+ke[- ]?\d+)?)?|"
    r"at\s+(?:the\s+)?roundabout,?\s*(?:take\s+(?:the\s+)?(?:\d+(?:st|nd|rd|th)\s+)?exit)?|"
    r"di\s+(?:simpang|persimpangan|lampu\s+merah),?\s*|"
    r"belok\s+(?:tajam|sedikit|agak)?\s*(?:ke\s+)?(?:kiri|kanan)|"
    r"turn\s+(?:sharp|slight)?\s*(?:left|right)|"
    r"(?:agak|sedikit|serong)\s+(?:ke\s+)?(?:kiri|kanan)|"
    r"tetap\s+di\s+(?:jalur\s+|lajur\s+)?(?:kiri|kanan)|"
    r"ambil\s+(?:jalur\s+|lajur\s+)?(?:kiri|kanan)|"
    r"ambil\s+(?:jalur|jalan)\s+keluar(?:\s+ke[- ]?\d+)?|"
    r"take\s+(?:the\s+)?(?:\d+(?:st|nd|rd|th)\s+)?exit(?:\s+\d+)?|"
    r"putar\s+balik|berputar\s+balik|balik\s+arah|make\s+a\s+u-?turn|u-?turn|"
    r"merge\s+(?:left|right)|fork\s+(?:left|right)|"
    r"keep\s+(?:left|right)|stay\s+(?:left|right)|bear\s+(?:left|right)|"
    r"slight\s+(?:left|right)|sharp\s+(?:left|right)|"
    r"head\s+(?:north|south|east|west|northeast|northwest|southeast|southwest|straight)|"
    r"continue\s+(?:straight|on|onto)|go\s+straight|keep\s+going|proceed|"
    r"lurus\s+terus|terus\s+lurus|tetap\s+lurus|lanjutkan|ikuti\s+jalan|lurus|"
    r"ke\s+(?:arah\s+)?(?:timur\s+laut|tenggara|barat\s+daya|barat\s+laut|utara|selatan|timur|barat)"
    r")(?:\s*,\s*|\s+|$)",
    re.IGNORECASE,
)
LEAD_PREP_RE = re.compile(
    r"^(?:ke\s+arah|menuju\s+ke|menuju|ke|pada|di|melalui|via|"
    r"to\s+stay\s+on|untuk\s+melanjutkan\s+ke|untuk\s+masuk\s+ke|"
    r"onto|toward|towards|on|to)\s+",
    re.IGNORECASE,
)
INVALID_STREET_WORDS = {
    "kiri", "kanan", "lurus", "left", "right", "straight",
    "sebelah kiri", "sebelah kanan", "sini", "tujuan",
}


def angle_diff_deg(target, current):
    return ((target - current + 180.0) % 360.0) - 180.0


def haversine_m(lat1, lon1, lat2, lon2):
    R = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * R * math.asin(min(1.0, math.sqrt(max(0.0, a))))


def bearing_deg(lat1, lon1, lat2, lon2):
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dl = math.radians(lon2 - lon1)
    y = math.sin(dl) * math.cos(p2)
    x = math.cos(p1) * math.sin(p2) - math.sin(p1) * math.cos(p2) * math.cos(dl)
    return (math.degrees(math.atan2(y, x)) + 360.0) % 360.0


class HeadingTracker:
    def __init__(self, min_speed_kmh=4.0, min_move_m=6.0, max_accuracy_m=40.0):
        self.min_speed_kmh = min_speed_kmh
        self.min_move_m = min_move_m
        self.max_accuracy_m = max_accuracy_m
        self.heading = 0.0
        self.valid = False
        self.anchor = None
        self.slow_anchor = None

    def update(self, lat, lon, speed_kmh, raw_bearing, src, accuracy_m=None):
        if src != "GPS":
            return self.heading, self.valid
        if accuracy_m is not None and accuracy_m > self.max_accuracy_m:
            return self.heading, self.valid

        if self.anchor is None:
            self.anchor = (lat, lon)
            moved_m = 0.0
            course_brg = None
        else:
            moved_m = haversine_m(self.anchor[0], self.anchor[1], lat, lon)
            if moved_m >= self.min_move_m:
                course_brg = bearing_deg(self.anchor[0], self.anchor[1], lat, lon)
                self.anchor = (lat, lon)
            else:
                course_brg = None

        slow_min_m = max(12.0, self.min_move_m * 2.0)
        if self.slow_anchor is None:
            self.slow_anchor = (lat, lon)
            slow_moved_m = 0.0
        else:
            slow_moved_m = haversine_m(self.slow_anchor[0], self.slow_anchor[1], lat, lon)

        candidate = None
        if speed_kmh >= self.min_speed_kmh:
            if raw_bearing is not None and math.isfinite(raw_bearing) and 0.0 <= raw_bearing <= 360.0:
                rb = raw_bearing % 360.0
                if rb == 0.0:
                    if course_brg is not None:
                        candidate = 0.0 if abs(angle_diff_deg(0.0, course_brg)) <= 35.0 else course_brg
                    elif self.valid and abs(angle_diff_deg(0.0, self.heading)) <= 35.0:
                        candidate = 0.0
                    else:
                        candidate = None
                else:
                    candidate = rb
            elif course_brg is not None:
                candidate = course_brg
        elif (
            slow_moved_m >= slow_min_m
            and (accuracy_m is None or accuracy_m <= 20.0)
        ):
            candidate = bearing_deg(self.slow_anchor[0], self.slow_anchor[1], lat, lon)

        if candidate is None:
            return self.heading, self.valid

        self.slow_anchor = (lat, lon)
        if not self.valid:
            self.heading = candidate % 360.0
            self.valid = True
        else:
            diff = angle_diff_deg(candidate, self.heading)
            abs_d = abs(diff)
            if abs_d >= 3.0:
                alpha = 0.75 if abs_d >= 35.0 else 0.40
                self.heading = (self.heading + alpha * diff) % 360.0
        return self.heading, self.valid


def load_last_ip():
    try:
        with open(LAST_IP_FILE, "r") as f:
            candidate = f.read().strip()
        return str(ipaddress.IPv4Address(candidate))
    except (OSError, ValueError):
        return None


def save_last_ip(ip):
    try:
        with open(LAST_IP_FILE, "w") as f:
            f.write(ip)
    except OSError:
        pass


def sanitize_label(txt):
    clean = "".join(c for c in str(txt) if 32 <= ord(c) <= 126).strip().upper()[:16]
    return clean if clean else "CUACA"


def normalize_nav_text(val):
    if val is None:
        return ""
    txt = str(val)
    txt = txt.replace("\u00a0", " ").replace("\u2007", " ").replace("\u2009", " ").replace("\u202f", " ")
    txt = txt.replace("\u00b7", " | ").replace("\u2022", " | ")
    txt = txt.replace("\u2013", "-").replace("\u2014", "-")
    txt = unicodedata.normalize("NFKD", txt).encode("ascii", "ignore").decode("ascii")
    txt = re.sub(r"[ \t\r]+", " ", txt)
    txt = re.sub(r"\n+", "\n", txt)
    return txt.strip()


def format_distance_match(m):
    num = m.group(1).strip()
    unit = m.group(2).lower()
    if unit in ("meter", "mtr"):
        unit = "m"
    return f"{num} {unit}"


def format_eta_text(raw_eta):
    t = re.sub(r"\s+", " ", raw_eta.strip().lower())
    t = t.replace("menit", "mnt")
    return t


def split_eta_and_clean(text):
    eta = ""
    trip_dist = ""
    if not text:
        return [], eta, trip_dist

    def _replace_paren(match):
        nonlocal eta, trip_dist
        inner = match.group(1)
        em = ETA_RE.search(inner)
        dm = DIST_RE.search(inner)
        if em or dm:
            if em and not eta:
                eta = format_eta_text(em.group(1))
            if dm and not trip_dist:
                trip_dist = format_distance_match(dm)
            return " "
        return match.group(0)

    stripped = ETA_PAREN_RE.sub(_replace_paren, text)
    clean_segs = []
    for seg in SEG_SPLIT_RE.split(stripped):
        seg = seg.strip(" ,;:")
        if not seg:
            continue
        em = ETA_RE.search(seg)
        if em:
            if not eta:
                eta = format_eta_text(em.group(1))
            dm = DIST_RE.search(seg)
            if dm and not trip_dist:
                trip_dist = format_distance_match(dm)
            continue
        if CLOCK_ETA_RE.match(seg):
            continue
        clean_segs.append(seg)
    return clean_segs, eta, trip_dist


def detect_maneuver(text):
    t = text.lower()
    if any(p in t for p in ARRIVE_PHRASES):
        return "ARRIVE", ""
    if any(p in t for p in REROUTE_PHRASES):
        return "REROUTE", ""
    if any(p in t for p in UTURN_PHRASES):
        if re.search(r"\b(?:kiri|left)\b", t):
            return "UTURN_LEFT", ""
        return "UTURN_RIGHT", ""

    exit_num = ""
    m_ex = re.search(r"\b(?:keluar\s+ke|jalur\s+keluar\s+ke|jalan\s+keluar\s+ke|exit)\s*[- ]?(\d+)\b", t)
    if not m_ex:
        m_ex = re.search(r"\b(\d+)(?:st|nd|rd|th)\s+exit\b", t)
    if m_ex:
        try:
            n = int(m_ex.group(1))
            if 1 <= n <= 12:
                exit_num = str(n)
        except ValueError:
            pass

    if (
        "bundaran" in t
        or "roundabout" in t
        or "rotary" in t
        or re.search(r"\bkeluar\s+ke[- ]?\d+\b", t)
        or re.search(r"\b\d+(?:st|nd|rd|th)\s+exit\b", t)
    ):
        return "ROUNDABOUT", exit_num

    if re.search(r"\b(?:belok\s+tajam\s+(?:ke\s+)?kiri|tajam\s+(?:ke\s+)?kiri|sharp\s+left)\b", t):
        return "SHARP_LEFT", ""
    if re.search(r"\b(?:belok\s+tajam\s+(?:ke\s+)?kanan|tajam\s+(?:ke\s+)?kanan|sharp\s+right)\b", t):
        return "SHARP_RIGHT", ""

    if re.search(
        r"\b(?:belok\s+(?:sedikit|agak)\s+(?:ke\s+)?kiri|(?:agak|sedikit|serong)\s+(?:ke\s+)?kiri|"
        r"tetap\s+di\s+(?:jalur\s+|lajur\s+)?kiri|"
        r"ambil\s+(?:jalur\s+|lajur\s+)?kiri|"
        r"merge\s+left|fork\s+left|keep\s+left|stay\s+left|bear\s+left|slight\s+left)\b",
        t,
    ):
        return "SLIGHT_LEFT", ""
    if re.search(
        r"\b(?:belok\s+(?:sedikit|agak)\s+(?:ke\s+)?kanan|(?:agak|sedikit|serong)\s+(?:ke\s+)?kanan|"
        r"tetap\s+di\s+(?:jalur\s+|lajur\s+)?kanan|ambil\s+(?:jalur\s+|lajur\s+)?kanan|"
        r"merge\s+right|fork\s+right|keep\s+right|stay\s+right|bear\s+right|slight\s+right)\b",
        t,
    ):
        return "SLIGHT_RIGHT", ""

    if re.search(r"\b(?:belok\s+(?:ke\s+)?kiri|turn\s+left|ke\s+kiri|left\s+(?:onto|toward|towards|on))\b", t):
        return "LEFT", ""
    if re.search(r"\b(?:belok\s+(?:ke\s+)?kanan|turn\s+right|ke\s+kanan|right\s+(?:onto|toward|towards|on))\b", t):
        return "RIGHT", ""

    if re.search(r"\b(?:ambil\s+(?:jalan|jalur)\s+keluar|take\s+(?:the\s+)?exit|keluar\s+di|exit\s+(?:onto|toward|towards|at))\b", t):
        return "EXIT", ""

    if re.search(
        r"\b(?:lurus\s+terus|terus\s+lurus|tetap\s+lurus|lanjutkan|ikuti\s+jalan|melaju|lurus|"
        r"head\s+(?:north|south|east|west|northeast|northwest|southeast|southwest|straight)|"
        r"go\s+straight|continue\s+(?:straight|on|onto)|keep\s+going|proceed|"
        r"ke\s+(?:arah\s+)?(?:timur\s+laut|tenggara|barat\s+daya|barat\s+laut|utara|selatan|timur|barat))\b",
        t,
    ):
        return "STRAIGHT", ""

    return None, ""


def strip_action_prefix(seg):
    rem = seg.strip(" ,;:-")
    for _ in range(3):
        nxt = LEAD_ACTION_RE.sub("", rem, count=1).strip(" ,;:-")
        if nxt == rem:
            break
        rem = nxt
    for _ in range(2):
        nxt = LEAD_PREP_RE.sub("", rem, count=1).strip(" ,;:-")
        if nxt == rem:
            break
        rem = nxt
    return rem


def extract_street(clean_segs, maneuver, full_low):
    if maneuver == "ARRIVE":
        if "kiri" in full_low or "left" in full_low:
            return "Tujuan di kiri"
        if "kanan" in full_low or "right" in full_low:
            return "Tujuan di kanan"
    if maneuver == "REROUTE":
        return "Mencari rute baru"

    for seg in clean_segs:
        if DIST_RE.fullmatch(seg.strip()):
            continue
        no_dist = DIST_RE.sub("", seg).strip(" ,;:-")
        if not no_dist:
            continue
        rem = strip_action_prefix(no_dist)
        if rem and rem.lower() not in INVALID_STREET_WORDS and len(rem) >= 2:
            if not DIST_RE.fullmatch(rem):
                return rem

    return MANEUVER_LABEL.get(maneuver, "Navigasi aktif")


def parse_gmaps_item(item):
    if not isinstance(item, dict):
        return None
    if item.get("packageName") != GMAPS_PKG:
        return None

    title = normalize_nav_text(item.get("title", ""))
    content = normalize_nav_text(item.get("content", ""))
    big_text = normalize_nav_text(item.get("bigText", ""))
    sub_text = normalize_nav_text(item.get("subText", ""))
    extra_lines = []
    raw_lines = item.get("lines")
    if isinstance(raw_lines, list):
        for ln in raw_lines:
            t = normalize_nav_text(ln)
            if t:
                extra_lines.append(t)

    if not title and not content and not big_text and not extra_lines:
        return None

    all_raw = " | ".join(x for x in [title, content, big_text, sub_text, *extra_lines] if x)
    low_all = all_raw.lower()
    if any(k in low_all for k in GMAPS_IGNORE_KEYWORDS):
        return None

    title_segs, t_eta, t_trip = split_eta_and_clean(title)
    content_segs, c_eta, c_trip = split_eta_and_clean(content)
    extra_segs = []
    e_eta, e_trip = "", ""
    for src_txt in [big_text, sub_text, *extra_lines]:
        segs, se, st = split_eta_and_clean(src_txt)
        extra_segs.extend(segs)
        if not e_eta and se:
            e_eta = se
        if not e_trip and st:
            e_trip = st

    eta = t_eta or c_eta or e_eta
    trip_dist = t_trip or c_trip or e_trip
    clean_segs = title_segs + content_segs + extra_segs

    turn_dist = ""
    for group in (title_segs, content_segs, extra_segs):
        for seg in group:
            dm = DIST_RE.search(seg)
            if dm:
                turn_dist = format_distance_match(dm)
                break
        if turn_dist:
            break

    maneuver, exit_num = None, ""
    for candidate in (content, title, big_text, " | ".join(extra_lines)):
        if not candidate:
            continue
        m_res, m_ex = detect_maneuver(candidate)
        if m_res is not None:
            maneuver, exit_num = m_res, m_ex
            break

    score = 0
    if maneuver in ("ARRIVE", "REROUTE"):
        score += 12
    elif maneuver is not None:
        score += 10
    if turn_dist:
        score += 6
    if eta:
        score += 2
    if trip_dist:
        score += 2

    street_hint_hit = bool(
        re.search(r"\b(?:jl\.?|jalan|gg\.?|gang|st\.?|rd\.?|ave\.?|menuju|alun|tol)\b", low_all)
    )
    if street_hint_hit:
        score += 3

    if score < 6:
        return None

    if maneuver is None:
        maneuver = "STRAIGHT"

    dist_text = turn_dist if turn_dist else trip_dist
    street_text = extract_street(clean_segs, maneuver, low_all)
    nav_obj = {
        "maneuver": maneuver,
        "exit_num": exit_num,
        "dist": dist_text[:12],
        "street": street_text[:40],
        "eta": eta[:14],
    }
    return score, nav_obj


def parse_gmaps_notifications(items):
    if not isinstance(items, list):
        return None
    best_score = -1
    best_nav = None
    for item in items:
        res = parse_gmaps_item(item)
        if res is None:
            continue
        score, nav_obj = res
        if score > best_score:
            best_score = score
            best_nav = nav_obj
    return best_nav


def nav_signature(nav_obj):
    if nav_obj is None:
        return None
    return (
        nav_obj["maneuver"],
        nav_obj["exit_num"],
        nav_obj["dist"],
        nav_obj["street"],
        nav_obj["eta"],
    )


def fetch_notifications(timeout_s=4):
    try:
        r = subprocess.run(
            ["termux-notification-list"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout_s,
        )
    except FileNotFoundError:
        return None, "termux-notification-list tidak ditemukan (install termux-api)."
    except subprocess.TimeoutExpired:
        return None, "Timeout baca notifikasi Android."
    except Exception as e:
        return None, f"Gagal panggil Termux:API ({e})."

    if r.returncode != 0:
        err = (r.stderr or r.stdout or "").strip()[:100]
        return None, f"Termux:API error ({r.returncode}): {err}"

    raw = (r.stdout or "").strip()
    if not raw:
        return [], ""

    try:
        data = json.loads(raw)
    except Exception:
        return None, "Output termux-notification-list bukan JSON valid."

    if isinstance(data, dict) and "error" in data:
        return None, f"Izin/API: {str(data['error'])[:100]}"
    if not isinstance(data, list):
        return None, "Format JSON notifikasi tidak dikenali."
    return data, ""


def step_nav_poll_state(tracker, parsed, err, clear_misses=NAV_CLEAR_MISSES, error_clear_misses=NAV_ERROR_CLEAR_MISSES):
    """Perbarui state navigasi GMaps secara deterministik; kembalikan aksi ('set', 'clear', atau None)."""
    if err:
        tracker["err_streak"] += 1
        tracker["miss_streak"] = 0
        if tracker["err_streak"] >= error_clear_misses and tracker["last_sig"] is not None:
            tracker["last_sig"] = None
            return "clear_error"
        return None

    tracker["err_streak"] = 0
    if parsed is not None:
        tracker["miss_streak"] = 0
        sig = nav_signature(parsed)
        if sig != tracker["last_sig"]:
            tracker["last_sig"] = sig
            return "set"
        return None

    tracker["miss_streak"] += 1
    if tracker["miss_streak"] >= clear_misses and tracker["last_sig"] is not None:
        tracker["last_sig"] = None
        return "clear"
    return None


def gmaps_nav_worker():
    tracker = {"miss_streak": 0, "err_streak": 0, "last_sig": None}
    warn_msg_last = ""

    while True:
        with lock:
            if state["stop"]:
                return
            cur_page = state["page"]

        if cur_page != 2:
            sleep_responsive(NAV_POLL_IDLE_S, break_on_page2=True)
            continue

        items, err = fetch_notifications(timeout_s=4)
        parsed = None
        if err:
            if err != warn_msg_last:
                print(f"Info Navigasi GMaps: {err}")
                warn_msg_last = err
        else:
            warn_msg_last = ""
            parsed = parse_gmaps_notifications(items)

        action = step_nav_poll_state(tracker, parsed, err)
        if action == "set":
            with lock:
                state["nav"] = parsed
                state["nav_seq"] += 1
            print(f"NAV GMaps: {parsed['maneuver']} {parsed['dist']} | {parsed['street']}")
        elif action == "clear":
            with lock:
                state["nav"] = None
                state["nav_seq"] += 1
            print("NAV GMaps: selesai / kembali ke mode speedometer.")
        elif action == "clear_error":
            with lock:
                state["nav"] = None
                state["nav_seq"] += 1
            print("NAV GMaps: dibersihkan karena Termux:API error berturut-turut.")

        sleep_responsive(12.0 if err else NAV_POLL_ACTIVE_S)


def load_cached_weather(max_age_s=WEATHER_CACHE_TTL_S):
    try:
        with open(WEATHER_CACHE_FILE, "r") as f:
            d = json.load(f)
        if isinstance(d, dict) and "id" in d and "label" in d:
            if isinstance(d["id"], bool):
                return None
            wid = int(d["id"])
            if not (0 <= wid <= 65535):
                return None
            if max_age_s is not None:
                raw_ts = d.get("ts")
                if isinstance(raw_ts, bool) or not isinstance(raw_ts, (int, float)):
                    return None
                ts = float(raw_ts)
                if not math.isfinite(ts):
                    return None
                age_s = time.time() - ts
                if age_s < -30.0 or age_s >= max_age_s:
                    return None
            night_value = d.get("night", False)
            night = night_value if isinstance(night_value, bool) else str(night_value).lower() in ("1", "true", "yes")
            return {
                "id": wid,
                "night": night,
                "label": sanitize_label(d["label"]),
            }
    except Exception:
        pass
    return None


def map_weather_label(wid):
    if wid in (202, 212, 502, 503, 504, 522):
        return "HEAVY"
    if 200 <= wid < 300:
        return "BADAI"
    if 300 <= wid < 400:
        return "GERIMIS"
    if 500 <= wid < 600:
        return "HUJAN"
    if 600 <= wid < 700:
        return "SALJU"
    if 700 <= wid < 800:
        return "KABUT"
    if wid == 800:
        return "CERAH"
    return "BERAWAN"


def parse_location_output(provider, raw_stdout):
    d = json.loads(raw_stdout)
    lat = _safe_float(d.get("latitude"))
    lon = _safe_float(d.get("longitude"))
    if lat is None or lon is None or not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0):
        return None
    raw_spd = _safe_float(d.get("speed", 0.0)) if provider == "gps" else None
    spd_kmh = raw_spd * 3.6 if raw_spd is not None else 0.0
    if not math.isfinite(spd_kmh) or spd_kmh < 1.0:
        spd_kmh = 0.0
    raw_brg = _safe_float(d.get("bearing", None)) if provider == "gps" else None
    brg = raw_brg if (raw_brg is not None and 0.0 <= raw_brg <= 360.0) else None
    raw_acc = _safe_float(d.get("accuracy", None))
    acc = raw_acc if (raw_acc is not None and raw_acc >= 0.0) else None
    return lat, lon, spd_kmh, brg, provider.upper(), acc


def query_provider(provider, tout):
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
            return parse_location_output(provider, r.stdout)
    except Exception:
        pass
    return None


def sleep_responsive(total_sec, break_on_page2=False):
    end = time.monotonic() + total_sec
    while time.monotonic() < end:
        with lock:
            if state["stop"]:
                return
            if break_on_page2 and state["page"] == 2:
                return
        time.sleep(0.2)


def gps_worker():
    gps_fail_streak = 0
    gps_backoff_until = 0.0
    heading_tracker = HeadingTracker(HEADING_MIN_SPEED_KMH, HEADING_MIN_MOVE_M, HEADING_MAX_ACC_M)

    while True:
        with lock:
            if state["stop"]:
                return
            cur_page = state["page"]

        now = time.monotonic()
        loc = None
        if now >= gps_backoff_until:
            loc = query_provider("gps", 8)
            if loc is not None:
                gps_fail_streak = 0
                gps_backoff_until = 0.0
            else:
                gps_fail_streak += 1
                if gps_fail_streak >= 2:
                    gps_backoff_until = time.monotonic() + 15.0

        if loc is None:
            loc = query_provider("network", 5)

        if loc is not None:
            lat, lon, spd_kmh, brg, src, acc = loc
            hdg, hdg_ok = heading_tracker.update(lat, lon, spd_kmh, brg, src, acc)
            with lock:
                state["lat"] = lat
                state["lon"] = lon
                state["loc_ts"] = time.monotonic()
                state["speed_kmh"] = spd_kmh
                state["heading"] = hdg
                state["heading_valid"] = hdg_ok
                state["src"] = src
            delay = 1.0 if cur_page == 2 else 10.0
        else:
            delay = 2.5

        sleep_responsive(delay, break_on_page2=(cur_page == 1))


def weather_worker():
    w_session = requests.Session()
    w_session.headers.update(HEADERS)
    owm_next_try = 0.0
    warned_key = False

    while True:
        with lock:
            if state["stop"]:
                return
            lat, lon = state["lat"], state["lon"]
            net_down_until = state["net_down_until"]

        valid_key = bool(OWM_API_KEY and "MASUKKAN_" not in OWM_API_KEY)
        if not valid_key and not warned_key:
            print("Catatan: OWM_API_KEY belum diisi, cuaca Tampilan 1 tetap TUNGGU.")
            warned_key = True

        now = time.monotonic()
        if valid_key and lat is not None and now >= net_down_until and now >= owm_next_try:
            url = (
                f"https://api.openweathermap.org/data/2.5/weather"
                f"?lat={lat:.5f}&lon={lon:.5f}&appid={OWM_API_KEY}&units=metric"
            )
            try:
                r = w_session.get(url, timeout=(3.0, 6.0))
                if r.status_code == 200:
                    d = r.json()
                    wid = int(d["weather"][0]["id"])
                    if not (0 <= wid <= 65535):
                        raise ValueError("Weather ID di luar rentang uint16")
                    dt = int(d.get("dt", time.time()))
                    sr = int(d.get("sys", {}).get("sunrise", 0))
                    ss = int(d.get("sys", {}).get("sunset", 0))
                    if sr and ss:
                        is_night = dt < sr or dt > ss
                    else:
                        hr = time.localtime().tm_hour
                        is_night = hr < 6 or hr >= 18

                    wdata = {
                        "id": wid,
                        "night": bool(is_night),
                        "label": map_weather_label(wid),
                    }
                    cache_tmp = WEATHER_CACHE_FILE + ".tmp"
                    try:
                        with open(cache_tmp, "w") as f:
                            json.dump({**wdata, "ts": time.time()}, f)
                        os.replace(cache_tmp, WEATHER_CACHE_FILE)
                    except OSError:
                        try:
                            if os.path.exists(cache_tmp):
                                os.remove(cache_tmp)
                        except OSError:
                            pass
                    with lock:
                        state["weather"] = wdata
                        state["weather_seq"] += 1
                        state["net_down_until"] = 0.0
                    owm_next_try = time.monotonic() + WEATHER_INTERVAL_S
                    print(f"Cuaca OWM diperbarui: {wdata['label']} (ID {wid})")
                elif r.status_code in (401, 403):
                    owm_next_try = time.monotonic() + 300.0
                    print(f"OWM ditolak (HTTP {r.status_code}) — cek API key!")
                elif r.status_code == 429:
                    owm_next_try = time.monotonic() + 180.0
                    print("OWM rate limit (HTTP 429), jeda 3 menit.")
                else:
                    owm_next_try = time.monotonic() + 60.0
                    print(f"OWM HTTP {r.status_code}")
            except requests.RequestException:
                with lock:
                    state["net_down_until"] = max(state["net_down_until"], time.monotonic() + 20.0)
                owm_next_try = time.monotonic() + 20.0
            except Exception as e:
                owm_next_try = time.monotonic() + 60.0
                print("Gagal parse OWM:", e)

        sleep_responsive(1.0)


def enqueue_tile(z, x, y):
    key = (z, x, y)
    with lock:
        if state["stop"] or state["page"] != 2:
            return
        if time.monotonic() < max(state["net_down_until"], state["osm_retry_after"]):
            return
        if key in tile_pending:
            return
        while len(tile_queue) >= MAX_TILE_QUEUE:
            old = tile_queue.popleft()
            tile_pending.discard(old)
        tile_queue.append(key)
        tile_pending.add(key)


def tile_worker():
    last_req = 0.0
    while True:
        with lock:
            if state["stop"]:
                return
            if state["page"] != 2 or time.monotonic() < max(state["net_down_until"], state["osm_retry_after"]):
                for item in list(tile_queue):
                    tile_pending.discard(item)
                tile_queue.clear()
                key = None
            elif tile_queue:
                key = tile_queue.popleft()
            else:
                key = None

        if key is None:
            time.sleep(0.2)
            continue

        z, x, y = key
        fpath = os.path.join(CACHE_DIR, str(z), str(x), f"{y}.png")
        tmp_path = fpath + ".tmp"
        try:
            if os.path.exists(fpath) and os.path.getsize(fpath) > 0:
                continue

            abort = False
            while True:
                with lock:
                    if state["stop"] or state["page"] != 2:
                        abort = True
                        break
                    if time.monotonic() < max(state["net_down_until"], state["osm_retry_after"]):
                        abort = True
                        break
                wait_s = MIN_TILE_REQUEST_INTERVAL_S - (time.monotonic() - last_req)
                if wait_s <= 0:
                    break
                time.sleep(min(0.1, wait_s))
            if abort:
                continue

            last_req = time.monotonic()
            url = f"https://tile.openstreetmap.org/{z}/{x}/{y}.png"
            resp = tile_session.get(url, timeout=(2.5, 4.0))
            if resp.status_code in (403, 429):
                with lock:
                    state["osm_retry_after"] = max(state["osm_retry_after"], time.monotonic() + 300.0)
                continue
            if resp.status_code >= 500:
                with lock:
                    state["osm_retry_after"] = max(state["osm_retry_after"], time.monotonic() + 30.0)
                continue
            if resp.status_code != 200:
                with lock:
                    state["osm_retry_after"] = max(state["osm_retry_after"], time.monotonic() + 60.0)
                continue

            ctype = resp.headers.get("Content-Type", "").lower()
            if len(resp.content) > 64 and resp.content.startswith(PNG_SIG) and "image" in ctype:
                with Image.open(io.BytesIO(resp.content)) as im:
                    im.load()
                os.makedirs(os.path.dirname(fpath), exist_ok=True)
                with open(tmp_path, "wb") as f:
                    f.write(resp.content)
                os.replace(tmp_path, fpath)
                with lock:
                    state["net_down_until"] = 0.0
                    state["osm_retry_after"] = 0.0
                    state["tile_seq"] += 1
            else:
                with lock:
                    state["osm_retry_after"] = max(state["osm_retry_after"], time.monotonic() + 30.0)
        except requests.RequestException:
            with lock:
                state["net_down_until"] = max(state["net_down_until"], time.monotonic() + 20.0)
        except Exception:
            with lock:
                state["osm_retry_after"] = max(state["osm_retry_after"], time.monotonic() + 30.0)
        finally:
            if os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass
            with lock:
                tile_pending.discard(key)


def connect_tcp(ip):
    s = socket.create_connection((ip, TCP_PORT), timeout=2.0)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s.settimeout(3.5)  # Di bawah FRAME_DEADLINE_MS (4.0s) pada ESP32-C3
    return s


def find_and_connect_esp():
    cached = load_last_ip()
    if cached:
        try:
            s = connect_tcp(cached)
            print(f"Terhubung ke ESP32-C3 ({cached})")
            return s
        except OSError:
            pass

    print("Menunggu sinyal otomatis dari ESP32-C3...")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as u:
        u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        u.bind(("", UDP_PORT))
        u.settimeout(1.0)
        while True:
            try:
                data, addr = u.recvfrom(64)
            except socket.timeout:
                continue
            if data.startswith(b"ESP32MAP"):
                ip = addr[0]
                try:
                    s = connect_tcp(ip)
                    save_last_ip(ip)
                    print(f"ESP32-C3 ditemukan otomatis ({ip})")
                    return s
                except OSError:
                    pass


def check_esp_page(sock, current_page, wait_s=0.0):
    rlist, _, _ = select.select([sock], [], [], wait_s)
    if not rlist:
        return current_page
    data = sock.recv(64)
    if data == b"":
        raise OSError("ESP32 menutup koneksi")
    for ch in data:
        if ch == ord("1"):
            current_page = 1
        elif ch == ord("2"):
            current_page = 2
    return current_page


def send_time_sync(sock):
    local_epoch = int(calendar.timegm(time.localtime()))
    sock.sendall(struct.pack("<4sI", b"TIM1", local_epoch))


def send_weather(sock, wdata):
    label = sanitize_label(wdata["label"]).encode("ascii", "ignore")[:16]
    weather_id = int(wdata["id"])
    if not (0 <= weather_id <= 65535):
        raise ValueError("Weather ID di luar rentang protokol uint16")
    hdr = struct.pack(
        "<4sHBB",
        b"WTH1",
        weather_id,
        1 if wdata["night"] else 0,
        len(label),
    )
    sock.sendall(hdr + label)


def latlon_to_global_px(lat, lon, zoom):
    n = 2.0 ** zoom
    x = (lon + 180.0) / 360.0 * n * 256.0
    lat_rad = math.radians(max(-85.0511, min(85.0511, lat)))
    y = (1.0 - math.log(math.tan(lat_rad) + 1.0 / math.cos(lat_rad)) / math.pi) / 2.0 * n * 256.0
    return x, y


def get_tile(z, x, y):
    global frame_had_missing
    max_t = 1 << z
    x = x % max_t
    if y < 0 or y >= max_t:
        return Image.new("RGB", (256, 256), (230, 230, 230))

    fpath = os.path.join(CACHE_DIR, str(z), str(x), f"{y}.png")
    if os.path.exists(fpath) and os.path.getsize(fpath) > 0:
        try:
            with Image.open(fpath) as im:
                return im.convert("RGB")
        except Exception:
            try:
                os.remove(fpath)
            except OSError:
                pass

    frame_had_missing = True
    enqueue_tile(z, x, y)
    return Image.new("RGB", (256, 256), (220, 220, 220))


def rotated_viewport_corners_global(cx, cy, mx, my, width, height, heading_deg, pad=2):
    rad = math.radians(heading_deg)
    cos_t = math.cos(rad)
    sin_t = math.sin(rad)
    pts = []
    for sx, sy in (
        (-pad, -pad),
        (width + pad, -pad),
        (-pad, height + pad),
        (width + pad, height + pad),
    ):
        dx = sx - mx
        dy = sy - my
        gx = cx + dx * cos_t - dy * sin_t
        gy = cy + dx * sin_t + dy * cos_t
        pts.append((gx, gy))
    return pts, cos_t, sin_t


def tile_intersects_screen(tx, ty, cx, cy, mx, my, width, height, cos_t, sin_t, pad=2):
    x0, x1 = tx * 256, (tx + 1) * 256
    y0, y1 = ty * 256, (ty + 1) * 256
    sxs = []
    sys_ = []
    for gx, gy in ((x0, y0), (x1, y0), (x0, y1), (x1, y1)):
        dx = gx - cx
        dy = gy - cy
        sxs.append(mx + dx * cos_t + dy * sin_t)
        sys_.append(my - dx * sin_t + dy * cos_t)
    return (
        max(sxs) >= -pad
        and min(sxs) <= width + pad
        and max(sys_) >= -pad
        and min(sys_) <= height + pad
    )


def render_track_up_map_layer(cx, cy, zoom, mx, my, heading_deg):
    norm_h = heading_deg % 360.0
    if norm_h < 0.1 or norm_h > 359.9:
        x0 = int(round(cx - mx))
        y0 = int(round(cy - my))
        canvas = Image.new("RGB", (WIDTH, HEIGHT), (220, 220, 220))
        tx_min, tx_max = x0 // 256, (x0 + WIDTH - 1) // 256
        ty_min, ty_max = y0 // 256, (y0 + HEIGHT - 1) // 256
        for tx in range(tx_min, tx_max + 1):
            for ty in range(ty_min, ty_max + 1):
                canvas.paste(get_tile(zoom, tx, ty), (tx * 256 - x0, ty * 256 - y0))
        return canvas

    corners, cos_t, sin_t = rotated_viewport_corners_global(cx, cy, mx, my, WIDTH, HEIGHT, norm_h, pad=2)
    ox = int(math.floor(min(p[0] for p in corners)))
    oy = int(math.floor(min(p[1] for p in corners)))
    gx_max = int(math.ceil(max(p[0] for p in corners)))
    gy_max = int(math.ceil(max(p[1] for p in corners)))
    src_w = max(1, gx_max - ox)
    src_h = max(1, gy_max - oy)

    src_buf = Image.new("RGB", (src_w, src_h), (220, 220, 220))
    tx_min, tx_max = ox // 256, (gx_max - 1) // 256
    ty_min, ty_max = oy // 256, (gy_max - 1) // 256
    for tx in range(tx_min, tx_max + 1):
        for ty in range(ty_min, ty_max + 1):
            if tile_intersects_screen(tx, ty, cx, cy, mx, my, WIDTH, HEIGHT, cos_t, sin_t, pad=2):
                src_buf.paste(get_tile(zoom, tx, ty), (tx * 256 - ox, ty * 256 - oy))

    a = cos_t
    b = -sin_t
    c = (cx - ox) - mx * cos_t + my * sin_t
    d = sin_t
    e = cos_t
    f = (cy - oy) - mx * sin_t - my * cos_t
    return src_buf.transform(
        (WIDTH, HEIGHT),
        AFFINE_MODE,
        (a, b, c, d, e, f),
        resample=BILINEAR_FILTER,
        fillcolor=(220, 220, 220),
    )


def rotate_pts(pts, cx, cy, deg):
    rad = math.radians(deg)
    c, s = math.cos(rad), math.sin(rad)
    return [(cx + px * c - py * s, cy + px * s + py * c) for px, py in pts]


def text_size(draw, txt, font):
    bb = draw.textbbox((0, 0), txt, font=font)
    return bb[2] - bb[0], bb[3] - bb[1]


def clip_text_px(draw, txt, font, max_w):
    if not txt or max_w <= 0:
        return ""
    w, _ = text_size(draw, txt, font)
    if w <= max_w:
        return txt
    ell = ".."
    cur = txt
    while cur and text_size(draw, cur + ell, font)[0] > max_w:
        cur = cur[:-1]
    return (cur.rstrip() + ell) if cur else ""


def draw_centered_text(draw, cx, cy, txt, font, fill):
    bb = draw.textbbox((0, 0), txt, font=font)
    tw, th = bb[2] - bb[0], bb[3] - bb[1]
    draw.text((cx - tw / 2.0 - bb[0], cy - th / 2.0 - bb[1]), txt, font=font, fill=fill)


def draw_compass_badge(draw, heading_deg):
    cx, cy = 214, 264
    r_ring = 13
    draw.ellipse(
        (cx - r_ring, cy - r_ring, cx + r_ring, cy + r_ring),
        fill=(30, 37, 47),
        outline=(255, 255, 255),
        width=1,
    )
    n_pts = rotate_pts([(0, -10), (-3.5, 0), (3.5, 0)], cx, cy, -heading_deg)
    s_pts = rotate_pts([(0, 9), (-3.5, 0), (3.5, 0)], cx, cy, -heading_deg)
    draw.polygon(n_pts, fill=(235, 52, 46))
    draw.polygon(s_pts, fill=(210, 215, 220))
    draw.ellipse((cx - 2, cy - 2, cx + 2, cy + 2), fill=(255, 255, 255))

    rad = math.radians(heading_deg)
    nx = cx - math.sin(rad) * r_ring
    ny = cy - math.cos(rad) * r_ring
    draw.ellipse(
        (nx - 6, ny - 6, nx + 6, ny + 6),
        fill=(225, 42, 36),
        outline=(255, 255, 255),
        width=1,
    )
    draw_centered_text(draw, nx, ny, "N", FONT_XS, (255, 255, 255))


def draw_arrowhead(draw, tip_x, tip_y, dx, dy, length=13, half_w=9, color=(255, 255, 255)):
    norm = math.hypot(dx, dy)
    if norm < 1e-6:
        return
    ux, uy = dx / norm, dy / norm
    bx = tip_x - ux * length
    by = tip_y - uy * length
    px, py = -uy, ux
    draw.polygon(
        [(tip_x, tip_y), (bx + px * half_w, by + py * half_w), (bx - px * half_w, by - py * half_w)],
        fill=color,
    )


def draw_joint_dot(draw, x, y, r=3, color=(255, 255, 255)):
    draw.ellipse((x - r, y - r, x + r, y + r), fill=color)


def draw_turn_icon(draw, maneuver, exit_num, bg_col):
    fg = (255, 255, 255)
    dim = (190, 225, 205)

    if maneuver == "STRAIGHT":
        draw.line([(40, 62), (40, 24)], fill=fg, width=6)
        draw_arrowhead(draw, 40, 14, 0, -1, 14, 10, fg)
    elif maneuver == "LEFT":
        draw.line([(50, 62), (50, 34), (26, 34)], fill=fg, width=6)
        draw_joint_dot(draw, 50, 34, 3, fg)
        draw_arrowhead(draw, 15, 34, -1, 0, 13, 10, fg)
    elif maneuver == "RIGHT":
        draw.line([(30, 62), (30, 34), (54, 34)], fill=fg, width=6)
        draw_joint_dot(draw, 30, 34, 3, fg)
        draw_arrowhead(draw, 65, 34, 1, 0, 13, 10, fg)
    elif maneuver == "SLIGHT_LEFT":
        draw.line([(48, 62), (48, 44), (27, 23)], fill=fg, width=6)
        draw_joint_dot(draw, 48, 44, 3, fg)
        draw_arrowhead(draw, 19, 15, -1, -1, 14, 10, fg)
    elif maneuver == "SLIGHT_RIGHT":
        draw.line([(32, 62), (32, 44), (53, 23)], fill=fg, width=6)
        draw_joint_dot(draw, 32, 44, 3, fg)
        draw_arrowhead(draw, 61, 15, 1, -1, 14, 10, fg)
    elif maneuver == "SHARP_LEFT":
        draw.line([(52, 62), (52, 24), (27, 48)], fill=fg, width=6)
        draw_joint_dot(draw, 52, 24, 3, fg)
        draw_arrowhead(draw, 19, 56, -1, 1, 13, 9, fg)
    elif maneuver == "SHARP_RIGHT":
        draw.line([(28, 62), (28, 24), (53, 48)], fill=fg, width=6)
        draw_joint_dot(draw, 28, 24, 3, fg)
        draw_arrowhead(draw, 61, 56, 1, 1, 13, 9, fg)
    elif maneuver == "UTURN_RIGHT":
        draw.arc((26, 15, 54, 43), start=180, end=360, fill=fg, width=6)
        draw.line([(29, 61), (29, 29)], fill=fg, width=6)
        draw.line([(51, 29), (51, 49)], fill=fg, width=6)
        draw_arrowhead(draw, 51, 61, 0, 1, 13, 9, fg)
    elif maneuver == "UTURN_LEFT":
        draw.arc((26, 15, 54, 43), start=180, end=360, fill=fg, width=6)
        draw.line([(51, 61), (51, 29)], fill=fg, width=6)
        draw.line([(29, 29), (29, 49)], fill=fg, width=6)
        draw_arrowhead(draw, 29, 61, 0, 1, 13, 9, fg)
    elif maneuver == "ROUNDABOUT":
        draw.ellipse((25, 22, 55, 52), outline=fg, width=5)
        draw.line([(40, 62), (40, 50)], fill=fg, width=5)
        draw.line([(49, 28), (58, 19)], fill=fg, width=5)
        draw_arrowhead(draw, 65, 12, 1, -1, 11, 8, fg)
        if exit_num:
            draw_centered_text(draw, 40, 37, exit_num, FONT_SM, fg)
    elif maneuver == "EXIT":
        draw.line([(31, 62), (31, 22)], fill=dim, width=5)
        draw.line([(31, 48), (54, 25)], fill=fg, width=6)
        draw_joint_dot(draw, 31, 48, 3, fg)
        draw_arrowhead(draw, 62, 17, 1, -1, 13, 9, fg)
    elif maneuver == "ARRIVE":
        draw.ellipse((27, 15, 53, 41), fill=fg)
        draw.polygon([(29, 34), (51, 34), (40, 58)], fill=fg)
        draw.ellipse((34, 22, 46, 34), fill=bg_col)
    elif maneuver == "REROUTE":
        draw.arc((24, 24, 56, 56), start=30, end=330, fill=fg, width=5)
        draw_arrowhead(draw, 55, 38, 0.45, 0.89, 11, 8, fg)
    else:
        draw.line([(40, 62), (40, 24)], fill=fg, width=6)
        draw_arrowhead(draw, 40, 14, 0, -1, 14, 10, fg)


def render_map(lat, lon, zoom, speed_kmh, bearing, src_label, net_status, nav=None, track_up=TRACK_UP):
    global frame_had_missing
    frame_had_missing = False

    if bearing is None or not math.isfinite(bearing):
        heading = 0.0
    else:
        heading = float(bearing) % 360.0

    mx = WIDTH // 2
    my = 192 if track_up else 174
    map_heading = heading if track_up else 0.0
    arrow_deg = 0.0 if track_up else heading

    cx, cy = latlon_to_global_px(lat, lon, zoom)
    canvas = render_track_up_map_layer(cx, cy, zoom, mx, my, map_heading)
    draw = ImageDraw.Draw(canvas)

    draw_nav_arrow(canvas, mx, my, arrow_deg)

    if nav is not None:
        maneuver = nav["maneuver"]
        if maneuver == "REROUTE":
            bg_col = (145, 84, 0)
        elif maneuver == "ARRIVE":
            bg_col = (0, 108, 122)
        else:
            bg_col = (13, 101, 61)

        draw.rounded_rectangle((8, 6, 232, 74), radius=10, fill=bg_col)
        draw_turn_icon(draw, maneuver, nav["exit_num"], bg_col)
        draw.line([(70, 14), (70, 66)], fill=(255, 255, 255), width=1)

        area_x = 76
        area_w = 225 - area_x

        spd_txt = f"{int(round(speed_kmh))} km/j"
        spd_w, _ = text_size(draw, spd_txt, FONT_SM)
        draw.text((225 - spd_w, 15), spd_txt, fill=(215, 248, 222), font=FONT_SM)

        dist_main = nav["dist"] if nav["dist"] else MANEUVER_SHORT.get(maneuver, "NAV")
        dist_max_w = max(40, area_w - spd_w - 6)
        dist_draw = clip_text_px(draw, dist_main, FONT_BIG, dist_max_w)
        draw.text((area_x, 11), dist_draw, fill=(255, 255, 255), font=FONT_BIG)

        street_draw = clip_text_px(draw, nav["street"], FONT_STREET, area_w)
        draw.text((area_x, 36), street_draw, fill=(248, 252, 248), font=FONT_STREET)

        if nav["eta"]:
            info_txt = f"ETA {nav['eta']} | {net_status}"
        else:
            info_txt = f"{src_label} | Z{zoom} | {net_status}"
        info_col = (185, 245, 200) if net_status == "AUTO" else (255, 212, 110)
        draw.text((area_x, 54), clip_text_px(draw, info_txt, FONT_XS, area_w), fill=info_col, font=FONT_XS)

        badge_txt = "gmaps+osm"
    else:
        draw.rounded_rectangle((8, 6, 232, 58), radius=10, fill=(30, 37, 47))
        arrow = rotate_pts([(0, -14), (-9, 8), (0, 3), (9, 8)], 36, 32, arrow_deg)
        draw.polygon(arrow, fill=(0, 150, 255))

        net_col = (100, 240, 130) if net_status == "AUTO" else (255, 180, 60)
        spd_max_w = 225 - 62
        spd_draw = clip_text_px(draw, f"{int(round(speed_kmh))} KM/J", FONT_BIG, spd_max_w)
        info_draw = clip_text_px(draw, f"{src_label} | Z{zoom} | {net_status}", FONT_SM, spd_max_w)
        draw.text((62, 12), spd_draw, fill=(255, 255, 255), font=FONT_BIG)
        draw.text((62, 38), info_draw, fill=net_col, font=FONT_SM)

        badge_txt = "map gps"

    bw, _ = text_size(draw, badge_txt, FONT_SM)
    draw.rounded_rectangle((8, HEIGHT - 24, 20 + bw, HEIGHT - 6), radius=5, fill=(255, 255, 255))
    draw.text((14, HEIGHT - 21), badge_txt, fill=(35, 35, 35), font=FONT_SM)

    if track_up:
        draw_compass_badge(draw, map_heading)
    return canvas


def pil_to_rgb565_be(img):
    raw = img.convert("RGB").tobytes()
    out = bytearray((len(raw) // 3) * 2)
    j = 0
    for i in range(0, len(raw), 3):
        v = ((raw[i] & 0xF8) << 8) | ((raw[i + 1] & 0xFC) << 3) | (raw[i + 2] >> 3)
        out[j] = v >> 8
        out[j + 1] = v & 0xFF
        j += 2
    return out


def send_frame(sock, img):
    header = struct.pack("<4sHH", b"MAP1", WIDTH, HEIGHT)
    sock.sendall(header)
    sock.sendall(pil_to_rgb565_be(img))


def run_self_test():
    assert not is_location_stale(100.0, 100.0 + GPS_STALE_AFTER_S - 1.0)
    assert not is_location_stale(100.0, 100.0 + GPS_STALE_AFTER_S)
    assert is_location_stale(100.0, 100.0 + GPS_STALE_AFTER_S + 0.01)
    assert is_location_stale(0.0, 100.0)
    assert is_location_stale(float("nan"), 100.0)
    assert is_location_stale(101.0, 100.0)
    # 1. Uji aritmatika sudut & kompas
    assert abs(angle_diff_deg(1.0, 359.0) - 2.0) < 1e-6
    assert abs(angle_diff_deg(359.0, 1.0) - (-2.0)) < 1e-6
    assert abs(angle_diff_deg(bearing_deg(-8.1, 112.15, -8.09, 112.15), 0.0)) < 1.0
    assert abs(angle_diff_deg(bearing_deg(-8.1, 112.15, -8.1, 112.16), 90.0)) < 1.0
    assert abs(angle_diff_deg(bearing_deg(-8.1, 112.15, -8.11, 112.15), 180.0)) < 1.0
    assert abs(angle_diff_deg(bearing_deg(-8.1, 112.15, -8.1, 112.14), 270.0)) < 1.0

    # 2. Uji HeadingTracker (tahan arah saat berhenti, glitch 0.0, fallback gerak, wrap 355->5)
    ht = HeadingTracker()
    assert ht.update(-8.1, 112.15, 0.0, 0.0, "GPS", 5.0) == (0.0, False)
    assert ht.update(-8.1, 112.15, 25.0, 90.0, "GPS", 5.0) == (90.0, True)
    assert ht.update(-8.1, 112.15, 25.0, 0.0, "GPS", 5.0) == (90.0, True)
    assert ht.update(-8.1, 112.15, 0.0, 215.0, "GPS", 5.0) == (90.0, True)
    assert ht.update(-8.2, 112.2, 0.0, 180.0, "NETWORK", 20.0) == (90.0, True)

    ht2 = HeadingTracker()
    assert ht2.update(-8.10000, 112.15000, 20.0, 0.0, "GPS", 5.0) == (0.0, False)
    h_south, ok_south = ht2.update(-8.10012, 112.15000, 20.0, 0.0, "GPS", 5.0)
    assert ok_south and abs(angle_diff_deg(h_south, 180.0)) < 2.0, (h_south, ok_south)

    ht3 = HeadingTracker()
    ht3.update(-8.1, 112.15, 30.0, 355.0, "GPS", 5.0)
    h_wrap, _ = ht3.update(-8.1, 112.15, 30.0, 5.0, "GPS", 5.0)
    assert h_wrap > 355.0 or h_wrap < 5.0, h_wrap

    ht4 = HeadingTracker()
    ht4.update(-8.10000, 112.15000, 0.0, None, "GPS", 5.0)
    h_mv, ok_mv = ht4.update(-8.10000, 112.15015, 0.0, None, "GPS", 5.0)
    assert ok_mv and abs(angle_diff_deg(h_mv, 90.0)) < 2.0, (h_mv, ok_mv)

    # 3. Uji piksel rotasi Track-Up di 4 arah mata angin + tanpa kebocoran sudut di 45°
    global get_tile
    orig_get_tile = get_tile
    try:
        cx0, cy0 = latlon_to_global_px(-8.1, 112.15, 16)
        markers = [
            (0.0, -40.0, (0, 0, 255)),    # Utara = Biru
            (40.0, 0.0, (0, 255, 0)),     # Timur = Hijau
            (0.0, 40.0, (255, 255, 0)),   # Selatan = Kuning
            (-40.0, 0.0, (255, 0, 255)),  # Barat = Magenta
        ]

        def _fake_tile(z, tx, ty):
            im = Image.new("RGB", (256, 256), (240, 240, 240))
            d = ImageDraw.Draw(im)
            ox0, oy0 = tx * 256.0, ty * 256.0
            for dx, dy, col in markers:
                px = cx0 + dx - ox0
                py = cy0 + dy - oy0
                d.ellipse((px - 10, py - 10, px + 10, py + 10), fill=col)
            return im

        get_tile = _fake_tile

        def _is_close(p, target, tol=45):
            return all(abs(p[i] - target[i]) <= tol for i in range(3))

        for hdg, exp_up, exp_right in (
            (0.0,   (0, 0, 255),   (0, 255, 0)),
            (90.0,  (0, 255, 0),   (255, 255, 0)),
            (180.0, (255, 255, 0), (255, 0, 255)),
            (270.0, (255, 0, 255), (0, 0, 255)),
        ):
            layer = render_track_up_map_layer(cx0, cy0, 16, 120, 192, hdg)
            up_px = layer.getpixel((120, 152))
            right_px = layer.getpixel((160, 192))
            assert _is_close(up_px, exp_up), f"Arah atas salah di {hdg}: {up_px} != {exp_up}"
            assert _is_close(right_px, exp_right), f"Arah kanan salah di {hdg}: {right_px} != {exp_right}"

        diag = render_track_up_map_layer(cx0, cy0, 16, 120, 192, 45.0)
        for corner in ((0, 0), (WIDTH - 1, 0), (0, HEIGHT - 1), (WIDTH - 1, HEIGHT - 1)):
            cpx = diag.getpixel(corner)
            assert _is_close(cpx, (240, 240, 240), tol=5), f"Sudut {corner} bocor di 45 deg: {cpx}"
    finally:
        get_tile = orig_get_tile

    # 4. Uji parser Google Maps (termasuk 8 arah mata angin Indonesia) & render akhir RGB565
    cases = [
        ("150 m", "Belok kanan ke Jl. Merdeka", "RIGHT", "150 m", "Jl. Merdeka"),
        ("Belok tajam ke kiri", "50\u00a0m \u00b7 Jl. Pahlawan \u00b7 8 mnt (2,1 km)", "SHARP_LEFT", "50 m", "Jl. Pahlawan"),
        ("250 m \u00b7 Jl. Diponegoro", "12 mnt (4,5 km)", "STRAIGHT", "250 m", "Jl. Diponegoro"),
        ("300 m", "Di bundaran, ambil jalur keluar ke-2 menuju Jl. Veteran", "ROUNDABOUT", "300 m", "Jl. Veteran"),
        ("400 m", "Putar balik di Jl. Raya Garum", "UTURN_RIGHT", "400 m", "Jl. Raya Garum"),
        ("20 m", "Tujuan Anda ada di sebelah kiri", "ARRIVE", "20 m", "Tujuan di kiri"),
        ("100 m", "Turn slight left onto Main St", "SLIGHT_LEFT", "100 m", "Main St"),
        ("", "Ke arah tenggara", "STRAIGHT", "", "Lurus terus"),
        ("0\u00a0m", "Ke arah tenggara", "STRAIGHT", "0 m", "Lurus terus"),
        ("150 m", "Ke arah timur laut menuju Jl. Merdeka", "STRAIGHT", "150 m", "Jl. Merdeka"),
        ("Mengunduh peta offline", "45% selesai \u00b7 12 MB", None, None, None),
        ("Ulas Warung Makan", "Bagaimana pengalaman Anda?", None, None, None),
    ]
    for title, content, exp_m, exp_d, exp_s in cases:
        res = parse_gmaps_notifications([{"packageName": GMAPS_PKG, "title": title, "content": content}])
        if exp_m is None:
            assert res is None, f"Harusnya diabaikan: {title} -> {res}"
        else:
            assert res is not None, f"Gagal parse: {title} | {content}"
            assert res["maneuver"] == exp_m, f"Salah arah: {res} != {exp_m}"
            assert res["dist"] == exp_d, f"Salah jarak: {res} != {exp_d}"
            assert res["street"] == exp_s, f"Salah jalan: {res} != {exp_s}"

    sample_nav = {"maneuver": "RIGHT", "exit_num": "", "dist": "150 m", "street": "Jl. Merdeka Raya Panjang Banget", "eta": "12 mnt"}
    for t_up in (True, False):
        for hdg in (0.0, 45.0, 90.0, 180.0, 270.0, 359.5):
            for nobj in (None, sample_nav, {**sample_nav, "maneuver": "ROUNDABOUT", "exit_num": "2"}):
                im = render_map(-8.1, 112.15, 16, 42, hdg, "GPS", "AUTO", nav=nobj, track_up=t_up)
                assert im.size == (WIDTH, HEIGHT)
                buf = pil_to_rgb565_be(im)
                assert len(buf) == WIDTH * HEIGHT * 2

    # 5. Uji perbaikan v2.1: TTL cache cuaca, slow_anchor 1 Hz, dan SLIGHT_LEFT + kata "kanan"
    import tempfile
    global WEATHER_CACHE_FILE
    orig_wcache = WEATHER_CACHE_FILE
    try:
        with tempfile.TemporaryDirectory() as td:
            WEATHER_CACHE_FILE = os.path.join(td, ".last_weather.json")
            now_ts = time.time()
            for payload, expect_ok in (
                ({"id": 800, "night": False, "label": "CERAH", "ts": now_ts - 60}, True),
                ({"id": 500, "night": "true", "label": "HUJAN", "ts": now_ts - (WEATHER_CACHE_TTL_S - 10)}, True),
                ({"id": 800, "night": False, "label": "CERAH", "ts": now_ts - (WEATHER_CACHE_TTL_S + 10)}, False),
                ({"id": 800, "night": False, "label": "CERAH"}, False),
                ({"id": 800, "night": False, "label": "CERAH", "ts": now_ts + 120}, False),
                ({"id": 800, "night": False, "label": "CERAH", "ts": True}, False),
                ({"id": True, "night": False, "label": "CERAH", "ts": now_ts - 10}, False),
            ):
                with open(WEATHER_CACHE_FILE, "w") as wf:
                    json.dump(payload, wf)
                got_w = load_cached_weather()
                assert (got_w is not None) == expect_ok, (payload, got_w)
            with open(WEATHER_CACHE_FILE, "w") as wf:
                json.dump({"id": 800, "night": False, "label": "CERAH", "ts": now_ts - 60}, wf)
            assert load_cached_weather()["id"] == 800
    finally:
        WEATHER_CACHE_FILE = orig_wcache

    ht_walk = HeadingTracker()
    d_lon_step = 0.000014  # ~1.54 m/detik ke timur di lintang -8.1
    h_w, ok_w = 0.0, False
    for step_i in range(10):
        h_w, ok_w = ht_walk.update(-8.10000, 112.15000 + step_i * d_lon_step, 2.0, None, "GPS", 5.0)
    assert ok_w and abs(angle_diff_deg(h_w, 90.0)) < 2.0, (h_w, ok_w)

    ht_acc = HeadingTracker()
    for step_i in range(10):
        _, ok_acc = ht_acc.update(-8.10000, 112.15000 + step_i * d_lon_step, 2.0, None, "GPS", 25.0)
        assert not ok_acc, "Akurasi > 20 m seharusnya diabaikan saat gerak pelan"

    ht_trans = HeadingTracker()
    ht_trans.update(-8.10000, 112.15000, 30.0, 0.0, "GPS", 5.0)
    ht_trans.update(-8.09500, 112.15000, 30.0, 0.0, "GPS", 5.0)
    h_tr, ok_tr = ht_trans.update(-8.09500, 112.15000 + 10 * d_lon_step, 2.0, None, "GPS", 5.0)
    # Karena smoothing alpha=0.75 saat beda sudut >=35 deg: 0 + 0.75*90 = 67.5 deg (buktikan slow_anchor sudah ter-reset)
    assert ok_tr and abs(angle_diff_deg(h_tr, 67.5)) < 2.0, (h_tr, ok_tr)

    extra_cases = [
        ("120 m", "Belok agak kiri ke Jl. Pasar Kanan", "SLIGHT_LEFT", "120 m", "Jl. Pasar Kanan"),
        ("80 m", "Ambil jalur kiri menuju Jl. Kanan Baru", "SLIGHT_LEFT", "80 m", "Jl. Kanan Baru"),
        ("80 m", "Tetap di jalur kanan menuju Jl. Kiri Raya", "SLIGHT_RIGHT", "80 m", "Jl. Kiri Raya"),
        ("90 m", "Turn slight left onto Right St", "SLIGHT_LEFT", "90 m", "Right St"),
    ]
    for title, content, exp_m, exp_d, exp_s in extra_cases:
        res = parse_gmaps_notifications([{"packageName": GMAPS_PKG, "title": title, "content": content}])
        assert res is not None, f"Gagal parse v2.1: {title} | {content}"
        assert res["maneuver"] == exp_m, f"Salah arah v2.1: {res} != {exp_m}"
        assert res["dist"] == exp_d, f"Salah jarak v2.1: {res} != {exp_d}"
        assert res["street"] == exp_s, f"Salah jalan v2.1: {res} != {exp_s}"

    # 6. Uji warna tengah panah navigasi biru
    orig_get_tile_blue = get_tile
    try:
        get_tile = lambda z, tx, ty: Image.new("RGB", (256, 256), (220, 220, 220))
        blue_im = render_map(-8.1642, 112.3719, 16, 42, 90.0, "GPS", "AUTO")
    finally:
        get_tile = orig_get_tile_blue
    br, bg, bb = blue_im.getpixel((WIDTH // 2, 192))
    assert bb > br + 50, f"Warna tengah panah bukan biru: {(br, bg, bb)}"

    # 7. Uji perbaikan v3.1: GPS freshness monotonic, banner clipping, error-clear nav, haversine antipodal & bool guard
    assert is_location_stale(None, 100.0)
    assert is_location_stale(0.0, 100.0)
    assert is_location_stale(-5.0, 100.0)
    assert is_location_stale(True, 100.0)
    assert is_location_stale(100.0, False)
    assert is_location_stale(float("nan"), 100.0)
    assert is_location_stale(101.0, 100.0)
    assert not is_location_stale(100.0, 100.0 + GPS_STALE_AFTER_S)
    assert is_location_stale(100.0, 100.0 + GPS_STALE_AFTER_S + 0.01)

    # Uji haversine antipodal tanpa math domain error
    d_anti = haversine_m(0.0, 0.0, 0.0, 180.0)
    assert math.isfinite(d_anti) and d_anti > 20000000.0, d_anti

    # Uji parse_location_output tahan bool / optional field rusak
    assert parse_location_output("gps", json.dumps({"latitude": True, "longitude": 112.15})) is None
    parsed_opt = parse_location_output("gps", json.dumps({"latitude": -8.1, "longitude": 112.15, "speed": "bad", "bearing": True, "accuracy": -1}))
    assert parsed_opt == (-8.1, 112.15, 0.0, None, "GPS", None), parsed_opt

    # Uji auto-clear kartu navigasi saat Termux:API error berturut-turut
    nav_trk = {"miss_streak": 0, "err_streak": 0, "last_sig": None}
    assert step_nav_poll_state(nav_trk, sample_nav, "") == "set"
    assert step_nav_poll_state(nav_trk, sample_nav, "") is None
    assert step_nav_poll_state(nav_trk, None, "timeout") is None
    assert step_nav_poll_state(nav_trk, None, "timeout") == "clear_error"
    assert nav_trk["last_sig"] is None
    assert step_nav_poll_state(nav_trk, sample_nav, "") == "set"
    assert step_nav_poll_state(nav_trk, None, "timeout") is None
    assert step_nav_poll_state(nav_trk, None, "") is None  # reset err_streak saat pulih

    # Uji lebar teks banner speedometer tidak meluber melewati batas x=225 (kotak kanan x=232)
    dummy_im = Image.new("RGB", (WIDTH, HEIGHT), (0, 0, 0))
    dummy_draw = ImageDraw.Draw(dummy_im)
    for txt_case in ("NO GPS | Z16 | GPS LOST", "GPS HILANG | Z16 | GPS LOST", "NETWORK | Z19 | OFFLINE"):
        clipped = clip_text_px(dummy_draw, txt_case, FONT_SM, 225 - 62)
        cw, _ = text_size(dummy_draw, clipped, FONT_SM)
        assert cw <= (225 - 62), (txt_case, clipped, cw)
    stale_im = render_map(-8.1, 112.15, 16, 0, 0.0, "NO GPS", "GPS LOST", nav=None, track_up=TRACK_UP)
    assert stale_im.size == (WIDTH, HEIGHT)
    # Pastikan area margin kanan kotak speedometer (x=226..230, y=38..50) tetap warna latar kotak (30,37,47)
    for px in range(226, 231):
        for py in range(38, 51):
            assert stale_im.getpixel((px, py)) == (30, 37, 47), (px, py, stale_im.getpixel((px, py)))

    # Uji juga speedometer 999 km/j dengan label panjang & mode gmaps tanpa ETA
    render_map(-8.1, 112.15, 16, 999, 0.0, "GPS HILANG", "GPS LOST", nav=None, track_up=TRACK_UP)
    render_map(-8.1, 112.15, 16, 999, 0.0, "GPS HILANG", "GPS LOST", nav={**sample_nav, "eta": ""}, track_up=TRACK_UP)

    print("SEMUA UJI v3.1 (TRACK-UP, HEADING, PANAH BIRU, GMAPS, CACHE TTL, MONOTONIC & RENDER) OK!")


def run_check_notif():
    print("Membaca notifikasi Google Maps aktif...")
    items, err = fetch_notifications(timeout_s=5)
    if err:
        print("ERROR:", err)
        return
    gmaps_items = [it for it in items if isinstance(it, dict) and it.get("packageName") == GMAPS_PKG]
    if not gmaps_items:
        print("Tidak ada notifikasi Google Maps aktif. Mulai navigasi di Google Maps dulu lalu ulangi.")
        return
    print(f"Ditemukan {len(gmaps_items)} notifikasi Google Maps:")
    for idx, it in enumerate(gmaps_items, 1):
        print(f"--- [{idx}] ---")
        print("  title  :", repr(it.get("title", "")))
        print("  content:", repr(it.get("content", "")))
        for k in ("bigText", "subText", "lines"):
            if it.get(k):
                print(f"  {k:<7}:", repr(it.get(k)))
        print("  hasil  :", parse_gmaps_item(it))
    print("Terpilih:", parse_gmaps_notifications(gmaps_items))


def main():
    if "--uji" in sys.argv:
        run_self_test()
        return
    if "--cek-notif" in sys.argv:
        run_check_notif()
        return

    cached_w = load_cached_weather()
    if cached_w:
        state["weather"] = cached_w
        state["weather_seq"] = 1

    threading.Thread(target=gps_worker, daemon=True).start()
    threading.Thread(target=weather_worker, daemon=True).start()
    threading.Thread(target=tile_worker, daemon=True).start()
    threading.Thread(target=gmaps_nav_worker, daemon=True).start()

    sock = None
    esp_page = 1
    last_pos = None
    last_heading = None
    last_send = None
    last_time_sync = None
    last_sent_weather_seq = -1
    last_tile_seq = 0
    last_nav_seq = -1
    last_net_status = None
    last_missing = False
    last_missing_attempt = None
    force_map = False

    try:
        while True:
            if sock is None:
                sock = find_and_connect_esp()
                esp_page = 1
                last_pos = None
                last_heading = None
                last_send = None
                last_time_sync = None
                last_sent_weather_seq = -1
                last_nav_seq = -1
                last_net_status = None
                last_missing = False
                last_missing_attempt = None
                force_map = True

                try:
                    esp_page = check_esp_page(sock, 1, wait_s=0.3)
                except OSError:
                    try:
                        sock.close()
                    except OSError:
                        pass
                    sock = None
                    continue

                with lock:
                    state["page"] = esp_page
                print(f"Status awal ESP32: Tampilan {esp_page}")

            try:
                prev_page = esp_page
                esp_page = check_esp_page(sock, esp_page)
                if esp_page != prev_page:
                    with lock:
                        state["page"] = esp_page
                    print(f"ESP32 pindah ke Tampilan {esp_page}")
                    if esp_page == 2:
                        force_map = True

                now = time.monotonic()
                if last_time_sync is None or (now - last_time_sync >= 20.0):
                    send_time_sync(sock)
                    last_time_sync = now

                with lock:
                    w_seq = state["weather_seq"]
                    w_data = state["weather"]
                    lat = state["lat"]
                    lon = state["lon"]
                    loc_ts = state["loc_ts"]
                    spd_kmh = state["speed_kmh"]
                    hdg = state["heading"]
                    src = state["src"]
                    cur_tile_seq = state["tile_seq"]
                    cur_nav = state["nav"]
                    cur_nav_seq = state["nav_seq"]
                    net_down_until = state["net_down_until"]
                    osm_retry_after = state["osm_retry_after"]

                if w_data is not None and w_seq != last_sent_weather_seq:
                    try:
                        send_weather(sock, w_data)
                    except ValueError as e:
                        print("Data cuaca dilewati:", e)
                    last_sent_weather_seq = w_seq

                location_stale = (lat is None or is_location_stale(loc_ts, now))
                if location_stale and lat is not None:
                    # Jangan menghapus titik terakhir, tetapi jangan menampilkan kecepatan/arah/navigasi seolah live.
                    src = "NO GPS"
                    spd_kmh = 0.0
                    hdg = 0.0
                    cur_nav = None

                cur_wait_until = max(net_down_until, osm_retry_after)
                if location_stale:
                    cur_net_status = "GPS LOST"
                elif now < net_down_until:
                    cur_net_status = "OFFLINE"
                elif now < osm_retry_after:
                    cur_net_status = "LIMIT"
                else:
                    cur_net_status = "AUTO"

                if esp_page == 2 and lat is not None:
                    moved = last_pos is None or haversine_m(last_pos[0], last_pos[1], lat, lon) >= MIN_MOVE_M
                    heading_changed = (
                        last_heading is None
                        or (
                            abs(angle_diff_deg(hdg, last_heading)) >= HEADING_REDRAW_DEG
                            and (last_send is None or (now - last_send >= HEADING_MIN_SEND_GAP_S))
                        )
                    )
                    tile_updated = cur_tile_seq != last_tile_seq
                    nav_updated = (cur_nav_seq != last_nav_seq) and (last_send is None or (now - last_send >= NAV_MIN_SEND_GAP_S))
                    status_changed = last_net_status is not None and cur_net_status != last_net_status
                    retry_missing = (
                        last_missing
                        and now >= cur_wait_until
                        and (last_missing_attempt is None or (now - last_missing_attempt >= 5.0))
                    )
                    periodic_due = last_send is None or (now - last_send >= 20.0)
                    if force_map or moved or heading_changed or tile_updated or nav_updated or status_changed or retry_missing or periodic_due:
                        img = render_map(lat, lon, ZOOM, spd_kmh, hdg, src, cur_net_status, nav=cur_nav, track_up=TRACK_UP)
                        esp_page = check_esp_page(sock, esp_page)
                        with lock:
                            state["page"] = esp_page
                        if esp_page == 2:
                            send_frame(sock, img)
                            last_pos = (lat, lon)
                            last_heading = hdg
                            last_send = time.monotonic()
                            last_tile_seq = cur_tile_seq
                            last_nav_seq = cur_nav_seq
                            last_net_status = cur_net_status
                            last_missing = frame_had_missing
                            if frame_had_missing:
                                last_missing_attempt = last_send
                            force_map = False
                            mode_str = "GMAPS" if cur_nav is not None else "GPS"
                            orient_str = "TRK" if TRACK_UP else "NUP"
                            print(f"Map terkirim ({src} | {orient_str} {int(round(hdg))}° | {cur_net_status} | {mode_str} | {int(spd_kmh)} km/j)")

                select.select([sock], [], [], 0.15)
            except OSError as e:
                print("Koneksi putus, menyambung ulang...", e)
                with lock:
                    state["page"] = 1
                try:
                    sock.close()
                except OSError:
                    pass
                sock = None
                time.sleep(0.5)
    except KeyboardInterrupt:
        print("\nDihentikan.")
    finally:
        with lock:
            state["stop"] = True
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


if __name__ == "__main__":
    main()
EOF

if [ -n "$OLD_OWM_KEY" ]; then
    OLD_OWM_KEY="$OLD_OWM_KEY" python - << 'PYEOF'
import os
p = os.path.expanduser("~/map_sender.py")
k = os.environ["OLD_OWM_KEY"]
txt = open(p, "r", encoding="utf-8").read()
old = 'OWM_API_KEY = "MASUKKAN_API_KEY_OPENWEATHERMAP"'
new = f'OWM_API_KEY = "{k}"'
if old in txt:
    open(p, "w", encoding="utf-8").write(txt.replace(old, new, 1))
    print("OWM_API_KEY lama berhasil dipertahankan.")
PYEOF
fi

cat << 'EOF' > ~/download_map.py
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
EOF

mkdir -p ~/.shortcuts ~/.shortcuts/tasks
chmod 700 ~/.shortcuts ~/.shortcuts/tasks

cat << 'EOF' > ~/.shortcuts/1_Peta_Online.sh
#!/data/data/com.termux/files/usr/bin/bash
cd ~
pkill -f "[m]ap_sender.py" 2>/dev/null || true
sleep 0.3
termux-wake-lock
trap 'termux-wake-unlock' EXIT
echo "=== Peta ESP32-C3 (Track-Up + OSM + Google Maps) ==="
echo "Data Seluler ON  = unduh peta & cuaca otomatis"
echo "Data Seluler OFF = otomatis pakai osm_cache offline"
echo "HP bebas posisi (kantong/tas); arah ikut gerak GPS."
python -u map_sender.py
rc=$?
if [ "$rc" -ne 0 ] && [ "$rc" -ne 130 ] && [ "$rc" -ne 143 ]; then
    read -r -p "Berhenti karena error (kode $rc). Tekan Enter..."
fi
EOF

cat << 'EOF' > ~/.shortcuts/2_Download_Peta_Offline.sh
#!/data/data/com.termux/files/usr/bin/bash
cd ~
termux-wake-lock
trap 'termux-wake-unlock' EXIT
python -u download_map.py
echo ""
read -r -p "Tekan Enter untuk menutup..."
EOF

cat << 'EOF' > ~/.shortcuts/tasks/3_Stop_Peta.sh
#!/data/data/com.termux/files/usr/bin/bash
pkill -f "[m]ap_sender.py" 2>/dev/null || true
termux-wake-unlock
termux-toast "Peta ESP32 dihentikan" 2>/dev/null || true
EOF

chmod +x ~/.shortcuts/*.sh ~/.shortcuts/tasks/*.sh
python -m py_compile ~/map_sender.py ~/download_map.py && bash -n ~/.shortcuts/*.sh ~/.shortcuts/tasks/*.sh && python ~/map_sender.py --uji
