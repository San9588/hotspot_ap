#!/bin/bash
# Ubuntu Auto-Reconnecting Hotspot Script (Intel 8260NGW) - v5
#
# Logic:
#   1. Check karo target WIFI_SSID se connected hain ya nahi. Agar nahi, connect karo.
#   2. Hotspot (AP) start karo.
#   3. Continuously monitor karo internet WiFi ka connection.
#      - Agar beech me disconnect ho jaye: hotspot OFF karo, WiFi reconnect karo,
#        phir hotspot wapas ON karo (fresh channel detect karke).
#   4. Ctrl+C par sab kuch cleanly wapas normal kar do.
#
# v5 CHANGES (fix: hotspot connects but no internet):
#   - rp_filter (reverse path filter) ko AP_IF aur WIFI_IF dono par relax kiya,
#     kyunki strict rp_filter NAT'd return traffic ko silently drop karta hai.
#     Ye is bug ka #1 common cause hai jab ufw already inactive ho.
#   - hostapd.conf me ht_capab add kiya taaki 802.11n properly negotiate ho
#     (pehle sirf ieee80211n=1 tha jo effectively G speeds par fallback kar
#     sakta hai bina ht_capab ke).
#   - INPUT chain me explicit ACCEPT rules add kiye AP_IF ke DHCP(67/68) aur
#     DNS(53) traffic ke liye, taaki koi custom default-DROP INPUT policy
#     (ufw ke alawa bhi) DHCP/DNS ko block na kare.
#   - stop_ap_stack() me rp_filter settings bhi cleanup kiye.

set -u   # undefined variable use hote hi turant pakdo (set -e nahi, kyunki loop me
         # commands fail hona normal hai aur unhe handle karna hai, exit nahi)

# =========================== CONFIG ===========================
WIFI_IF="wlp1s0"              # internet wala interface
AP_IF="wlp1s0_ap"             # virtual AP interface

WIFI_SSID="Airtel_anmo_1001"      # <-- APNA GHAR/OFFICE WIFI KA SSID YAHAN DAALO
WIFI_PASSWORD="Air17345"  # <-- uska password. Open network ho to "" (khaali) rakho

HOTSPOT_SSID="God_frequency"
HOTSPOT_PASS="4255San@#!"

AP_IP="192.168.50.1"
DHCP_RANGE="192.168.50.10,192.168.50.50,12h"

CHECK_INTERVAL=30              # kitne second baad connection check kare (monitor loop)
CONNECT_RETRY_WAIT=30          # WiFi reconnect fail hone par kitna wait kare retry se pehle
MAX_CONNECT_RETRIES=0         # 0 = infinite retries jab tak connect na ho jaye
HEARTBEAT_INTERVAL=180          # kitne second baad heartbeat/client-list LOG print ho (min 180 = 3 min)
DNSMASQ_LEASE_FILE="/var/lib/misc/hotspot-dnsmasq.leases"   # AP clients ke IP/hostname yahan se milte hain
NF_CONNTRACK_MAX=262144         # NAT connection-tracking table size - bumped for extra headroom.
                                 # Note: actual observed peak usage so far has been <1% (~331/131072) -
                                 # conntrack table filling was NOT the actual cause of any real issue seen
                                 # yet, this is just cheap future-proofing insurance, not a fix for
                                 # something observed.
IWLWIFI_AUTO_RECOVER=true       # iwlwifi driver ki known "queue stuck" bug detect hone par khud driver
                                 # reload karke fix kare (poore system reboot jaisa effect, bina reboot ke)
CONNECT_FAIL_RELOAD_THRESHOLD=1 # itni fail ke baad hi driver module reload try karo (1 = pehli fail par turant,
                                 # time waste nahi hoga retry-retry karne me agar driver/NM state hi stuck hai)
# ================================================================

HOSTAPD_PID_FILE="/run/hotspot_hostapd.pid"
DNSMASQ_PID=""
DNSMASQ_SERVICE_WAS_ACTIVE=false
AP_STACK_UP=false
HEARTBEAT_CYCLES=$(( (HEARTBEAT_INTERVAL + CHECK_INTERVAL - 1) / CHECK_INTERVAL ))   # round up
[ "$HEARTBEAT_CYCLES" -lt 1 ] && HEARTBEAT_CYCLES=1
CYCLES_SINCE_HEARTBEAT=0
LAST_DMESG_LINE_COUNT=0   # monitor loop shuru hone se pehle set hoga (purane/pichle-boot ke stuck logs par false-trigger na ho)
PREV_CLIENT_MACS=""       # real-time connect/disconnect diff ke liye - pichle cycle ke connected MACs
AP_START_FAIL_STREAK=0    # consecutive hotspot-start-fail count, escalating warning ke liye

# ---- Root check ----
if [ "$EUID" -ne 0 ]; then
  echo "Ise sudo/root se chalao: sudo bash hotspot.sh"
  exit 1
fi

log() { echo "[$(date '+%H:%M:%S')] $*"; }

# =========================== DEPENDENCIES ===========================
REQUIRED_PKGS=(hostapd dnsmasq iptables iw network-manager)
MISSING_PKGS=()
for pkg in "${REQUIRED_PKGS[@]}"; do
  dpkg -s "$pkg" >/dev/null 2>&1 || MISSING_PKGS+=("$pkg")
done
if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
  log "Installing missing packages: ${MISSING_PKGS[*]}"
  apt update -qq
  apt install -y "${MISSING_PKGS[@]}" >/dev/null
