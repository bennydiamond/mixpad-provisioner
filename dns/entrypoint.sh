#!/bin/sh
# Run a DNS-only spoofer (no hostapd, no DHCP) on the existing LAN/Wi-Fi.
# Answers SPOOF_DOMAINS with SERVER_IP and forwards all other queries to
# UPSTREAM_DNS. Runs in the host network namespace.
set -eu

: "${SERVER_IP:?SERVER_IP is required (this machine's LAN IP, e.g. 192.168.1.50)}"
SPOOF_DOMAINS="${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}"
UPSTREAM_DNS="${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}"
CAPTURE_FILE="${CAPTURE_FILE:-}"

log() { echo "[dns] $*"; }

# Verify SERVER_IP is assigned to a local interface so dnsmasq can bind it
# without colliding with systemd-resolved on 127.0.0.53:53.
LISTEN_IFACE="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$SERVER_IP" '$4 ~ ("^" ip "/") { print $2; exit }')"
if [ -z "$LISTEN_IFACE" ]; then
  log "ERROR: SERVER_IP=$SERVER_IP is not assigned to any local interface."
  log "Available IPv4 addresses on this host:"
  ip -o -4 addr show scope global 2>/dev/null | awk '{print "    " $2 ": " $4}' || true
  log "Update SERVER_IP in .env to this machine's LAN IP and retry."
  exit 1
fi
log "binding DNS on $SERVER_IP:53 (interface $LISTEN_IFACE)"

# --- dnsmasq config (DNS-only, no DHCP) ------------------------------------
DNSMASQ_CONF=/tmp/dnsmasq.conf
{
  echo "listen-address=$SERVER_IP"
  echo "bind-interfaces"
  echo "no-resolv"
  echo "no-hosts"
  echo "log-queries"
  echo "log-facility=-"
  for s in $(echo "$UPSTREAM_DNS" | tr ',' ' '); do
    [ -n "$s" ] && echo "server=$s"
  done
  for d in $(echo "$SPOOF_DOMAINS" | tr ',' ' '); do
    [ -n "$d" ] && echo "address=/$d/$SERVER_IP"
  done
} > "$DNSMASQ_CONF"
log "dnsmasq.conf:"; sed 's/^/    /' "$DNSMASQ_CONF"

cleanup() {
  log "shutting down"
  [ -n "${TCPDUMP_PID:-}" ] && kill -INT "$TCPDUMP_PID" 2>/dev/null || true
  [ -n "${DNSMASQ_PID:-}" ] && kill "$DNSMASQ_PID" 2>/dev/null || true
  [ -n "${TCPDUMP_PID:-}" ] && wait "$TCPDUMP_PID" 2>/dev/null || true
}
trap cleanup INT TERM EXIT

# --- optional packet capture -----------------------------------------------
TCPDUMP_PID=""
if [ -n "$CAPTURE_FILE" ]; then
  mkdir -p /captures
  CAPTURE_PATH="/captures/$CAPTURE_FILE"
  log "starting packet capture on $LISTEN_IFACE (host $SERVER_IP, ports 53/80/443) -> $CAPTURE_PATH"
  tcpdump -Z root -i "$LISTEN_IFACE" -s 0 -U -n -w "$CAPTURE_PATH" \
    "host $SERVER_IP and (port 53 or port 80 or port 443)" &
  TCPDUMP_PID=$!
fi

# --- start DNS -------------------------------------------------------------
log "starting dnsmasq (DNS-only)"
dnsmasq --keep-in-foreground --conf-file="$DNSMASQ_CONF" &
DNSMASQ_PID=$!

log "up. DNS=$SERVER_IP:53  spoofing=$SPOOF_DOMAINS  upstream=$UPSTREAM_DNS  (Ctrl-C to stop)"
wait "$DNSMASQ_PID"
