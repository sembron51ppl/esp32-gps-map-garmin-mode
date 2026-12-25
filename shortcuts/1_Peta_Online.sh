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