else
  log "Saari dependencies pehle se installed hain, apt skip kar rahe hain."
fi

if systemctl is-active --quiet dnsmasq 2>/dev/null; then
  DNSMASQ_SERVICE_WAS_ACTIVE=true
fi
systemctl stop dnsmasq 2>/dev/null || true

# WiFi power-save hamesha ke liye disable karo (delayed-disconnect bug ka fix)
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/wifi-powersave-off.conf <<EOF
[connection]
wifi.powersave = 2
EOF

# ---- NetworkManager ko AP_IF se door rakho (STA interface ko manage karne do) ----
cat > /etc/NetworkManager/conf.d/99-unmanaged-ap.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:$AP_IF
EOF
nmcli general reload 2>/dev/null || systemctl reload NetworkManager 2>/dev/null || true
sleep 1

# ---- iwlwifi driver-level tuning options ----
# bt_coex_active=0: Bluetooth-coexistence logic band karo - agar BT use hi
#   nahi hota to ye sirf WiFi radio ko preemptively throttle karta rehta hai
#   BT hardware present hone ki wajah se (chahe BT idle ho).
# swcrypto=1: software crypto use karo (kuch Intel firmware crypto paths me
#   known instability hai - given hum already iwlwifi queue-stuck bug dekh
#   chuke hain, ye ek reasonable additional stability attempt hai).
# power_save=0: driver-level par bhi confirm karo (NetworkManager wala
#   wifi.powersave=2 upar already set hai, ye ek defense-in-depth layer hai).
IWLWIFI_CONF_FILE="/etc/modprobe.d/iwlwifi-tuning.conf"
IWLWIFI_CONF_CONTENT="options iwlwifi bt_coex_active=0 swcrypto=1 power_save=0"
IWLWIFI_CONF_CHANGED=false
if [ "$(cat "$IWLWIFI_CONF_FILE" 2>/dev/null)" != "$IWLWIFI_CONF_CONTENT" ]; then
  echo "$IWLWIFI_CONF_CONTENT" > "$IWLWIFI_CONF_FILE"
  IWLWIFI_CONF_CHANGED=true
fi

# =========================== WIFI (STA) FUNCTIONS ===========================
get_current_ssid() {
  iw dev "$WIFI_IF" link 2>/dev/null | awk -F': ' '/SSID:/{print $2}'
}

is_connected_to_target() {
  [ "$(get_current_ssid)" = "$WIFI_SSID" ]
}

connect_to_wifi() {
  local tries=0
  local out
  local rc
  local verify_i
  log "Connecting to WiFi: $WIFI_SSID (interface=$WIFI_IF) ..."

  # Purana saved connection profile isi naam ka hata do - agar usme stale/galat
  # password saved hai to naya connect attempt usi se silently fail hota hai.
  if nmcli -t -f NAME connection show | grep -Fxq "$WIFI_SSID"; then
    log "  Purana saved profile '$WIFI_SSID' mila, delete kar rahe hain..."
    nmcli connection delete "$WIFI_SSID" >/dev/null 2>&1 \
      && log "  Purana profile delete ho gaya." \
      || log "  WARNING: purana profile delete nahi ho paya (ignore kar rahe hain)."
  else
    log "  Koi purana saved profile nahi mila."
  fi

  log "  Rescanning $WIFI_IF..."
  nmcli device wifi rescan ifname "$WIFI_IF" >/dev/null 2>&1 || \
    log "  WARNING: rescan fail/rate-limited (aksar normal hota hai, cached list se try karenge)."
  sleep 2

  while true; do
    tries=$((tries + 1))
    log "  Connect attempt #$tries shuru..."
    if [ -n "$WIFI_PASSWORD" ]; then
      out=$(nmcli device wifi connect "$WIFI_SSID" password "$WIFI_PASSWORD" ifname "$WIFI_IF" 2>&1)
    else
      out=$(nmcli device wifi connect "$WIFI_SSID" ifname "$WIFI_IF" 2>&1)
    fi
    rc=$?
    log "  nmcli output (rc=$rc): $out"

    if [ "$rc" -eq 0 ]; then
      # BUG FIX: nmcli kabhi-kabhi rc=0 (success) de deta hai lekin actual L2
      # association abhi complete nahi hota (ya turant baad drop ho jata hai) -
      # isi wajah se "kabhi connect hota hai, kabhi nahi" wala symptom aata tha.
      # Ab blind trust karne ke bajaye iw se khud verify kar rahe hain.
      log "  nmcli success bola, ab iw se actual SSID association verify kar rahe hain..."
      for verify_i in $(seq 1 10); do
        if is_connected_to_target; then
          log "Connected to $WIFI_SSID (verified via iw)."
          return 0
        fi
        sleep 0.5
      done
      log "  WARNING: nmcli success bola lekin iw se verify FAIL hua (abhi ka SSID: '$(get_current_ssid)'). Retry karenge."
    fi

    if [ "$MAX_CONNECT_RETRIES" -gt 0 ] && [ "$tries" -ge "$MAX_CONNECT_RETRIES" ]; then
      log "ERROR: $WIFI_SSID se $MAX_CONNECT_RETRIES tries ke baad bhi connect nahi ho paya. Last error: $out"
      return 1
    fi

    # BUG FIX: kabhi-kabhi failure sirf "retry se fix ho jayegi" wali nahi
    # hoti - driver/NetworkManager ka state hi stuck ho jaata hai (jaise
    # "802-11-wireless-security.key-mgmt: property is missing" wali error,
    # jo scan/password issue nahi balki iwlwifi/NM desync hai). Aisi baar
    # sirf module reload hi fix karta hai (manually verify kiya gaya) - to
    # pehli fail par hi try karo, time waste karne ke bajaye multiple retries
    # me (agar plain scan/timing issue hoga to reload harm nahi karega,
    # bas thoda extra ~7-8 sec lagega usme).
    if [ "$IWLWIFI_AUTO_RECOVER" = true ] && [ $((tries % CONNECT_FAIL_RELOAD_THRESHOLD)) -eq 0 ]; then
      log "  Connect fail hua (try $tries) - turant driver module reload try kar rahe hain..."
      reload_iwlwifi_module
    fi

    log "  Connect fail (try $tries). $CONNECT_RETRY_WAIT sec me retry..."
    sleep "$CONNECT_RETRY_WAIT"
    log "  Rescanning $WIFI_IF (retry se pehle)..."
    nmcli device wifi rescan ifname "$WIFI_IF" >/dev/null 2>&1 || \
      log "  WARNING: rescan fail/rate-limited hua."
  done
}

