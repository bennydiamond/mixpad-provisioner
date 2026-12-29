FROM alpine:3.20
# rfkill is BusyBox's own applet on this Alpine version, not a separate apk
# package (there's no "rfkill" package in the 3.20 index).
RUN apk add --no-cache hostapd dnsmasq iproute2 iw iptables tcpdump
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
