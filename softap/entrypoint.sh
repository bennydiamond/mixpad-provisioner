#!/bin/sh
# Bring up an open/WPA2 softAP on AP_IFACE, hand out DHCP, and answer the
# stock Orvibo OTA domains with our own IP. Runs in the host network namespace.
#
# Sequence matters: hostapd must own the radio and we must assign the gateway
# IP before dnsmasq binds to the interface.
set -eu

: "${AP_IFACE:?AP_IFACE is required (the laptop's Wi-Fi interface, e.g. wlan0)}"
: "${AP_SSID:?AP_SSID is required}"
: "${SERVER_IP:?SERVER_IP is required (the AP gateway IP, e.g. 10.201.126.1)}"
AP_CHANNEL="${AP_CHANNEL:-6}"
AP_PASSPHRASE="${AP_PASSPHRASE:-}"            # empty -> open network
DHCP_START="${DHCP_START:-10.201.126.50}"
DHCP_END="${DHCP_END:-10.201.126.150}"
DHCP_NETMASK="${DHCP_NETMASK:-255.255.255.0}"
SPOOF_DOMAINS="${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}"
UPSTREAM_DNS="${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}"
UPLINK_IFACE="${UPLINK_IFACE:-}"             # set to e.g. eth0 to NAT to the internet
WIFI_SPOOF_MODE="${WIFI_SPOOF_MODE:-1}"      # 1 = enforce ALLOWED_MACS; 0 = decoy AP (no MAC ACL)
ALLOWED_MACS="${ALLOWED_MACS:-}"             # comma-separated; used only when WIFI_SPOOF_MODE=1
CAPTURE_FILE="${CAPTURE_FILE:-}"             # optional filename under /captures for tcpdump pcap

if [ "$WIFI_SPOOF_MODE" = "0" ]; then
  ALLOWED_MACS=""
fi

log() { echo "[softap] $*"; }

# --- radio prep ------------------------------------------------------------
rfkill unblock wifi 2>/dev/null || true
ip link set "$AP_IFACE" down 2>/dev/null || true
iw dev "$AP_IFACE" set type managed 2>/dev/null || true

# --- hostapd config --------------------------------------------------------
HOSTAPD_CONF=/tmp/hostapd.conf
{
  echo "interface=$AP_IFACE"
  echo "driver=nl80211"
  echo "ssid=$AP_SSID"
  echo "hw_mode=g"
  echo "channel=$AP_CHANNEL"
  echo "auth_algs=1"
  echo "wmm_enabled=1"
  if [ -n "$AP_PASSPHRASE" ]; then
    echo "wpa=2"
    echo "wpa_passphrase=$AP_PASSPHRASE"
    echo "wpa_key_mgmt=WPA-PSK"
    echo "rsn_pairwise=CCMP"
  fi
  if [ -n "$ALLOWED_MACS" ]; then
    echo "macaddr_acl=1"
    echo "accept_mac_file=/tmp/hostapd.accept"
  fi
} > "$HOSTAPD_CONF"

# --- MAC allowlist -----------------------------------------------------
# Rejects association from anything but the listed MACs, before DHCP even
# runs. Mainly for impersonating a device's *already-known* SSID (its real
# home network): once that SSID is broadcast with matching credentials,
# every other device in the house that remembers it will also try to join
# a visible AP with no internet behind it. The ACL keeps this to the one
# target device.
if [ -n "$ALLOWED_MACS" ]; then
  : > /tmp/hostapd.accept
  for m in $(echo "$ALLOWED_MACS" | tr ',' ' '); do
    if echo "$m" | grep -Eq '^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$'; then
      echo "$m" >> /tmp/hostapd.accept
    else
      log "warn: ignoring malformed MAC in ALLOWED_MACS: $m"
    fi
  done
  log "MAC allowlist: $(tr '\n' ' ' < /tmp/hostapd.accept)"
elif [ "$WIFI_SPOOF_MODE" = "0" ]; then
  log "WIFI_SPOOF_MODE=0 (decoy AP mode): MAC allowlist disabled"
fi