ensure_connected() {
  local cur
  cur=$(get_current_ssid)
  if is_connected_to_target; then
    log "Already connected to $WIFI_SSID."
  else
    log "Target SSID '$WIFI_SSID' se connected nahi (abhi ka SSID: '${cur:-<none>}'). Reconnect try karenge."
    connect_to_wifi
  fi
}

# =========================== AP (HOTSPOT) FUNCTIONS ===========================
detect_channel() {
  local freq
  freq=$(iw dev "$WIFI_IF" link 2>/dev/null | awk '/freq:/{print $2; exit}')
  freq="${freq%%.*}"

  if [ -z "$freq" ]; then
    log "WARNING: $WIFI_IF connected nahi mil raha, default channel 6 (2.4GHz) use kar rahe hain."
    HOSTAPD_HWMODE="g"
    HOSTAPD_CHANNEL=6
    return
  fi

  if [ "$freq" -ge 2412 ] && [ "$freq" -le 2484 ]; then
    HOSTAPD_HWMODE="g"
    if [ "$freq" -eq 2484 ]; then
      HOSTAPD_CHANNEL=14
    else
      HOSTAPD_CHANNEL=$(( (freq - 2407) / 5 ))
    fi
  elif [ "$freq" -ge 5160 ] && [ "$freq" -le 5885 ]; then
    HOSTAPD_HWMODE="a"
    HOSTAPD_CHANNEL=$(( (freq - 5000) / 5 ))
    # SAFETY FALLBACK: 5GHz DFS channels (52-64, 100-144) ke liye hostapd ko
    # radar-detection driver support chahiye hota hai. Intel 8260 me AP-mode
    # DFS support limited/unreliable hai - agar STA kabhi DFS channel wale
    # 5GHz network se connect ho (abhi humara ghar-wala WiFi 2.4GHz hai to
    # ye path normally trigger nahi hota, but future-proofing ke liye), to
    # hostapd start hi fail ho sakta hai bina kisi clear recovery ke. Isliye
    # DFS channel detect hote hi 2.4GHz channel 6 par fallback kar rahe hain.
    case "$HOSTAPD_CHANNEL" in
      52|56|60|64|100|104|108|112|116|120|124|128|132|136|140|144)
        log "WARNING: STA 5GHz DFS channel ($HOSTAPD_CHANNEL) par hai - Intel 8260 AP-mode DFS support unreliable hai, safety ke liye 2.4GHz channel 6 par fallback kar rahe hain."
        HOSTAPD_HWMODE="g"
        HOSTAPD_CHANNEL=6
        ;;
    esac
  else
    log "WARNING: Frequency $freq MHz pehchani nahi gayi, default channel 6 use kar rahe hain."
    HOSTAPD_HWMODE="g"
    HOSTAPD_CHANNEL=6
  fi
  log "STA channel detect hua: $HOSTAPD_CHANNEL ($freq MHz, hw_mode=$HOSTAPD_HWMODE) -> AP isi par banega."
}

get_country() {
  COUNTRY=$(iw reg get 2>/dev/null | awk '/^country/{print $2; exit}' | tr -d ':')
  if [ -z "$COUNTRY" ] || [ "$COUNTRY" = "00" ]; then
    COUNTRY="IN"
  fi
}

