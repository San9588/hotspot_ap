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

set -um
# 'm' (monitor mode / job control) zaroori hai taaki background me start kiya
# gaya hotspot2.sh apne khud ke process group me chale - isse hum poore group
# ko signal bhej sakte hain (neeche dekho), bilkul terminal Ctrl+C jaisa.

# =========================== CONFIG ===========================
# BUG FIX: $HOME/$PWD dono fragile hain - $PWD us waqt ke current directory
# par depend karta hai jaha se command chalao (agar kisi aur folder se
# chalaya to galat path resolve hoga - silently crash-loop chalta rehta hai
# aur restart.txt bhi galat jagah check hoti hai). Ab script ki apni
# location se resolve kar rahe hain - chahe kahin se bhi chalao, hamesha
# sahi rahega (bashart hotspot2.sh isi folder me ho jaha watchdog script hai).
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/hotspot2.sh"     # <-- agar hotspot2.sh kisi alag folder me ho to yahan full path daalo
RESTART_FLAG="$SCRIPT_DIR/restart.txt"    # <-- isi file me "yes" likh ke restart trigger karo
CHECK_INTERVAL=30
# ================================================================

if [ "$EUID" -ne 0 ]; then
  echo "Ise sudo se chalao: sudo bash hotspot_watchdog.sh"
  exit 1
fi

# BUG FIX: pehle agar SCRIPT_PATH galat/missing hota to silently har cycle
# fail-restart loop chalta rehta tha bina clear indication ke. Ab startup
# par hi turant check karo, aur clear fatal error do agar file na mile.
if [ ! -f "$SCRIPT_PATH" ]; then
  echo "FATAL: hotspot2.sh yahan nahi mila: $SCRIPT_PATH"
  echo "  SCRIPT_PATH variable ko sahi path se update karo (top of this file)."
  exit 1
fi
echo "[watchdog] SCRIPT_PATH=$SCRIPT_PATH"
echo "[watchdog] RESTART_FLAG=$RESTART_FLAG"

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
    # BUG FIX: sirf $CHILD_PID ko signal bhejne se agar hotspot2.sh us waqt
    # kisi lambi child command (jaise 'sleep 30' retry-wait, ya
    # 'reload_iwlwifi_module' ke andar ke sleeps) ke beech me thi, to wo
    # child command signal na milne ki wajah se apna poora time chalti
    # rehti thi - trap sirf tabhi fire hota jab wo khatam ho (30s-1min+ ka
    # delay). Poore PROCESS GROUP ko signal bhejo (negative PID) - isse
    # currently-running child bhi turant marta hai, bilkul terminal Ctrl+C
    # jaisa, aur trap turant fire hota hai.
    kill -INT -- "-$CHILD_PID" 2>/dev/null || kill -INT "$CHILD_PID" 2>/dev/null || true
    log "  Poora exit hone ka wait kar rahe hain (cleanup complete hone tak)..."
    local waited=0
    while kill -0 "$CHILD_PID" 2>/dev/null; do
      sleep 1
      waited=$((waited + 1))
      if [ "$waited" -ge 60 ]; then
        log "  WARNING: 60 sec ke baad bhi exit nahi hua - force-kill (SIGKILL) kar rahe hain (last resort)."
        kill -KILL -- "-$CHILD_PID" 2>/dev/null || kill -KILL "$CHILD_PID" 2>/dev/null || true
        sleep 2
        break
      fi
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
