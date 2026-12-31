#!/usr/bin/env bash
# Interactive setup wizard for mixpad-provisioner.
#
# Prepares this machine for stock Orvibo MixPad D1 takeover and one-shot initial
# provisioning:
#   1. Initializes the openmixpad-fw-d1 git submodule (if empty).
#   2. Walks you through populating .env (Wi-Fi/uplink interfaces, SSID/passphrase,
#      multiple comma-separated device MACs, SSH key pair, and root password).
#
# Usage:
#   scripts/init.sh [OPTIONS]
#
# Options:
#   --non-interactive       Do not prompt; copy .env.example to .env if missing
#                           and validate existing .env
#   -h, --help              Show this help message and exit
#
# Examples:
#   ./scripts/init.sh
#   ./scripts/init.sh --non-interactive
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

non_interactive=0

while [ $# -gt 0 ]; do
	case "$1" in
		--non-interactive) non_interactive=1 ;;
		-h|--help) show_help "$0"; exit 0 ;;
		*) usage_error "$0" "unknown option: $1" ;;
	esac
	shift
done

need_docker

# 1. Ensure openmixpad-fw-d1 and its nested submodules (e.g. src/go/btproxy) are populated.
if [ ! -f "$SUBMODULE_DIR/scripts/build.sh" ] || [ ! -f "$SUBMODULE_DIR/src/go/btproxy/go.mod" ]; then
	info "Initializing openmixpad-fw-d1 and nested git submodules..."
	git -C "$PROV_ROOT" submodule update --init --recursive
fi

# Helper for interactive prompts with a default value.
# Uses readline (-e) on interactive terminals so Backspace, Delete, and arrow keys work.
# Input is always echoed visibly (including passphrases/passwords) so there is no doubt what was entered.
prompt_val() {
	local var_name="$1" label="$2" default_val="$3"
	local reply="" prompt="${label} [${default_val}]: "
	if [ -t 0 ]; then
		IFS= read -r -e -p "$prompt" reply || true
	else
		printf '%s' "$prompt" >&2
		IFS= read -r reply || true
	fi
	if [ -z "$reply" ]; then
		reply="$default_val"
	fi
	printf -v "$var_name" '%s' "$reply"
}

# Helper for optional prompts where typing '-' explicitly clears a non-empty default.
prompt_optional() {
	local var_name="$1" label="$2" default_val="$3"
	local reply="" prompt="${label} [${default_val}]: "
	if [ -t 0 ]; then
		IFS= read -r -e -p "$prompt" reply || true
	else
		printf '%s' "$prompt" >&2
		IFS= read -r reply || true
	fi
	if [ "$reply" = "-" ]; then
		reply=""
	elif [ -z "$reply" ]; then
		reply="$default_val"
	fi
	printf -v "$var_name" '%s' "$reply"
}