start_ap_stack() {
  detect_channel
  get_country

  # Purani AP interface (agar kisi wajah se reh gayi ho) hata do
  iw dev "$AP_IF" del 2>/dev/null || true

  if ! iw dev "$WIFI_IF" interface add "$AP_IF" type __ap; then
    log "ERROR: AP interface banane me fail. Retry hoga agle cycle me."
    return 1
  fi
  ip addr add "$AP_IP/24" dev "$AP_IF" 2>/dev/null || true
  ip link set "$AP_IF" up

  for i in $(seq 1 20); do
    ip link show "$AP_IF" | grep -q "state UP" && ip addr show "$AP_IF" | grep -q "$AP_IP" && break
    sleep 0.5
  done

  # hw_mode "g" ke liye ht_capab me 40MHz mat rakho (2.4GHz par interference
  # zyada hota hai), "a" (5GHz) ke liye 40MHz theek hai.
  if [ "$HOSTAPD_HWMODE" = "a" ]; then
    HT_CAPAB="[HT40+][SHORT-GI-20][SHORT-GI-40][DSSS_CCK-40]"
  else
    HT_CAPAB="[SHORT-GI-20][DSSS_CCK-40]"
  fi

  cat > /etc/hostapd/hostapd.conf <<EOF
interface=$AP_IF
driver=nl80211
ssid=$HOTSPOT_SSID
country_code=$COUNTRY
ieee80211d=1
hw_mode=$HOSTAPD_HWMODE
channel=$HOSTAPD_CHANNEL
wmm_enabled=1
ieee80211n=1
ht_capab=$HT_CAPAB
auth_algs=1
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$HOTSPOT_PASS
# Multi-client tuning (2.4GHz): 1/2/5.5/11 Mbps legacy rates band kiye -
# ye purane 802.11b rates har management/broadcast frame ka airtime badhate
# hain, jo 2+ clients hone par sabki effective speed ko drag down karta hai.
# Ab sirf 6-54 Mbps (802.11g/n) rates allowed hain -> kam airtime, zyada
# clients better se accommodate hote hain bina kisi ek ki speed ghatye.
supported_rates=60 90 120 180 240 360 480 540
basic_rates=60 120 240
# Max ek saath kitne clients AP se jud sakte hain - safety cap taaki koi
# extra/unexpected device slot na le aur shared airtime na khaye.
max_num_sta=6
# Single-radio AP+STA sharing ke liye tuning: beacon_int default (100) se
# badhaya hai taaki AP kam frequently "chatty" ho aur radio ko STA (internet)
# link maintain karne ke liye zyada airtime mile - 2+ clients connect hone par
# ye difference zyada matter karta hai. dtim_period bhi 1 rakha hai taaki
# clients turant packets receive karein, latency na badhe.
beacon_int=200
dtim_period=1
# Idle/stale clients ko drop karo taaki wo radio ka time waste na karein -
# lekin bahut kam mat rakho: MIUI (Redmi/Xiaomi) jaise phones screen-off hote
# hi WiFi radio ko deep power-save me daal dete hain aur turant inactivity-poll
# ka reply nahi de paate - bahut chhota timeout unhe galat tarah se "inactive"
# maan ke drop kar deta hai, jisse woh station-list se momentarily gayab ho
# jaate hain (connected to rehte hain, bas radio-level re-associate hota hai).
ap_max_inactivity=300
EOF

  # ---- IP forwarding + NAT (internet fix) ----
  sysctl -w net.ipv4.ip_forward=1 >/dev/null

  # rp_filter fix: strict reverse-path filtering NAT'd return traffic ko
  # silently drop kar deta hai kyunki AP client ka traffic wlp1s0 se bahar
  # jaata hai aur uska path AP_IF wale route se "asymmetric" dikhta hai.
  # Isi wajah se hotspot connect ho jaata hai (DHCP kaam karta hai) lekin
  # internet nahi chalta. rp_filter=2 (loose) ya 0 (off) dono chalega,
  # loose zyada safe hai to wahi use kar rahe hain.
  sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null
  sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null
  sysctl -w "net.ipv4.conf.${AP_IF}.rp_filter=0" >/dev/null 2>&1 || true
  sysctl -w "net.ipv4.conf.${WIFI_IF}.rp_filter=0" >/dev/null 2>&1 || true

  # ---- Conntrack table size fix (multi-client "connected rehta hai par slow
  # ho jata hai" issue ka common cause) ----
  # NAT (MASQUERADE) ke liye kernel har connection ko conntrack table me
  # track karta hai. Default limit (~32k-65k, RAM ke hisaab se) 2-3 active
  # devices (multiple tabs/apps/background sync) se kaafi jaldi bhar jaata
  # hai. Table bharne ke baad naye connections track nahi ho pate -> WiFi
  # aur hotspot dono "connected" dikhte hain (isliye issue disconnect jaisa
  # nahi lagta) lekin naye connections slow/stuck ho jaate hain jab tak
  # purane entries timeout hoke free na ho jayein. Isliye limit badha rahe
  # hain, aur hashsize bhi max ke hisaab se badhaya (max, hashsize se kam se
  # kam kuch guna zyada na ho to limit effectively kaam nahi karti).
  modprobe nf_conntrack 2>/dev/null || true
  if [ -f /sys/module/nf_conntrack/parameters/hashsize ]; then
    echo $((NF_CONNTRACK_MAX / 4)) > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || \
      log "  WARNING: conntrack hashsize write fail hua (permission/module issue, ignore kar rahe hain)."
  fi
  sysctl -w net.netfilter.nf_conntrack_max=$NF_CONNTRACK_MAX >/dev/null 2>&1 || \
    log "  WARNING: nf_conntrack_max set nahi ho paya (kernel module load nahi hua shayad)."

  # BUG FIX: pehle sirf "write command fail nahi hua" dekh ke maan lete the
  # ki sab set ho gaya - lekin agar module pehle se kisi aur config ke saath
  # load ho chuka ho, to sysfs write silently ignore bhi ho sakta hai (koi
  # error nahi dikhta, lekin actual value change nahi hota). Ab likhne ke
  # baad wapas padh ke verify kar rahe hain, taaki ye "silent mismatch"
  # pakda ja sake instead of chup-chaap galat value ke saath chalte rehna.
  local actual_hashsize actual_max
  actual_hashsize=$(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || echo "?")
  actual_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo "?")
  if [ "$actual_max" != "$NF_CONNTRACK_MAX" ]; then
    log "  WARNING: conntrack max apply nahi hua jaisa chaha tha (target=$NF_CONNTRACK_MAX, actual=$actual_max)."
  fi
  log "  Conntrack tuning verified: hashsize=$actual_hashsize, max=$actual_max"

  # nf_conntrack_tcp_be_liberal: NAT'd WiFi links me packet reordering/
  # asymmetric timing ke wajah se kabhi-kabhi valid packets "out of window"
  # dikh sakte hain aur conntrack unhe drop kar deta hai - liberal mode
  # inhe tolerate karta hai (standard NAT-router tuning).
  sysctl -w net.netfilter.nf_conntrack_tcp_be_liberal=1 >/dev/null 2>&1 || true
  # Dead/half-closed connections ko jaldi free karo taaki table me jagah bani rahe.
  sysctl -w net.netfilter.nf_conntrack_tcp_timeout_time_wait=30 >/dev/null 2>&1 || true
  sysctl -w net.netfilter.nf_conntrack_tcp_timeout_close_wait=15 >/dev/null 2>&1 || true

  # ---- TCP buffer + congestion control tuning (multi-client throughput) ----
  # Default Linux TCP buffers chhote hote hain (especially upload) - variable-
  # latency WiFi links par ye congestion/slow-start issues create karte hain
  # jab multiple devices ek saath data khinch rahe hon.
  sysctl -w net.core.rmem_max=16777216 >/dev/null 2>&1 || true
  sysctl -w net.core.wmem_max=16777216 >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_rmem="4096 87380 16777216" >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_wmem="4096 65536 16777216" >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_window_scaling=1 >/dev/null 2>&1 || true
  # BBR congestion control - CUBIC (default) se better handle karta hai
  # fluctuating/variable WiFi latency ko. Module load hona zaroori hai,
  # nahi to silently CUBIC par hi rahega - isliye verify karke log karo.
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true
  local actual_cc
  actual_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  if [ "$actual_cc" != "bbr" ]; then
    log "  WARNING: BBR enable nahi ho paya (tcp_bbr module available nahi shayad) - abhi '$actual_cc' use ho raha hai."
  else
    log "  TCP congestion control: bbr (verified)."
  fi

  iptables -t nat -C POSTROUTING -o "$WIFI_IF" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -o "$WIFI_IF" -j MASQUERADE
  # Per-IP connection limit - defensive safety net taaki koi ek device
  # (galti se ya kisi buggy app ki wajah se) conntrack table ka bada hissa
  # akela na khaa jaaye. 500 normal use me kabhi nahi lagta (heavy multitasking
  # phone bhi typically <150 concurrent connections use karta hai).
  iptables -C FORWARD -i "$AP_IF" -o "$WIFI_IF" -m state --state NEW -m connlimit --connlimit-above 500 --connlimit-mask 32 -j DROP 2>/dev/null || \
    iptables -A FORWARD -i "$AP_IF" -o "$WIFI_IF" -m state --state NEW -m connlimit --connlimit-above 500 --connlimit-mask 32 -j DROP
  iptables -C FORWARD -i "$AP_IF" -o "$WIFI_IF" -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "$AP_IF" -o "$WIFI_IF" -j ACCEPT
  iptables -C FORWARD -i "$WIFI_IF" -o "$AP_IF" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "$WIFI_IF" -o "$AP_IF" -m state --state RELATED,ESTABLISHED -j ACCEPT
  iptables -P FORWARD ACCEPT

  # Kisi custom firewall setup (ufw ke alawa) me agar INPUT default-DROP ho,
  # to DHCP/DNS requests AP clients se blocked ho sakti hain - explicit
  # ACCEPT taaki hotspot "connect ho jata hai but no internet" na ho.
  iptables -C INPUT -i "$AP_IF" -p udp --dport 67:68 -j ACCEPT 2>/dev/null || \
    iptables -A INPUT -i "$AP_IF" -p udp --dport 67:68 -j ACCEPT
  iptables -C INPUT -i "$AP_IF" -p udp --dport 53 -j ACCEPT 2>/dev/null || \
    iptables -A INPUT -i "$AP_IF" -p udp --dport 53 -j ACCEPT
  iptables -C INPUT -i "$AP_IF" -p tcp --dport 53 -j ACCEPT 2>/dev/null || \
    iptables -A INPUT -i "$AP_IF" -p tcp --dport 53 -j ACCEPT

  rm -f "$HOSTAPD_PID_FILE"
  hostapd -B -P "$HOSTAPD_PID_FILE" /etc/hostapd/hostapd.conf >/tmp/hostapd_out.log 2>&1
  sleep 2

  if [ ! -f "$HOSTAPD_PID_FILE" ] || ! kill -0 "$(cat "$HOSTAPD_PID_FILE")" 2>/dev/null; then
    log "ERROR: hostapd start nahi hua. Log:"
    cat /tmp/hostapd_out.log 2>/dev/null
    iw dev "$AP_IF" del 2>/dev/null || true
    return 1
  fi

  dnsmasq --interface="$AP_IF" --bind-interfaces \
    --dhcp-range="$DHCP_RANGE" \
    --dhcp-option=6,8.8.8.8,1.1.1.1,9.9.9.9 \
    --server=8.8.8.8 --server=1.1.1.1 --server=9.9.9.9 \
    --all-servers \
    --cache-size=1000 \
    --neg-ttl=60 \
    --local-ttl=10 \
    --dhcp-leasefile="$DNSMASQ_LEASE_FILE" \
    --pid-file=/run/hotspot_dnsmasq.pid &
  DNSMASQ_PID=$!

  AP_STACK_UP=true
  log "Hotspot ON: SSID=$HOTSPOT_SSID (channel $HOSTAPD_CHANNEL, $HOSTAPD_HWMODE band)"
  return 0
}

