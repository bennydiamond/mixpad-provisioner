# TODO & Planned Experiments

## 1. Decoy AP + Stock Orvibo App Pairing (`WIFI_SPOOF_MODE=0`)

**Goal:** Validate taking over a brand-new or factory-reset MixPad D1 *without* spoofing the
user's real home Wi-Fi or touching their main AP/router.

### Scenario
1. User configures `WIFI_SPOOF_MODE=0` in `.env` (via `./scripts/init.sh`) with a dedicated
   decoy `AP_SSID` / `AP_PASSPHRASE` (e.g. `MixPad-OTA`). Because `WIFI_SPOOF_MODE=0`,
   `hostapd` disables the MAC allowlist so phones with randomized MACs and new MixPads can
   join freely.
2. User pairs the factory-reset MixPad through the normal Orvibo HomeMate app flow (which
   pairs over Bluetooth and hands the MixPad the decoy SSID/passphrase).
3. Once the MixPad joins the decoy AP, it hits our spoofed `lgs.orvibo.com` /
   `homemate.orvibo.com` endpoints, downloads `HomeAI_OS_takeover_OTA.tar.gz`, enables SSH,
   and `./scripts/run.sh provision` takes over from there.

### Open Questions to Experiment With on Real Hardware
- **Phone connectivity during Orvibo BLE pairing:**
  - Can the phone stay on cellular / normal home Wi-Fi while pairing the MixPad over BLE and
    typing the decoy SSID/passphrase manually? (If yes, the phone never sees our spoofed DNS
    at all!)
  - Or does the Orvibo app require the phone itself to be connected to the decoy Wi-Fi
    network?
- **Cloud reachability when the phone is on the decoy AP:**
  - If the phone *must* join the decoy AP (with `UPLINK_IFACE` NAT enabled so it has internet),
    will the Orvibo app fail its cloud login/pairing checks because `dnsmasq` currently
    spoofs `lgs.orvibo.com` and `homemate.orvibo.com` globally for all clients on the AP?
  - **Possible refinement if the app complains:** Keep `UPLINK_IFACE` NAT enabled and only
    enable Orvibo DNS spoofing after pairing completes (e.g. a `./scripts/run.sh spoof on|off`
    toggle, or scoping DNS/firewall redirection to the MixPad's IP/MAC once it appears in
    `dnsmasq.leases`).