list_wifi_ifaces() {
	local d
	for d in /sys/class/net/*/wireless; do
		[ -d "$d" ] || continue
		basename "$(dirname "$d")"
	done
}

list_other_ifaces() {
	local d name
	for d in /sys/class/net/*; do
		name="$(basename "$d")"
		[ "$name" = "lo" ] && continue
		[ -d "$d/wireless" ] && continue
		case "$name" in docker*|br-*|veth*|virbr*) continue ;; esac
		printf '%s\n' "$name"
	done
}

if [ "$non_interactive" = 1 ]; then
	if [ ! -f "$ENV_FILE" ]; then
		cp "$PROV_ROOT/.env.example" "$ENV_FILE"
		chmod 600 "$ENV_FILE"
		info "Created $ENV_FILE from .env.example (edit it before running scripts/build.sh)"
	fi
	load_env
	mode="$(takeover_mode)"
	if [ "$mode" = "softap" ]; then
		validate_mac_list "${ALLOWED_MACS:-}" || die "invalid MAC address in ALLOWED_MACS"
	fi
	resolve_ssh_keys
	info ".env validated (mode: $mode, SSH key: $SSH_KEY_PATH)"
else
	load_env

	printf '\n=== MixPad Provisioner Setup Wizard ===\n' >&2
	printf 'IMPORTANT: Update your stock MixPad D1 to the latest official Orvibo firmware\n' >&2
	printf 'before attempting takeover or provisioning with this tool.\n' >&2
	printf 'Press Enter to accept the [default] value.\n\n' >&2

	printf 'Takeover networking mode:\n' >&2
	printf '  1) SoftAP mode (TAKEOVER_MODE=softap) - This machine broadcasts a 2.4 GHz Wi-Fi AP\n' >&2
	printf '     with built-in DHCP + DNS + OTA API (requires a Wi-Fi adapter supporting AP mode)\n' >&2
	printf '  2) Same-Wi-Fi DNS spoofer (TAKEOVER_MODE=dns) [UNTESTED] - No SoftAP; stay on your existing LAN/Wi-Fi.\n' >&2
	printf '     Runs a built-in DNS spoofer (:53) + OTA API (:80). Point your router/DHCP DNS\n' >&2
	printf '     (or the MixPad'\''s DNS) to this machine'\''s LAN IP.\n' >&2
	printf '  3) Same-Wi-Fi external DNS (TAKEOVER_MODE=external-dns) - No SoftAP, no :53 (field-verified).\n' >&2
	printf '     Runs only the OTA API (:80); configure DNS overrides for Orvibo OTA domains\n' >&2
	printf '     directly on your router, Pi-hole, or AdGuard Home.\n' >&2
	printf '  (Note: Modes 2 & 3 assume the stock MixPad uses the DHCP-offered DNS server.)\n' >&2
	default_mode_choice="1"
	case "${TAKEOVER_MODE:-softap}" in
		dns) default_mode_choice="2" ;;
		external-dns) default_mode_choice="3" ;;
	esac
	mode_choice=""
	prompt_val mode_choice "Choose takeover mode (1/2/3)" "$default_mode_choice"
	case "$mode_choice" in
		1) TAKEOVER_MODE="softap" ;;
		2) TAKEOVER_MODE="dns" ;;
		3) TAKEOVER_MODE="external-dns" ;;
		*) die "invalid choice: $mode_choice" ;;
	esac

	if [ "$TAKEOVER_MODE" = "softap" ]; then
		wifi_list="$(list_wifi_ifaces | paste -sd', ' -)"
		other_list="$(list_other_ifaces | paste -sd', ' -)"
		default_wifi="${AP_IFACE:-$(list_wifi_ifaces | head -n1)}"
		default_wifi="${default_wifi:-wlan0}"
		default_uplink="${UPLINK_IFACE:-$(list_other_ifaces | head -n1)}"

		[ -n "$wifi_list" ] && printf '\nDetected Wi-Fi interfaces: %s\n' "$wifi_list" >&2
		prompt_val AP_IFACE "SoftAP Wi-Fi interface (AP_IFACE)" "$default_wifi"

		[ -n "$other_list" ] && printf 'Detected wired/other interfaces: %s\n' "$other_list" >&2
		prompt_optional UPLINK_IFACE "Optional uplink interface to NAT internet to SoftAP clients (UPLINK_IFACE, '-' for none)" "$default_uplink"

		printf '\nSoftAP operating mode:\n' >&2
		printf '  1) Wi-Fi spoof mode (WIFI_SPOOF_MODE=1) - Impersonate your existing home Wi-Fi\n' >&2
		printf '     (enables MAC allowlist so only your target MixPad(s) join)\n' >&2
		printf '  2) Decoy AP mode (WIFI_SPOOF_MODE=0) - Dedicated temporary SSID (disables MAC allowlist)\n' >&2
		printf '     For factory-new/reset MixPads: pair first on a temporary internet-connected 2.4 GHz\n' >&2
		printf '     SSID with the same name/passphrase, disable that SSID, then start this SoftAP.\n' >&2
		printf '     (Hint: if the Orvibo app fails to set Wi-Fi, provision Wi-Fi via Matter e.g. Apple Home;\n' >&2
		printf '      adding the device to the Orvibo app afterwards is not needed for takeover.)\n' >&2
		default_spoof_choice="1"
		[ "${WIFI_SPOOF_MODE:-1}" = "0" ] && default_spoof_choice="2"
		spoof_choice=""
		prompt_val spoof_choice "Choose SoftAP mode (1/2)" "$default_spoof_choice"
		case "$spoof_choice" in
			1) WIFI_SPOOF_MODE="1" ;;
			2) WIFI_SPOOF_MODE="0" ;;
			*) die "invalid choice: $spoof_choice" ;;
		esac

		if [ "$WIFI_SPOOF_MODE" = "1" ]; then
			printf '\nEnter your real home Wi-Fi SSID/passphrase and list target MixPad MAC(s).\n' >&2
			printf 'Remember to temporarily block those MAC(s) on your main AP during takeover.\n' >&2
			prompt_val AP_SSID "Home Wi-Fi SSID to impersonate (AP_SSID)" "${AP_SSID:-MixPad-OTA}"
			prompt_val AP_PASSPHRASE "Home Wi-Fi WPA2 passphrase (AP_PASSPHRASE)" "${AP_PASSPHRASE:-}"
			prompt_val AP_CHANNEL "SoftAP 2.4 GHz channel (AP_CHANNEL)" "${AP_CHANNEL:-6}"
			while true; do
				prompt_val ALLOWED_MACS "Allowed MixPad MAC(s), comma-separated (ALLOWED_MACS)" "${ALLOWED_MACS:-}"
				if validate_mac_list "$ALLOWED_MACS"; then
					break
				fi
				warn "Invalid MAC format — expected XX:XX:XX:XX:XX:XX (comma-separated for multiple devices)."
			done
		else
			printf '\nDedicated decoy AP mode: MAC allowlist will be disabled.\n' >&2
			prompt_val AP_SSID "Decoy SoftAP SSID (AP_SSID)" "${AP_SSID:-MixPad-OTA}"
			prompt_optional AP_PASSPHRASE "Decoy SoftAP WPA2 passphrase (AP_PASSPHRASE, '-' for open)" "${AP_PASSPHRASE:-}"
			prompt_val AP_CHANNEL "SoftAP 2.4 GHz channel (AP_CHANNEL)" "${AP_CHANNEL:-6}"
			ALLOWED_MACS=""
		fi

		if [ -z "${SERVER_IP:-}" ] || [ "${TAKEOVER_MODE:-softap}" = "softap" ]; then
			# Keep SoftAP gateway default unless user explicitly customized a 10.x/172.x/192.x gateway for SoftAP.
			if [ -z "${SERVER_IP:-}" ] || is_local_ip "$SERVER_IP"; then
				SERVER_IP="10.201.126.1"
			fi
		fi
		SPOOF_DOMAINS="${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}"
		UPSTREAM_DNS="${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}"
	else
		detected_ip="$(detect_lan_ip)"
		default_server_ip="${SERVER_IP:-}"
		if [ -z "$default_server_ip" ] || [ "$default_server_ip" = "10.201.126.1" ]; then
			default_server_ip="$detected_ip"
		fi
		printf '\nSame-Wi-Fi (%s) mode — no SoftAP will be started.\n' "$TAKEOVER_MODE" >&2
		[ -n "$detected_ip" ] && printf 'Detected LAN IPv4 address: %s\n' "$detected_ip" >&2
		while true; do
			prompt_val SERVER_IP "This machine's LAN IPv4 address reachable by the MixPad (SERVER_IP)" "$default_server_ip"
			if printf '%s' "$SERVER_IP" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
				if ! is_local_ip "$SERVER_IP"; then
					warn "$SERVER_IP is not currently assigned to a local interface on this machine."
				fi
				break
			fi
			warn "Invalid IPv4 address: $SERVER_IP"
		done
		prompt_val SPOOF_DOMAINS "Orvibo domains to redirect to $SERVER_IP (SPOOF_DOMAINS)" "${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}"
		if [ "$TAKEOVER_MODE" = "dns" ]; then
			printf 'Upstream DNS for all non-Orvibo queries (do NOT set to your router if your router forwards to this machine).\n' >&2
			prompt_val UPSTREAM_DNS "Upstream DNS servers, comma-separated (UPSTREAM_DNS)" "${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}"
		else
			UPSTREAM_DNS="${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}"
		fi
		# Preserve any existing SoftAP values in .env without prompting for them.
		AP_IFACE="${AP_IFACE:-}"
		WIFI_SPOOF_MODE="${WIFI_SPOOF_MODE:-1}"
		AP_SSID="${AP_SSID:-MixPad-OTA}"
		AP_PASSPHRASE="${AP_PASSPHRASE:-}"
		AP_CHANNEL="${AP_CHANNEL:-6}"
		ALLOWED_MACS="${ALLOWED_MACS:-}"
		UPLINK_IFACE="${UPLINK_IFACE:-}"
	fi

	printf '\nSSH key for Dropbear (must be ECDSA or RSA; Ed25519 is rejected by Dropbear 2019.78):\n' >&2
	printf '  1) Generate (or reuse) an ECDSA nistp256 key pair in keys/mixpad_ecdsa (Recommended)\n' >&2
	printf '  2) Specify an existing ECDSA/RSA private key (path + filename)\n' >&2
	default_key_choice="1"
	key_choice=""
	if [ -n "${SSH_KEY_FILE:-}" ] && [ "$SSH_KEY_FILE" != "keys/mixpad_ecdsa" ] && [ -f "$(resolve_path "$SSH_KEY_FILE")" ]; then
		default_key_choice="2"
	fi
	prompt_val key_choice "Choose SSH key option (1/2)" "$default_key_choice"
	case "$key_choice" in
		1)
			mkdir -p "$PROV_ROOT/keys"
			chmod 700 "$PROV_ROOT/keys"
			if [ -f "$PROV_ROOT/keys/mixpad_ecdsa" ]; then
				warn "keys/mixpad_ecdsa already exists — reusing it"
			else
				ssh-keygen -t ecdsa -b 256 -f "$PROV_ROOT/keys/mixpad_ecdsa" -N "" -C "mixpad-provisioner"
				chmod 600 "$PROV_ROOT/keys/mixpad_ecdsa"
			fi
			SSH_KEY_FILE="keys/mixpad_ecdsa"
			SSH_PUBKEY_FILE="keys/mixpad_ecdsa.pub"
			;;
		2)
			prompt_val SSH_KEY_FILE "Path and filename of ECDSA/RSA private key (SSH_KEY_FILE)" "${SSH_KEY_FILE:-keys/mixpad_ecdsa}"
			key_path="$(resolve_path "$SSH_KEY_FILE")"
			[ -f "$key_path" ] || die "SSH private key not found: $key_path"
			SSH_PUBKEY_FILE="${SSH_KEY_FILE}.pub"
			pub_path="$(resolve_path "$SSH_PUBKEY_FILE")"
			if [ ! -f "$pub_path" ]; then
				info "Public key $SSH_PUBKEY_FILE not found — deriving it from $SSH_KEY_FILE"
				if ! ssh-keygen -y -f "$key_path" > "$pub_path"; then
					rm -f "$pub_path"
					prompt_val SSH_PUBKEY_FILE "Could not derive public key; specify matching public key path (SSH_PUBKEY_FILE)" "$SSH_PUBKEY_FILE"
				fi
			fi
			;;
		*)
			die "invalid choice: $key_choice"
			;;
	esac
	export SSH_KEY_FILE SSH_PUBKEY_FILE
	resolve_ssh_keys

	prompt_val ROOT_PASSWORD "Device root password fallback (ROOT_PASSWORD)" "${ROOT_PASSWORD:-mixpad}"

	printf '\nTarget Wi-Fi configuration after full provisioning:\n' >&2
	printf '  1) keep  - Keep existing Wi-Fi credentials on the device (ideal for known-network impersonation)\n' >&2
	printf '  2) set   - Write specific target Wi-Fi credentials before final reboot\n' >&2
	printf '  3) clear - Provision WITHOUT Wi-Fi credentials (boots into SoftAP/BLE Improv onboarding)\n' >&2
	default_wifi_mode_choice="1"
	case "${TARGET_WIFI_MODE:-keep}" in
		set) default_wifi_mode_choice="2" ;;
		clear) default_wifi_mode_choice="3" ;;
	esac
	wifi_mode_choice=""
	prompt_val wifi_mode_choice "Choose target Wi-Fi mode (1/2/3)" "$default_wifi_mode_choice"
	case "$wifi_mode_choice" in
		1)
			TARGET_WIFI_MODE="keep"
			TARGET_WIFI_SSID=""
			TARGET_WIFI_PASSPHRASE=""
			;;
		2)
			TARGET_WIFI_MODE="set"
			prompt_val TARGET_WIFI_SSID "Target Wi-Fi SSID (TARGET_WIFI_SSID)" "${TARGET_WIFI_SSID:-$AP_SSID}"
			prompt_optional TARGET_WIFI_PASSPHRASE "Target Wi-Fi passphrase (TARGET_WIFI_PASSPHRASE, '-' for open)" "${TARGET_WIFI_PASSPHRASE:-}"
			[ -n "$TARGET_WIFI_SSID" ] || die "TARGET_WIFI_SSID cannot be empty when TARGET_WIFI_MODE=set"
			;;
		3)
			TARGET_WIFI_MODE="clear"
			TARGET_WIFI_SSID=""
			TARGET_WIFI_PASSPHRASE=""
			;;
		*)
			die "invalid choice: $wifi_mode_choice"
			;;
	esac

	printf '\nBoot splash replacement (OPTIONAL — POTENTIALLY DANGEROUS):\n' >&2
	printf '  WARNING: Replacing U-Boot and Linux kernel boot splashes writes directly to\n' >&2
	printf '  the raw /dev/block/by-name/boot partition. Although RSCE headers and SHA-256\n' >&2
	printf '  read-back are verified, a power loss mid-flash or an unexpected boot layout\n' >&2
	printf '  could brick the device (requiring Rockchip Maskrom USB recovery).\n' >&2
	default_splash_ans="N"
	[ "${REPLACE_BOOT_SPLASH:-0}" = "1" ] && default_splash_ans="Y"
	splash_ans=""
	prompt_val splash_ans "Replace U-Boot & Linux boot splashes during provisioning? (y/N)" "$default_splash_ans"
	case "$splash_ans" in
		y|Y|yes|YES|1) REPLACE_BOOT_SPLASH="1" ;;
		*) REPLACE_BOOT_SPLASH="0" ;;
	esac

	umask 077
	cat > "$ENV_FILE" <<EOF
# Generated by scripts/init.sh on $(_ts). Do not commit (.gitignore excludes .env).

# --- Takeover Mode (softap | dns | external-dns) ---
TAKEOVER_MODE=$TAKEOVER_MODE

# --- Networking & DNS ---
SERVER_IP=${SERVER_IP:-10.201.126.1}
SPOOF_DOMAINS=${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}
UPSTREAM_DNS=${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}

# --- SoftAP (used only when TAKEOVER_MODE=softap) ---
AP_IFACE=$AP_IFACE
WIFI_SPOOF_MODE=$WIFI_SPOOF_MODE
AP_SSID=$AP_SSID
AP_PASSPHRASE=$AP_PASSPHRASE
AP_CHANNEL=$AP_CHANNEL
ALLOWED_MACS=$ALLOWED_MACS
DHCP_START=${DHCP_START:-10.201.126.50}
DHCP_END=${DHCP_END:-10.201.126.150}
UPLINK_IFACE=$UPLINK_IFACE

# --- OTA API ---
PACKAGE_NAME=${PACKAGE_NAME:-HomeAI_OS_takeover_OTA.tar.gz}
OFFER_VERSION=${OFFER_VERSION:-9.9.9.999}
REMIND_TYPE=${REMIND_TYPE:-1}
API_PORT=${API_PORT:-80}

# --- SSH Credentials (used by both takeover payload and full provisioning) ---
SSH_KEY_FILE=$SSH_KEY_FILE
SSH_PUBKEY_FILE=$SSH_PUBKEY_FILE
ROOT_PASSWORD=$ROOT_PASSWORD

# --- Target Wi-Fi Credentials after Provisioning ---
TARGET_WIFI_MODE=$TARGET_WIFI_MODE
TARGET_WIFI_SSID=$TARGET_WIFI_SSID
TARGET_WIFI_PASSPHRASE=$TARGET_WIFI_PASSPHRASE

# --- Boot Splash Replacement (0 = skip [safest], 1 = flash /dev/block/by-name/boot) ---
REPLACE_BOOT_SPLASH=$REPLACE_BOOT_SPLASH
EOF
	chmod 600 "$ENV_FILE"
	info "Wrote $ENV_FILE (mode 600)"

	printf '\n=== Full Configuration Review (%s) ===\n' "$ENV_FILE" >&2
	cat "$ENV_FILE" >&2
	printf '========================================================================\n' >&2
	printf 'Review the configuration above. Re-run ./scripts/init.sh or edit .env to make changes.\n\n' >&2
fi

info "Init complete. Next step: ./scripts/build.sh"