stop_ap_stack() {
  if [ "$AP_STACK_UP" = false ]; then
    return
  fi
  log "Hotspot OFF kar rahe hain..."
  [ -n "$DNSMASQ_PID" ] && kill "$DNSMASQ_PID" 2>/dev/null || true
  pkill -f "dnsmasq.*$AP_IF" 2>/dev/null || true
  if [ -f "$HOSTAPD_PID_FILE" ]; then
    local hpid
    hpid=$(cat "$HOSTAPD_PID_FILE")
    kill "$hpid" 2>/dev/null || true
    # BUG FIX: 'kill' sirf signal bhejta hai, process ke actual exit hone ka
    # wait nahi karta. Agar hum turant aage badh ke device release/unload
    # try karein aur hostapd ne abhi tak device release na kiya ho, to
    # "busy" error aa sakta hai. Isliye thoda wait karo (max 3s) jab tak
    # process actually mar na jaaye.
    if [ -n "$hpid" ]; then
      for _ in $(seq 1 15); do
        kill -0 "$hpid" 2>/dev/null || break
        sleep 0.2
      done
    fi
    rm -f "$HOSTAPD_PID_FILE"
  fi
  iptables -t nat -D POSTROUTING -o "$WIFI_IF" -j MASQUERADE 2>/dev/null || true
  iptables -D FORWARD -i "$AP_IF" -o "$WIFI_IF" -m state --state NEW -m connlimit --connlimit-above 500 --connlimit-mask 32 -j DROP 2>/dev/null || true
  iptables -D FORWARD -i "$AP_IF" -o "$WIFI_IF" -j ACCEPT 2>/dev/null || true
  iptables -D FORWARD -i "$WIFI_IF" -o "$AP_IF" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
  iptables -D INPUT -i "$AP_IF" -p udp --dport 67:68 -j ACCEPT 2>/dev/null || true
  iptables -D INPUT -i "$AP_IF" -p udp --dport 53 -j ACCEPT 2>/dev/null || true
  iptables -D INPUT -i "$AP_IF" -p tcp --dport 53 -j ACCEPT 2>/dev/null || true
  sysctl -w "net.ipv4.conf.${AP_IF}.rp_filter=1" >/dev/null 2>&1 || true
  ip link set "$AP_IF" down 2>/dev/null || true
  iw dev "$AP_IF" del 2>/dev/null || true
  AP_STACK_UP=false
  PREV_CLIENT_MACS=""   # AP restart ho raha hai to purana baseline invalid hai, agla cycle fresh se shuru karega
}

