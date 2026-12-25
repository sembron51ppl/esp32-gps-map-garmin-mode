#!/data/data/com.termux/files/usr/bin/bash
cd ~
termux-wake-lock
trap 'termux-wake-unlock' EXIT
python -u download_map.py
echo ""
read -r -p "Tekan Enter untuk menutup..."
