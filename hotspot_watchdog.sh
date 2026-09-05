#!/bin/bash
# hotspot_watchdog.sh
#
# Kaam: hotspot2.sh ko chalata hai, aur har CHECK_INTERVAL sec me
# ~/restart.txt check karta hai. Agar usme "yes" mile, to:
#   1. hotspot2.sh ko SIGINT bhejta hai (bilkul Ctrl+C jaisa - trap chalega,
#      poora cleanup - AP band, iptables/sysctl revert - complete hoga)
#   2. Process ke poori tarah exit hone tak WAIT karta hai
#   3. restart.txt clear karta hai
#   4. Naya fresh hotspot2.sh instance start karta hai
#
# Bonus: agar hotspot2.sh kisi wajah se khud crash ho jaye (restart.txt ke
# bina), wo bhi apne aap restart ho jaata hai.
#
# Isko khud tmux/screen/nohup ke andar chalao (SSH session se independent),
# taaki restart trigger karne ke liye tumhe kabhi bhi tmux attach karne ki
# zaroorat na pade - bas ek command se restart.txt likh do:
#   ssh user@host "echo yes > ~/restart.txt"
# Ye command turant complete ho jaata hai (sirf file likhta hai, AP abhi
# down nahi hota) - to SSH session tootne ka koi risk nahi is command ke liye.
# Watchdog agle 30s poll me flag dekh ke khud sab sambhal lega.

set -u

# =========================== CONFIG ===========================
SCRIPT_PATH="$PWD/hotspot2.sh"     # <-- apne hotspot2.sh ka sahi path daalo
RESTART_FLAG="$PWD/restart.txt"    # <-- isi file me "yes" likh ke restart trigger karo
CHECK_INTERVAL=30
# ================================================================

if [ "$EUID" -ne 0 ]; then
  echo "Ise sudo se chalao: sudo bash hotspot_watchdog.sh"
  exit 1
fi

CHILD_PID=""

log() { echo "[$(date '+%H:%M:%S')] [watchdog] $*"; }

start_hotspot() {
  log "hotspot2.sh start kar rahe hain..."
  bash "$SCRIPT_PATH" &
  CHILD_PID=$!
  log "hotspot2.sh chal raha hai (PID $CHILD_PID)."
}

# Process ko SIGINT bhejo (Ctrl+C jaisa) aur poora exit hone tak wait karo -
# taaki cleanup (AP down, iptables/sysctl revert) guaranteed complete ho
# naya instance start karne se pehle.
stop_hotspot() {
  if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
    log "hotspot2.sh (PID $CHILD_PID) ko SIGINT bhej rahe hain (Ctrl+C jaisa)..."
    kill -INT "$CHILD_PID" 2>/dev/null || true
    log "  Poora exit hone ka wait kar rahe hain (cleanup complete hone tak)..."
    while kill -0 "$CHILD_PID" 2>/dev/null; do
      sleep 1
    done
    log "  hotspot2.sh cleanly exit ho gaya."
  fi
}

cleanup_and_exit() {
  echo ""
  log "Watchdog band ho raha hai - hotspot2.sh ko bhi cleanly rokte hain..."
  stop_hotspot
  exit 0
}
trap cleanup_and_exit INT TERM

start_hotspot

while true; do
  sleep "$CHECK_INTERVAL"

  # Agar hotspot2.sh khud hi mar gaya ho (crash), turant restart karo
  if ! kill -0 "$CHILD_PID" 2>/dev/null; then
    log "hotspot2.sh apne aap band ho gaya (crash?) - restart kar rahe hain..."
    start_hotspot
    continue
  fi

  if [ -f "$RESTART_FLAG" ]; then
    value=$(tr -d '[:space:]' < "$RESTART_FLAG" 2>/dev/null)
    if [ "$value" = "yes" ]; then
      log "restart.txt me 'yes' mila - restart trigger ho raha hai..."
      stop_hotspot
      : > "$RESTART_FLAG"   # value clear karo
      start_hotspot
    fi
  fi
done