# ---- Connected clients ka count + naam/IP log karo ----
# Method: 'iw station dump' se AP se actually associated MAC addresses milte
# hain (authoritative - agar device associated hai to yahan zaroor dikhega).
# Har MAC ke liye dnsmasq ki lease file se hostname + IP match karte hain
# (agar device ne DHCP se apna naam bheja ho, warna hostname "?" dikhega).
log_connected_clients() {
  if [ "$AP_STACK_UP" = false ]; then
    return
  fi
  local macs
  macs=$(iw dev "$AP_IF" station dump 2>/dev/null | awk '/^Station/{print $2}')
  local count=0
  local details=""
  local mac ip hostname line
  if [ -n "$macs" ]; then
    while IFS= read -r mac; do
      [ -z "$mac" ] && continue
      count=$((count + 1))
      ip="?"
      hostname="?"
      if [ -f "$DNSMASQ_LEASE_FILE" ]; then
        # lease file format: <expiry> <mac> <ip> <hostname> <clientid>
        line=$(grep -i "$mac" "$DNSMASQ_LEASE_FILE" 2>/dev/null | tail -n1)
        if [ -n "$line" ]; then
          ip=$(awk '{print $3}' <<< "$line")
          hostname=$(awk '{print $4}' <<< "$line")
          [ -z "$hostname" ] && hostname="?"
        fi
      fi
      details="${details}${details:+, }${mac} (${hostname}, ${ip})"
    done <<< "$macs"
  fi
  log "Connected clients: $count${details:+ -> $details}"
}

# ---- Real-time connect/disconnect log ----
# Har monitor cycle ($CHECK_INTERVAL, 30s) me current station list ko pichle
# cycle se compare karke sirf CHANGES log karta hai (naya join / disconnect) -
# isse exact TIMESTAMP milta hai kis device ke connect/disconnect hone ka,
# taaki agar dubara slowdown ho to us waqt kaunsa device judaa/hataa tha ye
# turant correlate kiya ja sake. Ye heartbeat (3 min) se independent hai.
# Cost: sirf ek 'iw station dump' call per cycle - local/lightweight, no disk I/O.
check_client_changes() {
  [ "$AP_STACK_UP" = true ] || return
  local current_macs mac ip hostname line
  current_macs=$(iw dev "$AP_IF" station dump 2>/dev/null | awk '/^Station/{print $2}')

  if [ -n "$current_macs" ]; then
    while IFS= read -r mac; do
      [ -z "$mac" ] && continue
      if ! grep -qF "$mac" <<< "$PREV_CLIENT_MACS"; then
        ip="?"
        hostname="?"
        if [ -f "$DNSMASQ_LEASE_FILE" ]; then
          line=$(grep -i "$mac" "$DNSMASQ_LEASE_FILE" 2>/dev/null | tail -n1)
          if [ -n "$line" ]; then
            ip=$(awk '{print $3}' <<< "$line")
            hostname=$(awk '{print $4}' <<< "$line")
            [ -z "$hostname" ] && hostname="?"
          fi
        fi
        log "Client CONNECTED: $mac (hostname: ${hostname}, ip: ${ip})"
      fi
    done <<< "$current_macs"
  fi

  if [ -n "$PREV_CLIENT_MACS" ]; then
    while IFS= read -r mac; do
      [ -z "$mac" ] && continue
      if ! grep -qF "$mac" <<< "$current_macs"; then
        log "Client DISCONNECTED: $mac"
      fi
    done <<< "$PREV_CLIENT_MACS"
  fi

  PREV_CLIENT_MACS="$current_macs"
}