log "hostapd.conf:"; sed 's/^/    /' "$HOSTAPD_CONF"

# --- dnsmasq config (DHCP + DNS spoof) -------------------------------------
DNSMASQ_CONF=/tmp/dnsmasq.conf
{
  echo "interface=$AP_IFACE"
  echo "bind-interfaces"
  echo "no-resolv"
  echo "no-hosts"
  echo "log-queries"
  echo "log-facility=-"
  echo "dhcp-range=$DHCP_START,$DHCP_END,$DHCP_NETMASK,12h"
  echo "dhcp-option=3,$SERVER_IP"   # gateway
  echo "dhcp-option=6,$SERVER_IP"   # DNS = us
  for s in $(echo "$UPSTREAM_DNS" | tr ',' ' '); do echo "server=$s"; done
  for d in $(echo "$SPOOF_DOMAINS" | tr ',' ' '); do echo "address=/$d/$SERVER_IP"; done
} > "$DNSMASQ_CONF"
log "dnsmasq.conf:"; sed 's/^/    /' "$DNSMASQ_CONF"

cleanup() {
  log "shutting down"
  [ -n "${TCPDUMP_PID:-}" ] && kill -INT "$TCPDUMP_PID" 2>/dev/null || true
  [ -n "${HOSTAPD_PID:-}" ] && kill "$HOSTAPD_PID" 2>/dev/null || true
  [ -n "${DNSMASQ_PID:-}" ] && kill "$DNSMASQ_PID" 2>/dev/null || true
  [ -n "${TCPDUMP_PID:-}" ] && wait "$TCPDUMP_PID" 2>/dev/null || true
  ip addr flush dev "$AP_IFACE" 2>/dev/null || true
}
trap cleanup INT TERM EXIT

# --- start AP --------------------------------------------------------------
log "starting hostapd on $AP_IFACE"
hostapd "$HOSTAPD_CONF" &
HOSTAPD_PID=$!

# Give hostapd a moment to take the interface into AP mode.
sleep 3
if ! kill -0 "$HOSTAPD_PID" 2>/dev/null; then
  log "hostapd exited early - is $AP_IFACE free? (stop NetworkManager/wpa_supplicant on the host)"
  exit 1
fi

log "assigning $SERVER_IP/24 to $AP_IFACE"
ip addr flush dev "$AP_IFACE" 2>/dev/null || true
ip addr add "$SERVER_IP/24" dev "$AP_IFACE"
ip link set "$AP_IFACE" up

# --- optional NAT to the internet ------------------------------------------
if [ -n "$UPLINK_IFACE" ]; then
  log "enabling NAT via $UPLINK_IFACE"
  echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
  iptables -t nat -C POSTROUTING -o "$UPLINK_IFACE" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -o "$UPLINK_IFACE" -j MASQUERADE
  iptables -C FORWARD -i "$AP_IFACE" -o "$UPLINK_IFACE" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -i "$AP_IFACE" -o "$UPLINK_IFACE" -j ACCEPT
  iptables -C FORWARD -i "$UPLINK_IFACE" -o "$AP_IFACE" -m state \
    --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -i "$UPLINK_IFACE" -o "$AP_IFACE" -m state \
       --state RELATED,ESTABLISHED -j ACCEPT
fi

# --- optional packet capture -----------------------------------------------
TCPDUMP_PID=""
if [ -n "$CAPTURE_FILE" ]; then
  mkdir -p /captures
  CAPTURE_PATH="/captures/$CAPTURE_FILE"
  log "starting packet capture on $AP_IFACE -> $CAPTURE_PATH"
  tcpdump -Z root -i "$AP_IFACE" -s 0 -U -n -w "$CAPTURE_PATH" &
  TCPDUMP_PID=$!
fi

# --- start DHCP + DNS ------------------------------------------------------
log "starting dnsmasq"
dnsmasq --keep-in-foreground --conf-file="$DNSMASQ_CONF" &
DNSMASQ_PID=$!

log "up. AP=$AP_SSID gw=$SERVER_IP  (Ctrl-C to stop)"
wait "$HOSTAPD_PID" "$DNSMASQ_PID"
