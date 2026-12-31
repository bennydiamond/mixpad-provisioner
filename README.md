# MixPad D1 Initial Takeover & One-Shot Provisioner

Standalone, disposable toolkit to take over one or more **factory-stock** Orvibo MixPad D1
devices over Wi-Fi (no serial console or enclosure opening required) and convert them in a
single pass to the latest release of the [OpenMixPad firmware](https://github.com/bennydiamond/openmixpad-fw-d1).

Once your MixPad(s) are provisioned, you no longer need this repository — use `openmixpad-fw-d1`
directly for ongoing updates.

> [!IMPORTANT]
> **Update to the latest official Orvibo firmware first!** Before attempting takeover or
> provisioning with this tool, update your stock MixPad D1 to the latest official Orvibo
> release (Linux 4.4.194 / HomeAI OS 4.1.6.x). Older stock firmware versions may have
> different partition layouts, older libraries, or different boot scripts that have not been
> tested with this tool.

## Prerequisites

- Linux host with Docker + Compose plugin (`docker compose`)
- **If using `TAKEOVER_MODE=softap` (default):**
  - Wi-Fi adapter supporting AP mode (`iw list` → "Supported interface modes" includes `AP`)
  - Port 53 free on `AP_IFACE` (if `systemd-resolved` holds `:53`, set `DNSStubListener=no` in
    `/etc/systemd/resolved.conf` and restart it)
  - `AP_IFACE` released from NetworkManager before `hostapd` starts, since the two fight over the
    radio otherwise: pass `run.sh up --release-wifi` (undone by `down --restore-wifi`), or run
    `nmcli device set <iface> managed no` yourself first if NetworkManager doesn't manage it on your
    host, or you'd rather control that by hand. Not automatic on every `up`, since it's a host-wide
    change (it can affect Wi-Fi on the host beyond this toolkit) that should be opt-in, not a
    surprise side effect.
- **If using `TAKEOVER_MODE=external-dns` (field-verified) or `TAKEOVER_MODE=dns` (*untested*) — same Wi-Fi / no SoftAP:**
  - No Wi-Fi AP mode or NetworkManager release required — works over your existing Wi-Fi or wired Ethernet.
  - Host firewall must allow incoming TCP `80` (and UDP/TCP `53` for `TAKEOVER_MODE=dns`; `dnsmasq`
    binds only `SERVER_IP:53`, so it coexists cleanly with `systemd-resolved` on `127.0.0.53:53`).
  - Ability to point the MixPad's DNS to `SERVER_IP` (`dns` mode) or add DNS overrides on your
    router / Pi-hole / AdGuard Home (`external-dns` mode).
  - **Assumption:** Stock Orvibo firmware must respect the DHCP-offered DNS server and not bypass
    it with hardcoded external resolvers. If your stock firmware bypasses local DNS, use `softap`
    mode instead.

## Quick Start

```bash
# 1. Clone with the openmixpad-fw-d1 submodule
git clone --recurse-submodules https://github.com/bennydiamond/mixpad-provisioner.git
cd mixpad-provisioner

# 2. Interactive setup wizard: configures .env (SSID, multiple ALLOWED_MACS,
#    custom SSH key & root password)
./scripts/init.sh

# 3. Download the latest stable firmware release, and build the customized takeover
#    OTA archive and Docker images (--build-firmware builds the firmware from source)
./scripts/build.sh

# 4. Start the takeover stack
#    SoftAP mode:
./scripts/run.sh up --release-wifi
#    Same-Wi-Fi DNS mode (TAKEOVER_MODE=dns or external-dns):
./scripts/run.sh up
```

Every script supports `-h` / `--help` and prints usage on invalid arguments.

## Choosing an Outcome

Every path starts and ends the same way; only the step in between changes:

```
init.sh → build.sh → run.sh up --release-wifi
   → join the device to the softAP, tap Check for update → Update
   → run.sh status                 (confirms "SSH ready")
   → ← pick ONE outcome from the table below →
   → run.sh down --restore-wifi    (always do this last)
```

| Outcome | Command | Result |
| :--- | :--- | :--- |
| **Keep stock, SSH only** | *(nothing — stop here)* | Stock Orvibo experience untouched; permanent root SSH added. Stock updater is still live and could apply a real Orvibo OTA on its own later. |
| **Keep stock, SSH + OTA blocked** | `run.sh block-ota --device root@<IP>` | Same as above, plus the stock updater is neutralized (survives reboots, reversible). Stock app/cloud features keep working — only OTA is blocked. |
| **Undo the OTA block** | `run.sh block-ota --device root@<IP> --revert` | Back to "keep stock, SSH only". |
| **Convert to OpenMixPad** | `run.sh provision --device root@<IP>` | Stock firmware fully replaced; stock updater removed entirely (any OTA block is auto-cleared). Use `openmixpad-fw-d1` for updates from here on. |

Details on each step — joining the device to the softAP, what `provision` does phase by phase, and
resuming an interrupted run — are in the step-by-step guide below.

## Step-by-Step: Takeover & Provision

### 1. Re-enable SSH on each stock MixPad
Choose the networking mode in `init.sh` (`TAKEOVER_MODE`):

- **Same-Wi-Fi external DNS (`TAKEOVER_MODE=external-dns`, no SoftAP, no `:53`, field-verified with Pi-hole):**
  If you already run Pi-hole, AdGuard Home, Unbound, or a router with local DNS overrides:
  1. Ensure the MixPad is already connected to your home 2.4 GHz Wi-Fi with normal internet access
     (if factory-reset, onboard it first via the Orvibo app or Matter/Apple Home **before**
     enabling the DNS overrides below — initial Wi-Fi provisioning fails without internet/cloud
     access).
  2. In `init.sh`, choose **Same-Wi-Fi external DNS** (`TAKEOVER_MODE=external-dns`) and confirm
     `SERVER_IP` is this machine's LAN IP.
  3. Run `./scripts/build.sh` and `./scripts/run.sh up` — this starts **only** `takeover-api`
     on `:80`.
  4. Add DNS `A` overrides on your DNS server pointing `lgs.orvibo.com`, `homemate.orvibo.com`,
     and `download.orvibo.com` to `SERVER_IP` (and restart/flush the DNS resolver if needed so no
     stale Orvibo IP is returned alongside `SERVER_IP`).
  5. Remove those DNS overrides once takeover/provisioning is finished.

- **Same-Wi-Fi DNS spoofer (`TAKEOVER_MODE=dns`, no SoftAP — *untested*):**
  > [!WARNING]
  > Built-in `TAKEOVER_MODE=dns` mode is **untested** on real hardware (unlike `external-dns` and
  > `softap`, which are field-verified). If it does not work on your MixPad, use `external-dns` or
  > fall back to `TAKEOVER_MODE=softap`.

  Keep both the MixPad and the provisioner machine on your existing home Wi-Fi/LAN.
  1. In `init.sh`, choose **Same-Wi-Fi DNS spoofer** (`TAKEOVER_MODE=dns`) and confirm
     `SERVER_IP` is this machine's LAN IP.
  2. Run `./scripts/build.sh` and `./scripts/run.sh up` — this starts `takeover-dns` (DNS-only
     `dnsmasq` on `SERVER_IP:53`, forwarding all non-Orvibo queries to `UPSTREAM_DNS`) and
     `takeover-api` on `:80`.
  3. Point your router's DHCP DNS server (or per-device DNS for the MixPad, if supported) to
     `SERVER_IP`. Power-cycle or reconnect the MixPad so it picks up the new DNS server.
  4. Revert your router's DNS setting once takeover/provisioning is finished.

  > [!TIP]
  > **Troubleshooting same-Wi-Fi DNS & firewall (`dns` / `external-dns`):**
  > - **Check host firewall:** Make sure incoming TCP `80` (and UDP/TCP `53` for `dns` mode) is not
  >   blocked on the provisioner host — e.g. on Ubuntu run `sudo ufw status`; if active, allow your
  >   LAN subnet (`sudo ufw allow from <LAN_SUBNET> to any port 80 proto tcp`, plus `port 53` for
  >   `dns` mode).
  > - **Verify DNS overrides:** Test each domain directly against your DNS server (`SERVER_IP` for
  >   `dns` mode, or your router/Pi-hole IP for `external-dns` mode):
  >   ```bash
  >   dig @<DNS_IP> lgs.orvibo.com A +short
  >   dig @<DNS_IP> homemate.orvibo.com A +short
  >   dig @<DNS_IP> download.orvibo.com A +short
  >   ```
  >   Every query **must return only `SERVER_IP`**. If a real Orvibo IP is also returned alongside
  >   `SERVER_IP`, the MixPad's `libcurl` will fail over to the real IP and bypass the spoof —
  >   flush/restart your DNS resolver (e.g. in Pi-hole: **Settings → System → Restart DNS resolver**;
  >   note that Pi-hole normally labels Local DNS answers as `Served from cache`).
  > - **MixPad still not hitting `takeover-api`?** Reboot the MixPad once so it clears any cached
  >   DNS/DHCP state, then check `./scripts/run.sh logs api`.

- **SoftAP — already on your home Wi-Fi (`TAKEOVER_MODE=softap`, `WIFI_SPOOF_MODE=1`, field-verified):** In `init.sh`, choose
  SoftAP + Wi-Fi spoof mode, set `AP_SSID` and `AP_PASSPHRASE` to match your real Wi-Fi, list all
  target device MACs (comma-separated) in `ALLOWED_MACS`, and temporarily block those MACs
  on your main Wi-Fi controller (or power off your main AP). Power-cycle the MixPad so it
  joins the laptop softAP.
- **SoftAP — factory-reset / never provisioned (`TAKEOVER_MODE=softap`, `WIFI_SPOOF_MODE=0`, Decoy AP mode, field-verified):**
  Initial Wi-Fi onboarding on a factory-reset stock MixPad **requires real internet / Orvibo cloud
  access** — it fails on an offline SoftAP even when provisioning via Matter (Apple Home). Instead:
  1. Choose decoy AP mode in `init.sh` (disables the MAC allowlist) with a temporary SSID
     (e.g. `Mixpad-OTA`) and WPA2 passphrase.
  2. Temporarily create a **real internet-connected 2.4 GHz Wi-Fi** (e.g. a temporary SSID
     on your router/AP or a phone hotspot) with that exact same SSID and passphrase, and
     provision Wi-Fi onto the MixPad (via the Orvibo app or Matter/Apple Home; update to the
     latest stock Orvibo firmware while online).
  3. Disable that temporary Wi-Fi, then start `./scripts/run.sh up --release-wifi` on your
     laptop — the MixPad will automatically reconnect to the SoftAP on its own and fetch the
     takeover payload.

  > [!TIP]
  > **Orvibo app failing to set Wi-Fi on a factory-reset MixPad?** (For example on GrapheneOS
  > or older phones/iPads.) Use **Matter provisioning** as a fallback — e.g. add the MixPad
  > through Apple's **Home** app on a recent iPhone/iPad while connected to a **working,
  > internet-connected** 2.4 GHz Wi-Fi (it will fail on an offline SoftAP with no internet).
  > Matter writes the Wi-Fi credentials directly to the MixPad, and once it joins that Wi-Fi
  > you do **not** need to add it to the Orvibo app at all — you can then either enable
  > `TAKEOVER_MODE=external-dns` overrides on that same Wi-Fi, or disable the temporary SSID
  > and start the matching SoftAP.
- On the MixPad panel, open **Settings → System Update**. Be patient — the device hits
  `lgs.orvibo.com` HTTPS timeouts before falling back to plaintext `homemate.orvibo.com`, so
  the typical cadence is:
  - **~70 seconds** after joining the SoftAP: first HTTP query hits the kernel channel
    (`HomeAI_OS_Kernel`, declined).
  - **~30 seconds later (~1.5–2 minutes total after joining)**: HTTP query hits the app
    channel (`HomeAI_OS`) and the **Update** button appears on the MixPad LCD (re-enter
    **Settings → System Update** if it hasn't refreshed).
  - **~60 seconds** after tapping **Update** before the takeover package downloads.
  - **~60–90 seconds** after the package downloads before Dropbear SSH opens (`do_upgrade_oem`
    runs live as root with no reboot).
- Monitor connected devices and watch it transition to `SSH ready` (pass `--capture` to `up`
  if you want to record SoftAP traffic to `captures/`):
  ```bash
  ./scripts/run.sh status --watch
  ```

### 2. One-shot full provisioning
Preview with `--dry-run`, then run the full conversion:
```bash
./scripts/run.sh provision --device root@10.201.126.83 --dry-run
./scripts/run.sh provision --device root@10.201.126.83
```

> [!TIP]
> **Just want permanent SSH back, not OpenMixPad?** Then stop before this step.
> The takeover OTA you ran in Step 1 (tapping **Update** on the panel) already
> installs *permanent* SSH on its own: it writes Dropbear host keys, your
> `authorized_keys`, and the hashed `ROOT_PASSWORD` to `/oem`, plus a persistent
> `S50dropbear` into the overlay, so SSH survives reboots on port 22. Confirm it
> with `./scripts/run.sh status` (it reports `SSH ready` after actually logging in
> with your key), then simply **do not run `provision`** — the stock Orvibo
> experience is left fully intact. The one lasting change is cosmetic, and doubles
> as a handy tell-tale: the stock LCD UI will from then on report HomeAI version
> `9.9.9` (the spoofed update version), so any device showing `9.9.9` has been
> through the takeover OTA and has SSH re-enabled — you can spot opened devices at
> a glance without querying them. You can still run `provision` on the device later
> to convert it fully. To also stop the stock updater from ever pulling a real Orvibo
> OTA on its own, see [Optional: block stock Orvibo OTA](#optional-block-stock-orvibo-ota) below.

What `provision` does (power-loss-safe, resumable):
1. **Sets up and verifies persistent SSH first** (`S50dropbear`, `S01logging`, host keys, your
   `authorized_keys`, and hashed `ROOT_PASSWORD`), then verifies key-auth SSH before making
   any destructive change. SSH is never disrupted by later phases.
2. **Backs up every partition it will modify** (`/oem`, `/userdata`, `/orb_data`,
   `/overlay/upper`) directly to `backups/<mac>-<timestamp>/` on your laptop (with SHA-256
   checksums and `RESTORE.txt`) before any file is erased or altered (`--skip-backup` to
   bypass).
3. **Fixes DHCP IP hopping** (`clientid` + persistent MAC-seeded `/userdata/cfg/dhcpcd.duid`).
4. **Stops stock Orvibo daemons & purges bloatware** across `/oem` and `/userdata` (~235 MB
   freed before installing the custom stack).
5. **Bootstraps `/orb_data/recovery/`** (cleans stock `/orb_data/local_music/` and installs
   `mixpad_updater`, `mixpad_recovery_web`, `mixpad_recovery_lcd`).
6. **Installs one-time scripts & assets** (`proc_limits.sh`, `btn_listener.sh`,
   `power-key.sh`, `thermal_supervisor.sh`, `apply_network.sh`, `pw_recovery.sh`, D-Bus
   policy `org.mixpad.conf`, and `provisioning_success.wav`).
7. **Applies the `full` update package** via `mixpad_updater apply --no-services --no-reboot`
   (writes `/userdata/update-manifest.json` so all 41 components verify clean from boot 1).
8. **Optionally replaces U-Boot & Linux kernel boot splashes** (`REPLACE_BOOT_SPLASH=1` in
   `.env` or `--with-splash`; **off by default** because writing to `/dev/block/by-name/boot`
   is potentially dangerous and a power loss or incompatible layout could brick the device,
   requiring Rockchip Maskrom USB recovery). Preserves the device's own `rk-kernel.dtb`,
   flashes with `conv=notrunc,fsync`, and verifies read-back SHA-256. Can also be run
   standalone via `./scripts/run.sh splash --device root@<IP>`.
9. **Arms `S98_lunch_init` and `/etc/power-key.sh`**, applies `TARGET_WIFI_MODE` (`keep`,
   `set`, or `clear` — so you can preserve existing Wi-Fi, pre-seed target credentials, or
   boot cleanly into SoftAP/BLE Improv onboarding without Wi-Fi credentials), verifies
   SHA-256 checksums, locks `/overlay` and `/oem` read-only, and reboots into OpenMixPad.
10. **Runs post-boot verification** (`mixpad_updater verify-installed`, single `syslogd`,
    `S50dropbear`, `:8080/healthz`, `mixpad_gui`, disk/RAM/BT checks).

### Optional: block stock Orvibo OTA

Relevant **only** on a keep-stock device (SSH re-enabled, `provision` *not* run). Such a device
still runs Orvibo's updater, so it can one day download and apply a real Orvibo OTA on its own —
overwriting `/oem` (and your takeover SSH) or reflashing partitions. `block-ota` neutralizes that
while leaving the rest of the stock experience intact:

```bash
./scripts/run.sh block-ota --device root@10.201.126.83            # set up
./scripts/run.sh block-ota --device root@10.201.126.83 --dry-run  # preview first
./scripts/run.sh block-ota --device root@10.201.126.83 --revert   # undo
```

It shadows the single on-device entry point both OTA channels funnel through
(`/usr/bin/orb_start_upgrade`) with a no-op, re-applied every boot from the takeover's
`S50dropbear` (so it survives reboots), and sets `auto_upgrade=0`. **DNS is left untouched**, so
the stock app and cloud features keep working. Everything it does is undone by `--revert`.

You do **not** need this on a converted device: `provision` removes the stock updater entirely and
automatically clears any `block-ota` left behind.

### 3. Resume or safe restart after an interruption
- **Interrupted mid-way (Ctrl-C, Wi-Fi drop, power loss)?** Simply re-run the same command:
  `./scripts/run.sh provision --device root@<IP>` — completed phases in
  `/userdata/.provision_state` are automatically skipped.
- **Need a clean restart?** Pass `--restart` to wipe partial provisioning artifacts and
  restart from Phase 1 while **preserving SSH keys, `S50dropbear`, and Wi-Fi credentials**.

### 4. Tear down & hand off to your main Wi-Fi
```bash
./scripts/run.sh down --restore-wifi
```
Unblock the device MAC(s) on your main Wi-Fi controller and reboot the MixPad — it will
rejoin your main Wi-Fi with its deterministic MAC Client ID (`Option 61`) and full
OpenMixPad software.

To reclaim disk space once you're done (removing the locally built Docker images, downloaded
`firmware/`, rendered takeover OTA package, and logs — while preserving `.env`, `keys/`, and
`backups/`):
```bash
./scripts/clean.sh --dry-run   # preview what will be removed
./scripts/clean.sh             # remove generated artifacts (add --submodule if you used --build-firmware)
```

## Logs & Troubleshooting

Two upload-ready logs are maintained automatically (with `AP_PASSPHRASE` and `ROOT_PASSWORD`
redacted):
- `logs/build.log` — output of `scripts/build.sh`
- `logs/run.log` — output of `scripts/run.sh` (`up`, `down`, `provision`, `block-ota`), including an
  automatic remote diagnostic dump (`df -h`, `mount`, `ps`, `/var/log/messages`,
  `.provision_state`, container logs) if `provision` encounters an error.

## License

Free for noncommercial use: personal, hobby, research and noncommercial organizations. This repository's own
work, including the takeover tooling, is licensed under the
[PolyForm Noncommercial License 1.0.0](LICENSE.md); commercial use needs a separate license from the copyright
holder. This is not an open-source license. The `openmixpad-fw-d1` submodule carries its own license and notices.