# ---- Conntrack table usage log karo ----
# Agar ye percentage heartbeat cycles ke saath dheere-dheere badhta dikhe aur
# slow-net ke time high (~90%+) ho, to yehi root cause hai (table bhar gaya).
log_conntrack_usage() {
  local current max pct
  current=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
  max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
  if [ -z "$current" ] || [ -z "$max" ] || [ "$max" -eq 0 ]; then
    log "Conntrack usage: read nahi ho paya (nf_conntrack module loaded nahi lag raha)."
    return
  fi
  pct=$(( current * 100 / max ))
  if [ "$pct" -ge 85 ]; then
    log "Conntrack usage: $current / $max (${pct}%) -- WARNING: table bharne ke kareeb hai, slowdown isi wajah se ho sakta hai!"
  else
    log "Conntrack usage: $current / $max (${pct}%)"
  fi
}

# ---- Sirf iwlwifi kernel module unload+reload (koi AP/connect logic nahi) -
# ye reusable hai: dmesg-triggered crash recovery aur repeated connect-fail
# fallback dono isi ko call karte hain, taaki duplicate code na ho. ----
reload_iwlwifi_module() {
  log "  iwlwifi kernel module reload kar rahe hain..."

  # Module unload se pehle sab holders release karo, warna "busy" fail hone
  # ka chance badh jaata hai: NetworkManager ka wifi handle aur agar koi
  # leftover AP_IF interface bachi ho (dono module ko "in use" rakhte hain).
  nmcli device disconnect "$WIFI_IF" >/dev/null 2>&1 || true
  iw dev "$AP_IF" del 2>/dev/null || true
  ip link set "$WIFI_IF" down 2>/dev/null || true
  modprobe -r iwlmvm 2>/dev/null || true

  # BUG FIX: "busy" error aksar transient hota hai - kernel abhi previous
  # state ka cleanup finish kar raha hota hai. Turant 1 hi try karke give-up
  # karne ke bajaye thoda retry karo (1s gap, max 5 tries) isse zyada baar
  # actual module reload safal hoga (sirf interface down/up ke bajaye).
  local unload_tries=0
  local unload_ok=false
  while [ "$unload_tries" -lt 5 ]; do
    if modprobe -r iwlwifi 2>/dev/null; then
      unload_ok=true
      break
    fi
    unload_tries=$((unload_tries + 1))
    sleep 1
  done
  if [ "$unload_ok" = false ]; then
    log "  WARNING: iwlwifi module 5 tries ke baad bhi unload nahi hua (kuch process abhi bhi use kar raha hai) - is baar sirf interface down/up par hi guzara karenge."
  fi

  sleep 2
  modprobe iwlwifi 2>/dev/null || log "  WARNING: iwlwifi module reload fail hua."
  sleep 3
  ip link set "$WIFI_IF" up 2>/dev/null || true
  sleep 2
}

# ---- iwlwifi driver ka fresh reload (poore system reboot jaisa effect, bina
# reboot ke) - jab "queue stuck" jaisi known firmware/driver bug detect ho ----
reset_wifi_driver() {
  log "iwlwifi driver reload shuru kar rahe hain (fix ke liye, jaise reboot karta)..."
  stop_ap_stack
  nmcli device disconnect "$WIFI_IF" >/dev/null 2>&1 || true
  reload_iwlwifi_module
  ensure_connected
  start_ap_stack || log "Hotspot restart fail hua driver reload ke baad, agle cycle me retry hoga."
  log "Driver reload/recovery cycle complete."
  CYCLES_SINCE_HEARTBEAT=0
}

# ---- Cheap check: kernel log me naya iwlwifi stuck-queue/firmware-crash error
# aaya ya nahi (sirf naye lines parse karte hain, poora dmesg buffer nahi -
# isliye CPU load negligible rehta hai). dmesg in-memory hai, koi disk I/O nahi. ----
check_iwlwifi_stuck() {
  [ "$IWLWIFI_AUTO_RECOVER" = true ] || return
  local total_lines new_lines
  total_lines=$(dmesg 2>/dev/null | wc -l)
  [ -z "$total_lines" ] && return
  if [ "$total_lines" -gt "$LAST_DMESG_LINE_COUNT" ]; then
    new_lines=$(dmesg 2>/dev/null | tail -n +"$((LAST_DMESG_LINE_COUNT + 1))")
    LAST_DMESG_LINE_COUNT=$total_lines
    if grep -qiE "iwlwifi.*(stuck|microcode SW error|catastrophic)" <<< "$new_lines"; then
      log "iwlwifi CRITICAL: kernel log me driver error mili -"
      grep -iE "iwlwifi.*(stuck|microcode SW error|catastrophic)" <<< "$new_lines" | while IFS= read -r l; do log "  $l"; done
      reset_wifi_driver
    fi
  else
    LAST_DMESG_LINE_COUNT=$total_lines   # ring buffer wrap/reset ho gaya, resync karo
  fi
}

