# TODO & Field Validation Notes

## Field-Verified Findings

- **Initial Wi-Fi provisioning requires real internet / Orvibo cloud access (even via Matter):**
  Tested on real MixPad D1 hardware: Matter provisioning via Apple Home (iPad) **failed** when
  pointed at the offline laptop SoftAP (no internet access). Connecting the iPad to a working,
  internet-connected 2.4 GHz Wi-Fi (same SSID/passphrase) succeeded immediately.
- **Decoy AP mode (`TAKEOVER_MODE=softap`, `WIFI_SPOOF_MODE=0`) — field-verified:**
  Provisioned a factory-reset MixPad onto a temporary internet-connected 2.4 GHz SSID
  (`Mixpad-OTA` on a router/AP) via Matter/Apple Home, disabled that temporary SSID, and started
  `run.sh up --release-wifi` with the matching SoftAP SSID/passphrase. The MixPad joined the
  laptop SoftAP automatically and fetched the takeover payload.
- **Same-Wi-Fi external DNS mode (`TAKEOVER_MODE=external-dns`) — field-verified:**
  Tested with Pi-hole local DNS `A` records (`lgs.orvibo.com`, `homemate.orvibo.com`,
  `download.orvibo.com` → provisioner LAN IP). Confirmed stock Orvibo firmware respects
  DHCP-offered DNS. Note: Pi-hole must be restarted/flushed if a stale upstream IP for
  `lgs.orvibo.com` is returned alongside the local IP, otherwise `libcurl` fails over to the real
  Orvibo IP and bypasses the spoof.
- **`block-ota` + reboot persistence + `--revert` — field-verified:**
  Verified `/usr/bin/orb_start_upgrade` bind-mount shadow, `auto_upgrade=0`, `/proc/mounts`
  detection (fixing BusyBox `mountpoint -q` returning false on regular-file bind mounts),
  survival across reboot via `/etc/init.d/S50dropbear`, refusal logging in `/userdata/takeover.log`,
  and clean restoration via `block-ota --revert`.
- **`provision` with `TARGET_WIFI_MODE=clear`, `REPLACE_BOOT_SPLASH=1`, and active `block-ota` — field-verified:**
  Provisioned over `external-dns` mode with `block-ota` active beforehand; verified clean boot
  into OpenMixPad with Improv BLE Wi-Fi onboarding, `provision --verify-only` passing, and
  implicit `block-ota` cleanup (no `orb_start_upgrade` mount, `/oem/no_ota.sh` removed, and
  `S50dropbear` replaced cleanly).

## Remaining / Untested Items

- **Built-in same-Wi-Fi DNS spoofer (`TAKEOVER_MODE=dns`):**
  Implemented (`dns/` container with `dnsmasq` DNS-only on `SERVER_IP:53`), not tested on real
  hardware.
- **Online Decoy AP (`UPLINK_IFACE` NAT + delayed DNS spoofing):**
  Not needed now that temporary-online-SSID → SoftAP and `external-dns` are both field-verified,
  but could be explored if someone wants single-SSID onboarding + takeover without touching their
  router/AP.
