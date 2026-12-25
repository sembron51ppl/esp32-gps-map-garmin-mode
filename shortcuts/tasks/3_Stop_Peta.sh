#!/data/data/com.termux/files/usr/bin/bash
pkill -f "[m]ap_sender.py" 2>/dev/null || true
termux-wake-unlock
termux-toast "Peta ESP32 dihentikan" 2>/dev/null || true