# =========================== FINAL CLEANUP (Ctrl+C / exit) ===========================
final_cleanup() {
  echo ""
  log "Exiting... final cleanup shuru."
  stop_ap_stack
  rm -f /etc/NetworkManager/conf.d/99-unmanaged-ap.conf
  nmcli general reload 2>/dev/null || systemctl reload NetworkManager 2>/dev/null || true
  if [ "$DNSMASQ_SERVICE_WAS_ACTIVE" = true ]; then
    systemctl start dnsmasq 2>/dev/null || true
  fi
  log "Cleanup done. Internet WiFi untouched."
  exit 0
}
trap final_cleanup INT TERM

# =========================== MAIN ===========================
log "Card AP+STA concurrent mode support check kar rahe hain..."
PHY=$(iw dev "$WIFI_IF" info | awk '/wiphy/{print $2}')
if ! iw phy "phy$PHY" info | grep -A5 "valid interface combinations" | grep -qi "AP"; then
  log "WARNING: Ye card shayad AP + managed mode ek saath support nahi karta."
fi

if [ "$IWLWIFI_CONF_CHANGED" = true ]; then
  log "iwlwifi tuning options naye set hue hain (bt_coex_active=0, swcrypto=1, power_save=0) - apply karne ke liye ek-baar module reload kar rahe hain (agla run se ye already-applied hoga)..."
  reload_iwlwifi_module
fi

ensure_connected
start_ap_stack || log "Pehli koshish me hotspot start nahi hua, monitor loop retry karega."

LAST_DMESG_LINE_COUNT=$(dmesg 2>/dev/null | wc -l)   # baseline - sirf ab se aage ki errors count hongi
log "Monitoring shuru: har $CHECK_INTERVAL sec me WiFi check hoga. Ctrl+C se poora band karo."

while true; do
  sleep "$CHECK_INTERVAL"

  check_iwlwifi_stuck   # cheap: sirf naye dmesg lines check karta hai, driver bug ke liye
  check_client_changes  # cheap: real-time connect/disconnect log (heartbeat ka wait nahi karta)

  if ! is_connected_to_target; then
    log "WiFi disconnect ho gaya ($WIFI_SSID se) ya AP down hai (abhi ka SSID: '$(get_current_ssid)'). Recovery shuru..."
    stop_ap_stack
    # BUG FIX: AP interface (wlp1s0_ap) teardown ke turant baad radio abhi
    # AP->managed mode transition me hota hai - isi turant reconnect attempt
    # kabhi-kabhi silently fail ho jata tha (scan empty / connect timeout).
    # Thoda settle time dene se ye "kabhi hota hai kabhi nahi" wala issue fix hota hai.
    log "  Radio ko settle hone ka time (3s) de rahe hain..."
    sleep 3
    ensure_connected
    start_ap_stack || log "Hotspot restart fail hua, agle cycle me phir try hoga."
    log "Recovery cycle complete -> WiFi: $(is_connected_to_target && echo OK || echo FAIL) (SSID: $(get_current_ssid)), AP_STACK_UP=$AP_STACK_UP"
    CYCLES_SINCE_HEARTBEAT=0
    continue
  fi

  # WiFi connected hai lekin hostapd kisi wajah se mar gaya ho, to bhi restart karo
  if [ "$AP_STACK_UP" = false ] || [ ! -f "$HOSTAPD_PID_FILE" ] || ! kill -0 "$(cat "$HOSTAPD_PID_FILE" 2>/dev/null)" 2>/dev/null; then
    log "Hotspot process down mil raha hai, restart kar rahe hain..."
    stop_ap_stack
    if start_ap_stack; then
      AP_START_FAIL_STREAK=0
    else
      AP_START_FAIL_STREAK=$((AP_START_FAIL_STREAK + 1))
      # BUG FIX: pehle sirf ek generic "retry hoga" log aata tha har fail
      # attempt par - agar ye lagatar bahut der tak fail hota rahe (jaise AP
      # interface creation hi fail ho rahi ho), to koi loud/escalating signal
      # nahi tha ki "ye normal transient nahi hai, kuch zyada der se atka hai".
      log "Hotspot restart fail hua ($AP_START_FAIL_STREAK consecutive baar), agle cycle me phir try hoga."
      if [ "$AP_START_FAIL_STREAK" -ge 5 ]; then
        log "WARNING: Hotspot $AP_START_FAIL_STREAK cycles se start nahi ho pa raha - WiFi connected hai lekin AP consistently fail ho raha hai, ye normal transient issue nahi lagta."
      fi
    fi
    CYCLES_SINCE_HEARTBEAT=0
  else
    AP_START_FAIL_STREAK=0
    # Actual health check har $CHECK_INTERVAL (30s) par hota hai (fast recovery
    # ke liye zaroori), lekin heartbeat LOG sirf har $HEARTBEAT_INTERVAL sec
    # (default 3 min) me print hota hai taaki logs spam na ho.
    CYCLES_SINCE_HEARTBEAT=$((CYCLES_SINCE_HEARTBEAT + 1))
    if [ "$CYCLES_SINCE_HEARTBEAT" -ge "$HEARTBEAT_CYCLES" ]; then
      log "Heartbeat OK: WiFi='$WIFI_SSID' connected, hostapd alive (pid $(cat "$HOSTAPD_PID_FILE" 2>/dev/null))."
      log_connected_clients
      log_conntrack_usage
      CYCLES_SINCE_HEARTBEAT=0
    fi
  fi
done
