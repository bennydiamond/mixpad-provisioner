#!/usr/bin/env bash
# Runs the stock MixPad D1 takeover softAP/OTA stack and performs one-shot full
# provisioning with the firmware that build.sh put in firmware/.
#
# All output and failure diagnostics are written to logs/run.log (secrets are
# never logged) so the log can be shared for troubleshooting.
#
# Usage:
#   scripts/run.sh <COMMAND> [OPTIONS]
#
# Commands:
#   up [OPTIONS]               Start takeover stack (mode from TAKEOVER_MODE in .env:
#                              softap, dns, or external-dns)
#                              Options: --mode MODE, --release-wifi, --capture,
#                                       --capture-file NAME
#   down [--restore-wifi]      Stop takeover containers (optionally restore Wi-Fi)
#   status [--watch]           Show container status, detected clients/leases, and OTA logs
#                              (--watch refreshes every 5s until Ctrl-C)
#   logs [softap|dns|api]      Follow container logs
#   provision [OPTIONS]        Convert a stock-with-SSH MixPad to full OpenMixPad
#   splash [OPTIONS]           Replace U-Boot & Linux boot splashes on an already-provisioned MixPad
#   block-ota [OPTIONS]        Neutralize the stock Orvibo OTA updater on a takeover device
#                              (shadows /usr/bin/orb_start_upgrade; reversible with --revert)
#
# Provision / splash / block-ota options:
#   --device USER@HOST         Target device (e.g. root@10.201.126.83). If omitted,
#                              lists active DHCP leases / detected LAN clients.
#   --identity FILE            SSH private key (default: SSH_KEY_FILE in .env)
#   --dry-run                  Print every planned phase without touching the device
#   --yes                      Skip interactive confirmation prompt
#   --no-reboot                Stop after locking partitions read-only (do not reboot)
#   --restart                  Wipe partial provisioning state and restart from Phase 1
#                              (NEVER touches SSH keys, shadow.custom, S50dropbear, or Wi-Fi)
#   --skip-backup              Skip pre-modification partition backup (not recommended)
#   --with-splash              Enable U-Boot & Linux boot splash flash (overrides REPLACE_BOOT_SPLASH=0)
#   --skip-splash              Skip replacing U-Boot and Linux kernel boot splash bitmaps
#   --verify-only              Only run post-boot verification against --device
#   --revert                   (block-ota) Undo a previous block-ota, restoring the stock OTA updater
#   -h, --help                 Show this help message and exit
#
# Resumability & safety:
#   - Phase 1 sets up persistent SSH (S50dropbear + keys) and verifies key auth
#     before any destructive step. SSH is never disrupted by later phases.
#   - Phase 2 streams a full backup of /oem, /userdata, /orb_data, /overlay/upper,
#     and /dev/block/by-name/boot RSCE resource image to backups/<mac>-<timestamp>/
#     on this laptop before any partition is modified.
#   - Completed phases are recorded in /userdata/.provision_state so re-running
#     after an interruption resumes cleanly from the last incomplete phase.
#
# Examples:
#   ./scripts/run.sh up --release-wifi
#   ./scripts/run.sh up --release-wifi --capture
#   ./scripts/run.sh up --release-wifi --capture-file decoy-debug.pcap
#   ./scripts/run.sh status --watch
#   ./scripts/run.sh provision --device root@10.201.126.83 --dry-run
#   ./scripts/run.sh provision --device root@10.201.126.83 --yes
#   ./scripts/run.sh splash --device root@192.168.0.151 --yes
#   ./scripts/run.sh provision --device root@192.168.1.231 --verify-only
#   ./scripts/run.sh block-ota --device root@10.201.126.83
#   ./scripts/run.sh block-ota --device root@10.201.126.83 --revert
#   ./scripts/run.sh down --restore-wifi
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

[ $# -ge 1 ] || usage_error "$0" "missing command"

cmd="$1"; shift
case "$cmd" in
	-h|--help) show_help "$0"; exit 0 ;;
	up|down|status|logs|provision|splash|block-ota) ;;
	*) usage_error "$0" "unknown command: $cmd" ;;
esac

dc_all() {
	docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" --profile softap --profile dns "$@"
}

dc_mode() {
	local mode="$1"; shift
	case "$mode" in
		softap)       docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" --profile softap "$@" ;;
		dns)          docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" --profile dns "$@" ;;
		external-dns) docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" "$@" ;;
	esac
}

get_active_capture() {
	local ctr cap=""
	for ctr in takeover-softap takeover-dns; do
		cap="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$ctr" 2>/dev/null | sed -n 's/^CAPTURE_FILE=//p' || true)"
		if [ -n "$cap" ]; then
			printf '%s\n' "$cap"
			return 0
		fi
	done
}

# device_state IP MAC HOST ACKS REQUESTS: how far the device got, or nothing when it isn't a MixPad.
# ACKS (lines "IP MAC") are all the addresses given out: a stock MixPad may get another one each time
# it connects, so what it did is looked up under every address its MAC had.
device_state() {
	local ip="$1" mac="$2" host="$3" acks="$4" requests="$5" addr mine state="" out
	while read -r addr; do
		mine="$(grep -F "$addr - " <<< "$requests" | grep "^$addr - " || true)"
		if grep -q ' - package delivered' <<< "$mine"; then
			state=delivered
		elif [ "$state" != "delivered" ] && grep -Eq 'getAppUpgradeInfo\?.*source=HomeAI_OS(&| )' <<< "$mine"; then
			state=asked
		elif [ -z "$state" ] && grep -q 'getAppUpgradeInfo?.*source=HomeAI_OS_Kernel' <<< "$mine"; then
			state=kernel
		fi
	done <<< "$(awk -v mac="$mac" -v ip="$ip" 'BEGIN { print ip } $2 == mac && $1 != ip { print $1 }' <<< "$acks" | sort -u)"
	case "$state" in
		"")
			if [ "$host" = "rk3326_64" ]; then
				echo "MixPad: connected — waiting for HTTP OTA check (~1.5-2 min after joining for Update button on LCD)"
			fi ;;
		kernel)
			echo "MixPad: kernel channel checked — waiting for app channel (~30s until Update button appears on LCD)" ;;
		asked)
			echo "MixPad: update offered — Update button should now be visible on LCD (re-enter System Update if needed; ~60s after tapping Update to download)" ;;
		delivered)
			if out="$(ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
				-o ConnectTimeout=8 -i "$SSH_KEY_PATH" "root@$ip" 'echo ssh-ok' 2>&1)" && [ "$out" = ssh-ok ]; then
				echo "MixPad: package installed, SSH ready"
			else
				local err
				err="$(printf '%s' "${out##*$'\n'}" | tr -d '\r')"
				echo "MixPad: package downloaded, waiting for SSH (~60-90s after download; $err)"
			fi ;;
	esac
}

show_leases() {
	if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'takeover-softap'; then
		local leases
		leases="$(docker exec takeover-softap cat /var/lib/misc/dnsmasq.leases 2>/dev/null || true)"
		if [ -n "$leases" ]; then
			info "Active DHCP leases on takeover-softap:"
			local requests acks mac ip host state ready=""
			requests="$(docker logs takeover-api 2>&1 || true)"
			acks="$(docker logs takeover-softap 2>&1 | sed -n 's/.*DHCPACK([^)]*) \([^ ]*\) \([^ ]*\).*/\1 \2/p' | sort -u || true)"
			while read -r _ mac ip host _; do
				printf '  %-16s  MAC=%s  host=%s\n' "$ip" "$mac" "$host"
				state="$(device_state "$ip" "$mac" "$host" "$acks" "$requests")"
				[ -n "$state" ] && printf '      ==> %s\n' "$state"
				case "$state" in *"SSH ready") ready="$ready $ip" ;; esac
			done <<< "$leases"
			for ip in $ready; do
				info "Ready to convert: ./scripts/run.sh provision --device root@$ip"
			done
		else
			info "No DHCP leases yet on takeover-softap."
		fi
	elif docker ps --format '{{.Names}}' 2>/dev/null | grep -Eqx 'takeover-dns|takeover-api'; then
		local requests="" dns_logs="" domain_re="" dns_ips="" api_ips="" all_ips="" ip state ready=""
		if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'takeover-api'; then
			requests="$(docker logs takeover-api 2>&1 || true)"
			api_ips="$(printf '%s\n' "$requests" | sed -nE 's/^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) - .*/\1/p' || true)"
		fi
		if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'takeover-dns'; then
			dns_logs="$(docker logs takeover-dns 2>&1 || true)"
			domain_re="$(printf '%s' "${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}" | sed 's/\./\\./g; s/,/|/g; s/ //g')"
			dns_ips="$(printf '%s\n' "$dns_logs" | grep -E "query\[A.* ($domain_re) from " | sed -nE 's/.* from ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$/\1/p' || true)"
		fi
		all_ips="$(printf '%s\n%s\n' "$dns_ips" "$api_ips" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u || true)"
		if [ -n "$all_ips" ]; then
			info "Detected Orvibo/MixPad clients (same-Wi-Fi DNS mode):"
			while read -r ip; do
				[ -z "$ip" ] && continue
				printf '  %-16s\n' "$ip"
				state="$(device_state "$ip" "" "" "" "$requests")"
				if [ -z "$state" ]; then
					state="Orvibo device: DNS redirected — waiting for HTTP OTA check (~1.5-2 min after opening System Update)"
				fi
				printf '      ==> %s\n' "$state"
				case "$state" in *"SSH ready") ready="$ready $ip" ;; esac
			done <<< "$all_ips"
			for ip in $ready; do
				info "Ready to convert: ./scripts/run.sh provision --device root@$ip"
			done
		else
			info "No Orvibo/MixPad clients seen yet (waiting for DNS/HTTP OTA requests on ${SERVER_IP:-<SERVER_IP>})."
		fi
	fi
}

# ============================================================================
# Subcommands: up / down / status / logs
# ============================================================================
if [ "$cmd" = "up" ]; then
	mode_override=""
	release_wifi=0
	capture=0
	capture_file=""
	while [ $# -gt 0 ]; do
		case "$1" in
			--mode)
				[ $# -ge 2 ] || usage_error "$0" "--mode requires softap, dns, or external-dns"
				mode_override="$2"; shift ;;
			--release-wifi) release_wifi=1 ;;
			--capture) capture=1 ;;
			--capture-file)
				[ $# -ge 2 ] || usage_error "$0" "--capture-file requires a filename"
				capture=1
				capture_file="$2"; shift ;;
			-h|--help) show_help "$0"; exit 0 ;;
			*) usage_error "$0" "unknown option for 'up': $1" ;;
		esac
		shift
	done
	need_docker
	require_env
	mode="$(takeover_mode "${mode_override:-${TAKEOVER_MODE:-softap}}")"
	if [ "$capture" = 1 ]; then
		if [ "$mode" = "external-dns" ]; then
			warn "--capture is not supported in external-dns mode (only takeover-api runs); ignoring."
			capture=0
			capture_file=""
		elif [ -z "$capture_file" ]; then
			capture_file="${mode}-$(date -u '+%Y%m%d-%H%M%SZ').pcap"
		else
			capture_file="$(basename "$capture_file")"
			case "$capture_file" in
				*.pcap|*.pcapng) ;;
				*) capture_file="${capture_file}.pcap" ;;
			esac
		fi
	fi
	init_log run "up mode=$mode release_wifi=$release_wifi capture=$capture capture_file=$capture_file"
	pkg="$PROV_ROOT/packages/${PACKAGE_NAME:-HomeAI_OS_takeover_OTA.tar.gz}"
	[ -f "$pkg" ] || die "takeover package not found: $pkg — run ./scripts/build.sh first"
	mkdir -p "$PROV_ROOT/captures"

	if [ "$mode" = "softap" ]; then
		if [ "$release_wifi" = 1 ]; then
			if command -v nmcli >/dev/null 2>&1; then
				info "Releasing ${AP_IFACE} from NetworkManager..."
				nmcli device set "$AP_IFACE" managed no || warn "nmcli returned non-zero (try sudo nmcli device set $AP_IFACE managed no)"
			else
				warn "nmcli not found; ensure ${AP_IFACE} is unmanaged before hostapd starts"
			fi
		fi
		# Stop takeover-dns if switching from dns mode so :53 is free.
		docker rm -f takeover-dns >/dev/null 2>&1 || true
		info "Starting takeover containers (softap + api)..."
		CAPTURE_FILE="$capture_file" dc_mode softap up -d --remove-orphans
		dc_all ps
		info "Takeover stack is up (mode=softap)."
		if [ "$capture" = 1 ]; then
			info "Packet capture enabled: captures/$capture_file"
			info "Stop with './scripts/run.sh down' to flush and finalize the capture."
		fi
		info "Next: join your stock MixPad(s) to '${AP_SSID:-MixPad-OTA}' and open Settings -> System Update."
	else
		if [ "$release_wifi" = 1 ]; then
			warn "--release-wifi is only used in softap mode; leaving Wi-Fi managed by NetworkManager."
		fi
		[ -n "${SERVER_IP:-}" ] || die "SERVER_IP must be set to this machine's LAN IP in .env for TAKEOVER_MODE=$mode"
		if [ "$SERVER_IP" = "10.201.126.1" ] && ! is_local_ip "$SERVER_IP"; then
			die "SERVER_IP is still set to the SoftAP default (10.201.126.1). Set SERVER_IP in .env to this machine's LAN IP (detected: $(detect_lan_ip))."
		fi
		if ! is_local_ip "$SERVER_IP"; then
			warn "SERVER_IP=$SERVER_IP does not match any local IPv4 address on this machine."
		fi
		# Stop takeover-softap if switching from softap mode so :53 is free.
		docker rm -f takeover-softap >/dev/null 2>&1 || true
		if [ "$mode" = "dns" ]; then
			info "Starting takeover containers (dns + api) on ${SERVER_IP}..."
			CAPTURE_FILE="$capture_file" dc_mode dns up -d --remove-orphans
		else
			docker rm -f takeover-dns >/dev/null 2>&1 || true
			info "Starting takeover container (api only) for external DNS redirect -> ${SERVER_IP}..."
			dc_mode external-dns up -d --remove-orphans
		fi
		dc_all ps
		info "Takeover stack is up (mode=$mode, SERVER_IP=$SERVER_IP)."
		if [ "$capture" = 1 ]; then
			info "Packet capture enabled: captures/$capture_file"
			info "Stop with './scripts/run.sh down' to flush and finalize the capture."
		fi
		if [ "$mode" = "dns" ]; then
			warn "dns mode is UNTESTED — if the stock MixPad bypasses DHCP-offered DNS or fails to reach $SERVER_IP, use TAKEOVER_MODE=softap instead."
			info "Next steps (same-Wi-Fi DNS spoofer mode [UNTESTED]):"
			info "  1. Ensure your host firewall is not blocking incoming TCP ${API_PORT:-80} or UDP/TCP 53"
			info "     (e.g. 'sudo ufw status'; if active, allow port ${API_PORT:-80}/tcp and 53 from your LAN)."
			info "  2. Point your router's DHCP DNS server (or per-device DNS for the MixPad) to: $SERVER_IP"
			info "     (All non-Orvibo queries are forwarded to UPSTREAM_DNS=${UPSTREAM_DNS:-9.9.9.9,1.1.1.1}.)"
			info "  3. Verify DNS overrides (each must return ONLY $SERVER_IP):"
			info "       for d in lgs.orvibo.com homemate.orvibo.com download.orvibo.com; do dig @$SERVER_IP \$d A +short; done"
			info "  4. Power-cycle/reconnect the MixPad if it has a cached DHCP lease, then open Settings -> System Update."
		else
			info "Next steps (same-Wi-Fi external DNS mode):"
			info "  1. Ensure your host firewall is not blocking incoming TCP ${API_PORT:-80}"
			info "     (e.g. 'sudo ufw status'; if active, allow port ${API_PORT:-80}/tcp from your LAN)."
			info "  2. Add DNS A-record overrides on your router / Pi-hole / AdGuard Home:"
			for d in $(printf '%s' "${SPOOF_DOMAINS:-lgs.orvibo.com,homemate.orvibo.com,download.orvibo.com}" | tr ',' ' '); do
				[ -n "$d" ] && info "       $d -> $SERVER_IP"
			done
			info "  3. Verify each override against your DNS server (must return ONLY $SERVER_IP, no second real IP):"
			info "       for d in lgs.orvibo.com homemate.orvibo.com download.orvibo.com; do dig @<DNS_IP> \$d A +short; done"
			info "     (If a real Orvibo IP also appears, flush/restart your DNS resolver — e.g. Pi-hole: Restart DNS resolver.)"
			info "  4. Open Settings -> System Update on the MixPad (reboot it once if it cached the old IP)."
		fi
		info "  (Assumes stock Orvibo firmware respects DHCP-offered DNS and does not bypass it.)"
	fi
	info "Timing (be patient — the device hits lgs.orvibo.com HTTPS timeouts before falling back to HTTP):"
	info "  - Update button appears on LCD: ~1.5-2 min"
	info "  - Package downloads after tapping Update: ~60s"
	info "  - SSH opens after package download: ~60-90s"
	info "Monitor live with: ./scripts/run.sh status --watch"
	exit 0
fi

if [ "$cmd" = "down" ]; then
	restore_wifi=0
	while [ $# -gt 0 ]; do
		case "$1" in
			--restore-wifi) restore_wifi=1 ;;
			-h|--help) show_help "$0"; exit 0 ;;
			*) usage_error "$0" "unknown option for 'down': $1" ;;
		esac
		shift
	done
	need_docker
	require_env
	mode="$(takeover_mode)"
	init_log run "down mode=$mode"
	active_capture="$(get_active_capture || true)"
	info "Stopping takeover containers..."
	dc_all down --remove-orphans
	if [ -n "$active_capture" ] && [ -f "$PROV_ROOT/captures/$active_capture" ]; then
		cap_size="$(wc -c < "$PROV_ROOT/captures/$active_capture")"
		info "Saved packet capture: captures/$active_capture ($cap_size bytes)"
	fi
	if [ "$restore_wifi" = 1 ] && command -v nmcli >/dev/null 2>&1; then
		if [ -n "${AP_IFACE:-}" ]; then
			info "Restoring ${AP_IFACE} to NetworkManager..."
			nmcli device set "$AP_IFACE" managed yes || warn "nmcli returned non-zero"
		else
			warn "--restore-wifi requested but AP_IFACE is empty in .env"
		fi
	fi
	if [ "$mode" = "softap" ]; then
		info "Takeover stack stopped. Remember to unblock device MAC(s) on your main Wi-Fi AP."
	else
		info "Takeover stack stopped. Remember to revert your router/DHCP DNS setting or DNS overrides."
	fi
	exit 0
fi

if [ "$cmd" = "status" ]; then
	watch_mode=0
	while [ $# -gt 0 ]; do
		case "$1" in
			--watch|-w) watch_mode=1 ;;
			-h|--help) show_help "$0"; exit 0 ;;
			*) usage_error "$0" "unknown option for 'status': $1" ;;
		esac
		shift
	done
	need_docker
	require_env
	resolve_ssh_keys

	print_status() {
		dc_all ps
		active_capture="$(get_active_capture || true)"
		if [ -n "$active_capture" ]; then
			if [ -f "$PROV_ROOT/captures/$active_capture" ]; then
				cap_size="$(wc -c < "$PROV_ROOT/captures/$active_capture")"
				info "Active packet capture: captures/$active_capture ($cap_size bytes)"
			else
				info "Active packet capture: captures/$active_capture (waiting for packets)"
			fi
		fi
		echo
		show_leases
		echo
		if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'takeover-api'; then
			info "Recent takeover-api requests:"
			docker logs --tail 15 takeover-api 2>&1 || true
		fi
	}

	if [ "$watch_mode" = 1 ]; then
		while true; do
			printf '\033[H\033[2J'
			printf '=== MixPad Provisioner Status (%s) — refreshing every 5s (Ctrl-C to stop) ===\n\n' "$(_ts)"
			print_status
			sleep 5
		done
	else
		print_status
	fi
	exit 0
fi

if [ "$cmd" = "logs" ]; then
	svc=""
	while [ $# -gt 0 ]; do
		case "$1" in
			softap|dns|api) svc="$1" ;;
			-h|--help) show_help "$0"; exit 0 ;;
			*) usage_error "$0" "unknown argument for 'logs': $1" ;;
		esac
		shift
	done
	need_docker
	require_env
	if [ -n "$svc" ]; then
		exec docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" --profile softap --profile dns logs -f "$svc"
	else
		exec docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" --profile softap --profile dns logs -f
	fi
fi

# ============================================================================
# Subcommands: provision / splash / block-ota
# ============================================================================
device=""
identity_override=""
dry_run=0
assume_yes=0
no_reboot=0
restart_mode=0
skip_backup=0
with_splash=0
skip_splash=0
verify_only=0
revert=0

while [ $# -gt 0 ]; do
	case "$1" in
		--device)
			[ $# -ge 2 ] || usage_error "$0" "--device requires USER@HOST"
			device="$2"; shift ;;
		--identity)
			[ $# -ge 2 ] || usage_error "$0" "--identity requires a file path"
			identity_override="$2"; shift ;;
		--dry-run) dry_run=1 ;;
		--yes) assume_yes=1 ;;
		--no-reboot) no_reboot=1 ;;
		--restart) restart_mode=1 ;;
		--skip-backup) skip_backup=1 ;;
		--with-splash) with_splash=1 ;;
		--skip-splash) skip_splash=1 ;;
		--verify-only) verify_only=1 ;;
		--revert) revert=1 ;;
		-h|--help) show_help "$0"; exit 0 ;;
		*) usage_error "$0" "unknown option for '$cmd': $1" ;;
	esac
	shift
done

if [ -z "$device" ]; then
	warn "No --device specified."
	require_env
	resolve_ssh_keys
	show_leases
	usage_error "$0" "specify --device root@<IP> (e.g. ./scripts/run.sh provision --device root@10.201.126.83)"
fi

require_env
if [ -n "$identity_override" ]; then
	export SSH_KEY_FILE="$identity_override"
	export SSH_PUBKEY_FILE="${identity_override}.pub"
fi
resolve_ssh_keys

init_log run "$cmd --device $device dry_run=$dry_run no_reboot=$no_reboot restart=$restart_mode skip_splash=$skip_splash verify_only=$verify_only revert=$revert"

SSH_OPTS=(-o "ForwardX11=no" -o "BatchMode=yes" -o "StrictHostKeyChecking=no" -o "UserKnownHostsFile=/dev/null" -o "LogLevel=ERROR" -o "ConnectTimeout=8" -i "$SSH_KEY_PATH")
STATE_FILE="/userdata/.provision_state"

d_ssh() {
	# shellcheck disable=SC2029
	ssh "${SSH_OPTS[@]}" "$device" "$@"
}

d_copy() {
	local src="$1" dst="$2" mode="$3"
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] copy $src -> $device:$dst (mode $mode)"
		return 0
	fi
	d_ssh "cat > '${dst}.provtmp' && chmod '$mode' '${dst}.provtmp' && mv '${dst}.provtmp' '$dst'" < "$src"
}

dump_device_diagnostics() {
	warn "=== Capturing diagnostic bundle to $PROV_LOG_FILE ==="
	d_ssh '
		echo "--- .provision_state ---"; cat /userdata/.provision_state 2>&1 || true
		echo "--- df -h ---"; df -h /oem /userdata /orb_data /overlay 2>&1 || true
		echo "--- mount ---"; mount 2>&1 || true
		echo "--- ps ---"; ps 2>&1 || true
		echo "--- /var/log/messages (tail 40) ---"; tail -n 40 /var/log/messages 2>&1 || true
	' 2>&1 || warn "Could not reach $device over SSH for diagnostics"
	if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'takeover-api'; then
		echo "--- takeover-api logs (tail 20) ---"
		docker logs --tail 20 takeover-api 2>&1 || true
	fi
	warn "Provisioning failed. Share $PROV_LOG_FILE when reporting an issue."
	warn "To resume cleanly: ./scripts/run.sh provision --device $device"
	warn "To wipe partial state and restart (preserving SSH): ./scripts/run.sh provision --device $device --restart"
}

on_err() {
	local rc=$?
	trap - ERR
	warn "Command failed (exit $rc) during provisioning."
	[ "$dry_run" = 0 ] && dump_device_diagnostics
	exit "$rc"
}
trap on_err ERR

verify_post_boot() {
	info "[Phase 9/9] Running post-boot verification on $device..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] would verify mixpad_updater verify-installed, syslogd, S50dropbear, :8080/healthz, mixpad_gui, df -h"
		return 0
	fi
	d_ssh '/orb_data/recovery/mixpad_updater verify-installed'
	d_ssh 'sh -s' <<'REMOTE'
		echo "--- Hostname & uptime ---"
		hostname; uptime
		echo "--- Disk usage ---"
		df -h /oem /userdata /orb_data /overlay
		echo "--- Memory ---"
		free -m
		echo "--- Bluetooth (expected DOWN in station mode) ---"
		hciconfig hci0 2>&1 || true
		echo "--- Key processes ---"
		ps | grep -E "syslogd|dropbear|S50dropbear|mixpad_" | grep -v grep || true
		syslog_cnt="$(pidof syslogd | wc -w)"
		echo "syslogd count: $syslog_cnt"
		[ "$syslog_cnt" -eq 1 ] || echo "WARN: expected 1 syslogd process, found $syslog_cnt"
		echo "--- /healthz ---"
		if command -v curl >/dev/null 2>&1; then
			curl -sf http://127.0.0.1:8080/healthz && echo " (OK)" || echo "WARN: /healthz not responding yet"
		fi
REMOTE
	info "Post-boot verification complete."
}

replace_boot_splash() {
	local uboot_bmp="$FW_DIR/assets/screens/logo.bmp"
	local kernel_bmp="$FW_DIR/assets/screens/logo_kernel.bmp"
	local repacker="$PROV_ROOT/scripts/repack-splash.py"
	[ -f "$uboot_bmp" ]  || die "missing U-Boot splash bitmap: $uboot_bmp"
	[ -f "$kernel_bmp" ] || die "missing Linux kernel splash bitmap: $kernel_bmp"
	[ -f "$repacker" ]   || die "missing splash repacker: $repacker"
	need_cmd python3

	if [ "$dry_run" = 1 ]; then
		info "[dry-run] verify RSCE magic at /dev/block/by-name/boot offset 3219, repack rk-kernel.dtb + logo.bmp + logo_kernel.bmp (112640 B), flash with conv=notrunc,fsync, and read-back SHA-256 verify"
		return 0
	fi

	local tmpdir
	tmpdir="$(mktemp -d)"
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	local magic
	magic="$(d_ssh 'dd if=/dev/block/by-name/boot bs=2048 skip=3219 count=1 2>/dev/null | head -c 4')"
	[ "$magic" = "RSCE" ] || die "expected RSCE magic at /dev/block/by-name/boot sector 3219, got '$magic' — aborting splash flash"

	info "  Extracting device's RSCE resource image (preserving its own rk-kernel.dtb)..."
	d_ssh 'dd if=/dev/block/by-name/boot bs=2048 skip=3219 count=55 2>/dev/null' > "$tmpdir/orig_resource.img"
	[ "$(wc -c < "$tmpdir/orig_resource.img")" -eq 112640 ] || die "unexpected orig_resource.img size"

	# Save a backup copy if standalone 'splash' command was called.
	if [ "$cmd" = "splash" ]; then
		local dev_mac bkp_dir
		dev_mac="$(d_ssh 'cat /sys/class/net/wlan0/address 2>/dev/null || echo unknown' | tr -d ':\r\n')"
		bkp_dir="$PROV_ROOT/backups/${dev_mac}-splash-$(date -u '+%Y%m%d-%H%M%S')"
		mkdir -p "$bkp_dir"
		cp "$tmpdir/orig_resource.img" "$bkp_dir/boot_resource.img"
		info "  Saved original boot_resource.img to $bkp_dir/boot_resource.img"
	fi

	python3 "$repacker" "$tmpdir/orig_resource.img" "$uboot_bmp" "$kernel_bmp" "$tmpdir/new_resource.img"
	local expected_sha
	expected_sha="$(sha256sum "$tmpdir/new_resource.img" | awk '{print $1}')"

	info "  Flashing repacked RSCE image to /dev/block/by-name/boot (seek=3219, conv=notrunc,fsync)..."
	d_ssh 'dd of=/dev/block/by-name/boot bs=2048 seek=3219 conv=notrunc,fsync 2>/dev/null && sync' < "$tmpdir/new_resource.img"

	info "  Reading back /dev/block/by-name/boot to verify SHA-256..."
	local actual_sha
	actual_sha="$(d_ssh 'dd if=/dev/block/by-name/boot bs=2048 skip=3219 count=55 2>/dev/null' | sha256sum | awk '{print $1}')"
	[ "$actual_sha" = "$expected_sha" ] || die "boot splash read-back SHA-256 mismatch (expected $expected_sha, got $actual_sha)"
	info "  Boot splash verified (U-Boot logo.bmp + Linux logo_kernel.bmp, sha256=${actual_sha:0:16}...)."
}

# ============================================================================
# block-ota: neutralize (or restore) the stock Orvibo OTA updater
#
# Both OTA channels (app `do_upgrade_oem` and kernel `do_upgrade_kernel` ->
# `updateEngine`) are reached only through the on-device shell script
# /usr/bin/orb_start_upgrade, and both callers (system_manager and the
# S98_lunch_init boot re-run) invoke it by that absolute path. It lives on the
# read-only rootfs, so we shadow it with a bind-mount over a no-op in writable
# /oem, re-applied each boot from the takeover's S50dropbear (a new S??* name
# would not run before /overlay mounts). DNS is left
# alone so the stock cloud experience keeps working.
# ============================================================================
if [ "$cmd" = "block-ota" ]; then
	# Short failure summary instead of provision's full diagnostic dump: block-ota's
	# two phases are short and reversible, so a pointer to the log plus the next command
	# to run is enough (unlike provision, there's no .provision_state phase to report).
	on_err_block_ota() {
		local rc=$?
		trap - ERR
		warn "block-ota failed (exit $rc) on $device."
		if [ "$revert" = 1 ]; then
			warn "The revert may be only partially applied. Re-run to retry:"
			warn "  ./scripts/run.sh block-ota --device $device --revert"
		else
			warn "The block may be only partially applied. Re-run to retry, or undo with:"
			warn "  ./scripts/run.sh block-ota --device $device --revert"
		fi
		warn "Full log: $PROV_LOG_FILE"
		exit "$rc"
	}
	trap on_err_block_ota ERR

	if [ "$revert" = 1 ]; then
		info "Reverting stock-OTA block on $device (restoring the Orvibo updater)..."
		if [ "$dry_run" = 1 ]; then
			info "[dry-run] umount /usr/bin/orb_start_upgrade, strip the mixpad-block-ota hook from /etc/init.d/S50dropbear, and remove /oem/no_ota.sh (auto_upgrade is left at 0)"
			exit 0
		fi
		d_ssh 'sh -s' <<'REMOTE'
		set -e
		ORB=/usr/bin/orb_start_upgrade
		S50=/etc/init.d/S50dropbear

		mount -o remount,rw /oem 2>/dev/null || true
		mount -o remount,rw /overlay 2>/dev/null || true

		# Drop the live shadow (loop in case it was ever stacked).
		# Note: BusyBox `mountpoint -q` fails on regular-file bind mounts (ENOTDIR),
		# so check /proc/mounts instead.
		n=0
		while grep -q " $ORB " /proc/mounts 2>/dev/null; do
			umount "$ORB" 2>/dev/null || break
			n=$((n + 1)); [ "$n" -ge 10 ] && break
		done

		# Remove the boot hook from S50dropbear.
		if [ -f "$S50" ] && grep -q mixpad-block-ota "$S50"; then
			awk '/# >>> mixpad-block-ota >>>/{skip=1} skip!=1{print} /# <<< mixpad-block-ota <<</{skip=0}' "$S50" > /tmp/S50.unblock
			cat /tmp/S50.unblock > "$S50"; chmod 755 "$S50"; rm -f /tmp/S50.unblock
			echo "removed boot hook from S50dropbear"
		fi

		# auto_upgrade is intentionally left at 0 (not restored).
		rm -f /oem/no_ota.sh 2>/dev/null || true
		sync
		mount -o remount,ro /overlay 2>/dev/null || true
		mount -o remount,ro /oem 2>/dev/null || true

		if grep -q " $ORB " /proc/mounts 2>/dev/null; then
			echo "note: live shadow still held (a process is using it); it is gone after the next reboot now that the hook is removed."
		else
			echo "OK: stock OTA updater restored."
		fi
REMOTE
		info "block-ota reverted on $device."
		exit 0
	fi

	if [ "$dry_run" = 0 ] && [ "$assume_yes" = 0 ]; then
		printf '\nThis neutralizes the stock Orvibo OTA updater on %s by shadowing\n' "$device" >&2
		printf '/usr/bin/orb_start_upgrade with a no-op, hooking the bind-mount into the\n' >&2
		printf 'takeover S50dropbear so it re-applies every boot, and setting auto_upgrade=0.\n' >&2
		printf 'The rest of the stock experience is left intact (DNS is untouched).\n' >&2
		printf 'Reversible with --revert. Continue? [y/N]: ' >&2
		IFS= read -r ans || true
		case "$ans" in
			y|Y|yes|YES) ;;
			*) info "Aborted by user."; exit 0 ;;
		esac
	fi

	info "Blocking stock OTA on $device..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] install /oem/no_ota.sh, set auto_upgrade=0 in blackboard.ini, hook the bind-mount into /etc/init.d/S50dropbear, clear any staged package, and bind-mount /oem/no_ota.sh over /usr/bin/orb_start_upgrade"
		exit 0
	fi

	# Preflight + make /oem and /overlay writable for this run.
	d_ssh '[ -e /usr/bin/orb_start_upgrade ] || { echo "no stock /usr/bin/orb_start_upgrade found (device already fully provisioned?) — nothing to block" >&2; exit 1; }
		mount -o remount,rw /oem && mount -o remount,rw /overlay'

	# Install the shadow (a real file in writable /oem that the bind-mount points at).
	noota_tmp="$(mktemp)"
	cat > "$noota_tmp" <<'NOOTA'
#!/bin/sh
# Shadow for /usr/bin/orb_start_upgrade, installed by mixpad-provisioner
# `run.sh block-ota` and bind-mounted over the stock updater entry point so no
# Orvibo OTA (app or kernel channel) is ever unpacked or applied. It reports
# success and clears any staged package so system_manager and S98_lunch_init do
# not reboot to retry. Undo with `run.sh block-ota --revert`.
rm -f /oem/upgrade.mark /userdata/upgrade_failed_mark \
      /userdata/app_oem_update.bin /data/system_update.zip 2>/dev/null
echo "[block-ota] refused stock OTA invocation: $*" >> /userdata/takeover.log 2>/dev/null
exit 0
NOOTA
	d_copy "$noota_tmp" "/oem/no_ota.sh" "0755"
	rm -f "$noota_tmp"

	d_ssh 'sh -s' <<'REMOTE'
		set -e
		ORB=/usr/bin/orb_start_upgrade
		S50=/etc/init.d/S50dropbear
		BB=/userdata/config/blackboard.ini

		# auto_upgrade=0 (best effort; the shadow is the real guarantee — system_manager
		# may rewrite blackboard.ini). Not restored by --revert.
		if [ -f "$BB" ]; then
			if grep -q auto_upgrade "$BB"; then
				sed 's/\(auto_upgrade[[:space:]]*=[[:space:]]*\)[0-9][0-9]*/\10/' "$BB" > /tmp/bb.blockota && cat /tmp/bb.blockota > "$BB" && rm -f /tmp/bb.blockota
				echo "auto_upgrade set to 0"
			else
				case "$(cat "$BB")" in
					*=*) printf 'auto_upgrade=0\n' >> "$BB"; echo "appended auto_upgrade=0" ;;
					*) echo "WARN: blackboard.ini format unrecognized; left auto_upgrade unchanged" >&2 ;;
				esac
			fi
		else
			echo "note: $BB absent; skipping auto_upgrade (the shadow still disables OTA)"
		fi

		# Persist the shadow: hook the bind-mount into the takeover S50dropbear, which rcS
		# runs every boot. A brand-new S??* name would not run (glob expanded before /overlay
		# mounts), so we extend the existing overlaid script.
		# Refresh any existing hook block so upgrades/fixes take effect on re-run.
		if [ -f "$S50" ]; then
			awk '/# >>> mixpad-block-ota >>>/{skip=1} skip!=1{print} /# <<< mixpad-block-ota <<</{skip=0}' "$S50" > /tmp/S50.clean
			awk '
				!ins && /start\|""\)/ {
					print
					print "    # >>> mixpad-block-ota >>> (run.sh block-ota)"
					print "    [ -x /oem/no_ota.sh ] && { grep -q \" /usr/bin/orb_start_upgrade \" /proc/mounts 2>/dev/null || mount --bind /oem/no_ota.sh /usr/bin/orb_start_upgrade 2>/dev/null; }"
					print "    # <<< mixpad-block-ota <<<"
					ins = 1; next
				}
				{ print }
			' /tmp/S50.clean > /tmp/S50.blockota
			rm -f /tmp/S50.clean
			if grep -q mixpad-block-ota /tmp/S50.blockota; then
				cat /tmp/S50.blockota > "$S50"; chmod 755 "$S50"
				echo "installed boot hook into S50dropbear"
			else
				echo "WARN: no insertion anchor in S50dropbear; boot persistence NOT installed (live shadow still active)" >&2
			fi
			rm -f /tmp/S50.blockota
		else
			echo "WARN: $S50 absent; cannot persist across reboot (is this a takeover device?)" >&2
		fi

		# Apply now: drop any staged package, then bind-mount the shadow live.
		rm -f /oem/upgrade.mark /userdata/upgrade_failed_mark 2>/dev/null || true
		grep -q " $ORB " /proc/mounts 2>/dev/null || mount --bind /oem/no_ota.sh "$ORB"
		sync
		mount -o remount,ro /overlay 2>/dev/null || true
		mount -o remount,ro /oem 2>/dev/null || true

		if grep -q " $ORB " /proc/mounts 2>/dev/null; then
			echo "OK: $ORB is shadowed; stock OTA is neutralized."
		else
			echo "ERROR: bind-mount verification failed" >&2; exit 1
		fi
REMOTE
	info "Stock OTA neutralized on $device — the updater now does nothing and the shadow survives reboots."
	info "Undo with: ./scripts/run.sh block-ota --device $device --revert"
	exit 0
fi

if [ "$cmd" = "splash" ]; then
	if [ "$dry_run" = 0 ] && [ "$assume_yes" = 0 ]; then
		printf '\nWARNING: This writes directly to /dev/block/by-name/boot on %s to replace\n' "$device" >&2
		printf 'the U-Boot and Linux kernel boot splashes. A power loss mid-flash or unexpected\n' >&2
		printf 'boot layout could brick the device (requiring Rockchip Maskrom USB recovery).\n' >&2
		printf 'Continue? [y/N]: ' >&2
		IFS= read -r ans || true
		case "$ans" in
			y|Y|yes|YES) ;;
			*) info "Aborted by user."; exit 0 ;;
		esac
	fi
	replace_boot_splash
	info "Done. Reboot $device to see the new U-Boot and Linux boot splash screens."
	exit 0
fi

if [ "$verify_only" = 1 ]; then
	verify_post_boot
	exit 0
fi

# --- Preflight: local artifacts ----------------------------------------------
FULL_PKG="$FW_DIR/build/update/full/mixpad-update.tar.gz"
SERVICES_DIR="$FW_DIR/services"
CHIME_WAV="$FW_DIR/assets/sounds/provisioning_success.wav"
BOOTSTRAP_SH="$FW_DIR/deploy/bootstrap.sh"

for req in \
	"$FULL_PKG" \
	"$BOOTSTRAP_SH" \
	"$CHIME_WAV" \
	"$FW_DIR/src/recovery/mixpad_updater" \
	"$FW_DIR/src/recovery/mixpad_recovery_web" \
	"$FW_DIR/src/recovery/mixpad_recovery_lcd" \
	"$SERVICES_DIR/S01logging" \
	"$SERVICES_DIR/S50dropbear" \
	"$SERVICES_DIR/S98_lunch_init" \
	"$SERVICES_DIR/proc_limits.sh" \
	"$SERVICES_DIR/btn_listener.sh" \
	"$SERVICES_DIR/power-key.sh" \
	"$SERVICES_DIR/thermal_supervisor.sh" \
	"$SERVICES_DIR/apply_network.sh" \
	"$SERVICES_DIR/pw_recovery.sh" \
	"$SERVICES_DIR/dbus/org.mixpad.conf"
do
	[ -f "$req" ] || die "missing required artifact: $req — run ./scripts/build.sh first"
done
# Firmware before the telnet removal has an S50dropbear that opens a root shell on port 23.
if grep -q 'sbin/inetd' "$SERVICES_DIR/S50dropbear"; then
	die "$SERVICES_DIR/S50dropbear opens telnet: run ./scripts/build.sh for a newer firmware"
fi

info "Firmware to install: $(cat "$FW_DIR/VERSION" 2>/dev/null || echo unknown)"
info "Preflight: checking SSH access and mounts on $device..."
d_ssh 'sh -s' <<'REMOTE'
	for m in /oem /overlay /userdata /orb_data; do
		awk -v mp="$m" '$2 == mp { found=1 } END { exit !found }' /proc/mounts || { echo "missing mount: $m" >&2; exit 1; }
	done
	df -h /oem /userdata /orb_data /overlay
REMOTE

# --- Confirmation prompt -----------------------------------------------------
if [ "$dry_run" = 0 ] && [ "$assume_yes" = 0 ]; then
	printf '\nWARNING: This will permanently remove stock Orvibo firmware from %s\n' "$device" >&2
	printf 'and install the full OpenMixPad stack. Persistent SSH access is set up and verified first, and preserved throughout.\n' >&2
	printf 'Continue? [y/N]: ' >&2
	IFS= read -r ans || true
	case "$ans" in
		y|Y|yes|YES) ;;
		*) info "Aborted by user."; exit 0 ;;
	esac
fi

# --- Optional safe --restart (wipes partial provisioning state, NEVER SSH) ---
if [ "$restart_mode" = 1 ]; then
	info "Safe restart requested: wiping partial provisioning state (preserving SSH & Wi-Fi)..."
	if [ "$dry_run" = 0 ]; then
		d_ssh '
			mount -o remount,rw /oem 2>/dev/null || true
			rm -f /userdata/.provision_state /tmp/mixpad-provision-*.tar.gz /userdata/update-manifest.json /orb_data/.update_in_progress
			rm -rf /userdata/flutter_gui /orb_data/recovery
			sync
		'
	fi
fi

# Read existing state for resumability.
current_state=""
if [ "$dry_run" = 0 ]; then
	current_state="$(d_ssh "cat '$STATE_FILE' 2>/dev/null || true")"
	if [ -n "$current_state" ]; then
		info "Detected previous provisioning state — resuming cleanly from last incomplete phase."
	fi
fi

phase_done() {
	printf '%s\n' "$current_state" | grep -qx "$1"
}

mark_phase() {
	if [ "$dry_run" = 0 ]; then
		d_ssh "printf '%s\n' '$1' >> '$STATE_FILE' && sync"
		current_state="$(printf '%s\n%s\n' "$current_state" "$1")"
	fi
}

# ============================================================================
# Phase 1/9: Lock in persistent SSH (S50dropbear, keys, shadow, S01logging)
# ============================================================================
if phase_done "phase_1_ssh"; then
	info "[Phase 1/9] Persistent SSH & S01logging already set up (skipping)."
else
	info "[Phase 1/9] Setting up persistent SSH (S50dropbear), keys, shadow.custom, and S01logging..."
	pubkey_str="$(tr -d '\r\n' < "$SSH_PUBKEY_PATH")"
	shadow_line="$(make_shadow_line "${ROOT_PASSWORD:-mixpad}")"
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] remount /oem + /overlay rw, undo any prior block-ota (unmount orb_start_upgrade shadow, rm /oem/no_ota.sh), write /oem/{dropbear,ssh_keys/authorized_keys,shadow.custom}, install S01logging + S50dropbear, restart S50dropbear, verify key auth"
	else
		d_ssh "mount -o remount,rw /oem && mount -o remount,rw /overlay"
		# Undo any prior `block-ota`: conversion removes stock OTA entirely, so the shadow
		# is moot. The new S50dropbear below replaces the takeover boot hook and Phase 4
		# drops blackboard.ini; here we only clear the live bind-mount and its backing file.
		d_ssh 'while grep -q " /usr/bin/orb_start_upgrade " /proc/mounts 2>/dev/null; do umount /usr/bin/orb_start_upgrade 2>/dev/null || break; done; rm -f /oem/no_ota.sh'
		# Host keys (generate if absent), authorized_keys, shadow.custom
		d_ssh '
			mkdir -p /oem/dropbear /oem/ssh_keys
			chmod 700 /oem/dropbear /oem/ssh_keys
			[ -f /oem/dropbear/dropbear_rsa_host_key ] || dropbearkey -t rsa -f /oem/dropbear/dropbear_rsa_host_key >/dev/null
			[ -f /oem/dropbear/dropbear_ecdsa_host_key ] || dropbearkey -t ecdsa -f /oem/dropbear/dropbear_ecdsa_host_key >/dev/null
		'
		printf '%s\n' "$pubkey_str" | d_ssh 'cat > /oem/ssh_keys/authorized_keys && chmod 600 /oem/ssh_keys/authorized_keys'
		printf '%s\n' "$shadow_line" | d_ssh 'cat > /oem/shadow.custom && chmod 600 /oem/shadow.custom'

		d_copy "$SERVICES_DIR/S01logging" "/etc/init.d/S01logging" "0755"
		d_copy "$SERVICES_DIR/S50dropbear" "/etc/init.d/S50dropbear" "0755"

		# Commit overlay immediately and activate Tier-0 S50dropbear (SSH + 5s WDT).
		# Pre-create /var/run/dropbear (on tmpfs /run) before remounting /overlay ro, and run
		# restart detached because S50dropbear calls `killall -9 dropbear`.
		d_ssh 'mkdir -p /var/run/dropbear && sync && mount -o remount,ro /overlay && (sleep 1; /etc/init.d/S50dropbear restart) </dev/null >/dev/null 2>&1 &' || true
		sleep 5
		# Verify SSH key auth still works before touching anything else!
		d_ssh 'id >/dev/null && pidof dropbear >/dev/null'
		info "Verified: persistent SSH (S50dropbear) is active and accepting key auth."
	fi
	mark_phase "phase_1_ssh"
fi

# Live progress helpers: write in-place status to /dev/tty (if available) so
# long transfers never look stalled and logs/run.log stays free of \r noise.
watch_file_progress() {
	local pid="$1" file="$2" label="$3"
	local start now elapsed sz
	start="$(date +%s)"
	if [ -w /dev/tty ]; then
		while kill -0 "$pid" 2>/dev/null; do
			now="$(date +%s)"
			elapsed=$((now - start))
			sz="$(du -h "$file" 2>/dev/null | awk '{print $1}')"
			printf '\r  ... %s: %s written (%ds)   ' "$label" "${sz:-0}" "$elapsed" > /dev/tty 2>/dev/null || true
			sleep 1
		done
		printf '\r\033[K' > /dev/tty 2>/dev/null || true
	fi
	wait "$pid"
}

watch_elapsed() {
	local pid="$1" label="$2"
	local start now elapsed
	start="$(date +%s)"
	if [ -w /dev/tty ]; then
		while kill -0 "$pid" 2>/dev/null; do
			now="$(date +%s)"
			elapsed=$((now - start))
			printf '\r  ... %s (%ds elapsed)   ' "$label" "$elapsed" > /dev/tty 2>/dev/null || true
			sleep 1
		done
		printf '\r\033[K' > /dev/tty 2>/dev/null || true
	fi
	wait "$pid"
}

stream_with_progress() {
	local src="$1" label="$2"
	if command -v python3 >/dev/null 2>&1; then
		python3 - "$src" "$label" <<'PY'
import os, sys, time
src, label = sys.argv[1], sys.argv[2]
total = os.path.getsize(src)
sent = 0
t0 = time.monotonic()
last = 0.0
tty = None
try:
    tty = open('/dev/tty', 'w')
except OSError:
    tty = None
out = sys.stdout.buffer
with open(src, 'rb') as fh:
    while True:
        chunk = fh.read(65536)
        if not chunk:
            break
        out.write(chunk)
        sent += len(chunk)
        now = time.monotonic()
        if tty and (now - last >= 0.5 or sent == total):
            pct = (sent * 100.0 / total) if total else 100.0
            tty.write(f"\r  ... {label}: {sent/1048576:.1f} / {total/1048576:.1f} MB ({pct:.0f}%, {int(now-t0)}s)   ")
            tty.flush()
            last = now
out.flush()
if tty:
    tty.write("\r\033[K")
    tty.flush()
    tty.close()
PY
	else
		cat "$src"
	fi
}

# ============================================================================
# Phase 2/9: Full pre-modification backup (/oem, /userdata, /orb_data, /overlay)
# ============================================================================
if [ "$skip_backup" = 1 ]; then
	warn "[Phase 2/9] Skipping pre-modification backup (--skip-backup)."
elif phase_done "phase_2_backup"; then
	info "[Phase 2/9] Pre-modification backup already completed (skipping)."
else
	info "[Phase 2/9] Backing up /oem, /userdata, /orb_data, and /overlay/upper to host (this takes ~1-2 min)..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] stream tar.gz backups of /oem, /userdata, /orb_data, /overlay/upper into backups/<mac>-<timestamp>/"
	else
		dev_mac="$(d_ssh 'cat /sys/class/net/wlan0/address 2>/dev/null || echo unknown' | tr -d ':\r\n')"
		bkp_dir="$PROV_ROOT/backups/${dev_mac}-$(date -u '+%Y%m%d-%H%M%S')"
		mkdir -p "$bkp_dir"
		info "Backup directory: $bkp_dir"
		for pair in "oem:/oem" "userdata:/userdata" "orb_data:/orb_data" "overlay_upper:/overlay/upper"; do
			name="${pair%%:*}"
			rpath="${pair#*:}"
			info "  Backing up $rpath -> ${name}.tar.gz ..."
			# BusyBox tar may exit 1 if a stock log file changes while reading; check archive integrity afterwards.
			d_ssh "tar -C / -czf - '${rpath#/}' 2>/dev/null || true" > "$bkp_dir/${name}.tar.gz" &
			watch_file_progress "$!" "$bkp_dir/${name}.tar.gz" "Backing up $rpath"
			gzip -t "$bkp_dir/${name}.tar.gz" || die "backup archive verification failed for $bkp_dir/${name}.tar.gz"
			sz="$(du -h "$bkp_dir/${name}.tar.gz" | awk '{print $1}')"
			info "  Saved ${name}.tar.gz ($sz)"
		done
		info "  Backing up /dev/block/by-name/boot RSCE resource image -> boot_resource.img ..."
		d_ssh 'dd if=/dev/block/by-name/boot bs=2048 skip=3219 count=55 2>/dev/null' > "$bkp_dir/boot_resource.img"
		if [ "$(head -c 4 "$bkp_dir/boot_resource.img" 2>/dev/null)" = "RSCE" ] && [ "$(wc -c < "$bkp_dir/boot_resource.img")" -eq 112640 ]; then
			info "  Saved boot_resource.img (112640 B, RSCE verified)"
		else
			warn "  boot_resource.img did not start with RSCE magic (saved raw slice anyway)"
		fi
		(cd "$bkp_dir" && sha256sum ./*.tar.gz ./boot_resource.img > SHA256SUMS)
		cat > "$bkp_dir/RESTORE.txt" <<EOF
Pre-provisioning stock backup captured $(_ts) from $device (MAC $dev_mac).
Archives:
  oem.tar.gz            (/oem)
  userdata.tar.gz       (/userdata)
  orb_data.tar.gz       (/orb_data)
  overlay_upper.tar.gz  (/overlay/upper)
  boot_resource.img     (/dev/block/by-name/boot sector 3219, 55 blocks = 112640 B)

To revert a device to stock over SSH (while S50dropbear keeps SSH alive):
  1. Remount /oem and /overlay read-write on the device:
       mount -o remount,rw /oem && mount -o remount,rw /overlay
  2. Restore each archive from the host:
       ssh -i <key> root@<IP> 'tar -C / -xzf -' < oem.tar.gz
       ssh -i <key> root@<IP> 'tar -C / -xzf -' < userdata.tar.gz
       ssh -i <key> root@<IP> 'tar -C / -xzf -' < orb_data.tar.gz
       ssh -i <key> root@<IP> 'tar -C / -xzf -' < overlay_upper.tar.gz
       ssh -i <key> root@<IP> 'dd of=/dev/block/by-name/boot bs=2048 seek=3219 conv=notrunc,fsync' < boot_resource.img
  3. sync && mount -o remount,ro /overlay && mount -o remount,ro /oem && reboot
EOF
		info "Full pre-modification backup verified in $bkp_dir"
	fi
	mark_phase "phase_2_backup"
fi

# ============================================================================
# Phase 3/9: Deterministic DHCP (clientid + MAC-seeded dhcpcd.duid)
# ============================================================================
if phase_done "phase_3_dhcp"; then
	info "[Phase 3/9] Deterministic DHCP already configured (skipping)."
else
	info "[Phase 3/9] Configuring deterministic DHCP (clientid + persistent dhcpcd.duid)..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] write /etc/dhcpcd.conf, seed /userdata/cfg/dhcpcd.duid from wlan0 MAC, symlink /etc/dhcpcd.duid"
	else
		d_ssh 'sh -s' <<'REMOTE'
			mount -o remount,rw /overlay
			cat > /etc/dhcpcd.conf <<'EOF'
# Persistent dhcpcd configuration using hardware MAC Client ID
hostname
clientid
#duid
persistent
option rapid_commit
option domain_name_servers, domain_name, domain_search, host_name
option classless_static_routes
option ntp_servers
option interface_mtu
require dhcp_server_identifier
slaac private
EOF
			chmod 644 /etc/dhcpcd.conf
			mkdir -p /userdata/cfg
			if [ ! -s /userdata/cfg/dhcpcd.duid ]; then
				mac="$(cat /sys/class/net/wlan0/address 2>/dev/null || echo 00:00:00:00:00:00)"
				printf "00:03:00:01:%s\n" "$mac" > /userdata/cfg/dhcpcd.duid
				chmod 644 /userdata/cfg/dhcpcd.duid
			fi
			ln -sf /userdata/cfg/dhcpcd.duid /etc/dhcpcd.duid
			sync
			mount -o remount,ro /overlay
REMOTE
	fi
	mark_phase "phase_3_dhcp"
fi

# ============================================================================
# Phase 4/9: Stop stock Orvibo daemons & purge stock bloatware
# ============================================================================
if phase_done "phase_4_purge"; then
	info "[Phase 4/9] Stock bloatware already purged (skipping)."
else
	info "[Phase 4/9] Stopping stock Orvibo daemons and purging stock bloatware (freeing ~235 MB)..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] stop stock Orvibo processes (keeping SSH/Wi-Fi/DBus), purge stock /oem and /userdata, verify >=70MB /oem and >=60MB /userdata free"
	else
		d_ssh 'sh -s' <<'REMOTE'
			mount -o remount,rw /oem
			# Stop stock Orvibo daemons ONLY (never touch dropbear, adbd, wpa_supplicant, dhcpcd, dbus-daemon).
			for p in monitor guiservice vicenter vispeech vifamily intercom matterApp \
			         blackboard_server system_manager resourcemanager audio_manager \
			         mixpad_music ember_main mixpad_gui weston crond \
			         wifi_monitor.sh orb_disk_monitor.sh zlog_convert.sh data_collection.sh; do
				killall -9 "$p" 2>/dev/null || true
			done

			# Purge stock /oem bloat (verified against 192.168.1.231 & 10.201.126.83).
			rm -rf /oem/app /oem/ember-host /oem/thirdparty /oem/dimmer_demo /oem/mixpad_dimmer_cli \
			       /oem/orb_start.sh /oem/orb_start.sh.bak /oem/third_start.sh /oem/bt_server_init.sh \
			       /oem/wifi_monitor.sh /oem/zlog_convert.sh /oem/zlog_convert_monitor.sh \
			       /oem/data_collection.sh /oem/upload_log.sh /oem/upload_log_new.sh \
			       /oem/snapshot.sh /oem/factory_start.sh /oem/file_convert.sh \
			       /oem/mixpad_gui_start.sh /oem/orb_crontab.sh /oem/orb_disk_monitor.sh \
			       /oem/set_turn_boot_logo /oem/system_get_music /oem/osversion \
			       /oem/version /oem/version.json /oem/.ash_history
			[ -d /oem/lib ] && find /oem/lib -mindepth 1 ! -name "libssl.so.1.1" ! -name "libcrypto.so.1.1" -exec rm -rf {} +
			[ -d /oem/config ] && find /oem/config -mindepth 1 -maxdepth 1 ! -name "cacert.pem" -exec rm -rf {} +

			# Purge stock /userdata bloat (preserving cfg/, bin/, lib/, recovery/, config/speech/, bt_pcba_test, wifi_chip).
			rm -rf /userdata/log /userdata/orvibo-host /userdata/orvibo-vifamily /userdata/orvibo-gui \
			       /userdata/orvibo-matterApp /userdata/orvibo-monitor \
			       /userdata/physical_model /userdata/hardware /userdata/crontab \
			       /userdata/data_collect /userdata/data_collection /userdata/res \
			       /userdata/system /userdata/system_update_tmp /userdata/tmp_update_pack \
			       /userdata/update_rst.txt /userdata/factoryResult.json /userdata/factoryPcbaResult.json \
			       /userdata/.monitorAppReboot.flag /userdata/.monitorSysReboot.flag \
			       /userdata/app_oem_update.bin /userdata/takeover.log \
			       /userdata/config/blackboard.ini /userdata/config/blackboard.ini_bak \
			       /userdata/config/blackboard_tmp.ini /userdata/config/control_stat_database.json \
			       /userdata/config/control_stat_database_n.json /userdata/config/session_info.json \
			       /userdata/config/start_uping_info.ini
			sync

			oem_avail_kb="$(df -k /oem | awk 'NR==2 {print $4}')"
			ud_avail_kb="$(df -k /userdata | awk 'NR==2 {print $4}')"
			echo "Free space after purge: /oem=${oem_avail_kb}KB  /userdata=${ud_avail_kb}KB"
			[ "$oem_avail_kb" -ge 70000 ] || { echo "ERROR: /oem has <70MB free (${oem_avail_kb}KB)" >&2; exit 1; }
			[ "$ud_avail_kb" -ge 60000 ]  || { echo "ERROR: /userdata has <60MB free (${ud_avail_kb}KB)" >&2; exit 1; }
REMOTE
	fi
	mark_phase "phase_4_purge"
fi

# ============================================================================
# Phase 5/9: Bootstrap permanent C recovery suite (/orb_data/recovery/)
# ============================================================================
if phase_done "phase_5_recovery"; then
	info "[Phase 5/9] Recovery suite already bootstrapped (skipping)."
else
	info "[Phase 5/9] Bootstrapping permanent recovery suite in /orb_data/recovery/..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] clean stock files in /orb_data and install mixpad_updater, mixpad_recovery_web, mixpad_recovery_lcd into /orb_data/recovery/"
	else
		d_ssh 'sh -s' <<'REMOTE'
			rm -f /oem/update-ed25519.pub
			for entry in /orb_data/* /orb_data/.*; do
				base="${entry##*/}"
				case "$base" in
					.|..|lost+found|.update_in_progress|recovery|recovery.*|"*"|".*") continue ;;
				esac
				rm -rf "$entry"
			done
			mkdir -p /orb_data/recovery
REMOTE
		for bin in mixpad_updater mixpad_recovery_web mixpad_recovery_lcd; do
			d_copy "$FW_DIR/src/recovery/$bin" "/orb_data/recovery/$bin" "0755"
		done
		d_ssh 'sync'
	fi
	mark_phase "phase_5_recovery"
fi

# ============================================================================
# Phase 6/9: Install one-time /oem scripts, D-Bus policy, and chime
# ============================================================================
if phase_done "phase_6_onetime"; then
	info "[Phase 6/9] One-time scripts, D-Bus policy, and chime already installed (skipping)."
else
	info "[Phase 6/9] Installing 6 one-time /oem/*.sh scripts, D-Bus policy, and provisioning chime..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] copy proc_limits.sh, btn_listener.sh, power-key.sh, thermal_supervisor.sh, apply_network.sh, pw_recovery.sh -> /oem/"
		info "[dry-run] install /etc/dbus-1/system.d/org.mixpad.conf, remove com.orvibo.mixpadc.conf"
		info "[dry-run] install /userdata/audio/provisioning_success.wav if absent"
	else
		d_ssh 'mount -o remount,rw /oem && mount -o remount,rw /overlay'
		for s in proc_limits.sh btn_listener.sh power-key.sh thermal_supervisor.sh apply_network.sh pw_recovery.sh; do
			d_copy "$SERVICES_DIR/$s" "/oem/$s" "0755"
		done
		d_ssh 'mkdir -p /etc/dbus-1/system.d && rm -f /etc/dbus-1/system.d/com.orvibo.mixpadc.conf'
		d_copy "$SERVICES_DIR/dbus/org.mixpad.conf" "/etc/dbus-1/system.d/org.mixpad.conf" "0644"
		d_ssh 'sync && mount -o remount,ro /overlay'

		# Preserve any owner-customized chime.
		if ! d_ssh '[ -f /userdata/audio/provisioning_success.wav ]'; then
			d_ssh 'mkdir -p /userdata/audio'
			d_copy "$CHIME_WAV" "/userdata/audio/provisioning_success.wav" "0644"
		fi
	fi
	mark_phase "phase_6_onetime"
fi

# ============================================================================
# Phase 7/9: Apply full update package (--no-services --no-reboot)
# ============================================================================
if phase_done "phase_7_full"; then
	info "[Phase 7/9] Full update package already applied (skipping)."
else
	info "[Phase 7/9] Streaming and applying full update package (this takes ~1-2 min, do not unplug)..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] stream $FULL_PKG -> /tmp/mixpad-provision.tar.gz and run /orb_data/recovery/mixpad_updater apply --no-services --no-reboot"
	else
		remote_pkg="/tmp/mixpad-provision-$$.tar.gz"
		d_ssh 'mount -o remount,rw /oem'
		info "  Uploading $(basename "$FULL_PKG") ($(du -h "$FULL_PKG" | awk '{print $1}'))..."
		stream_with_progress "$FULL_PKG" "Uploading $(basename "$FULL_PKG")" | d_ssh "cat > '$remote_pkg'"
		info "  Applying update package on device..."
		d_ssh "
			set -e
			/orb_data/recovery/mixpad_updater apply --package '$remote_pkg' --no-services --no-reboot
			rm -f '$remote_pkg'
		" &
		watch_elapsed "$!" "Applying update package on device"
	fi
	mark_phase "phase_7_full"
fi

# ============================================================================
# Phase 7b: Replace U-Boot & Linux kernel boot splashes (opt-in via .env or --with-splash)
# ============================================================================
do_splash="${REPLACE_BOOT_SPLASH:-0}"
[ "$with_splash" = 1 ] && do_splash="1"
[ "$skip_splash" = 1 ] && do_splash="0"

if [ "$do_splash" != "1" ]; then
	info "[Boot Splash] Skipped (REPLACE_BOOT_SPLASH=0; set REPLACE_BOOT_SPLASH=1 or pass --with-splash to enable)."
elif phase_done "phase_7b_splash"; then
	info "[Boot Splash] U-Boot & Linux boot splashes already replaced (skipping)."
else
	info "[Boot Splash] Replacing U-Boot (logo.bmp) and Linux (logo_kernel.bmp) boot splashes..."
	replace_boot_splash
	mark_phase "phase_7b_splash"
fi

# ============================================================================
# Phase 8/9: Arm S98_lunch_init & power-key.sh, lock partitions ro, reboot
# ============================================================================
if phase_done "phase_8_boot"; then
	info "[Phase 8/9] Boot scripts already armed (skipping)."
else
	info "[Phase 8/9] Arming /etc/init.d/S98_lunch_init and /etc/power-key.sh, locking partitions read-only..."
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] verify /oem/system_init.sh + /oem/user_services.sh, install /etc/power-key.sh + /etc/init.d/S98_lunch_init, cmp verify, lock /overlay & /oem ro, reboot"
	else
		d_ssh '[ -x /oem/system_init.sh ] && [ -x /oem/user_services.sh ]' || die "/oem/system_init.sh or /oem/user_services.sh missing — refusing to arm S98_lunch_init"
		d_ssh 'mount -o remount,rw /overlay'
		d_copy "$SERVICES_DIR/power-key.sh" "/etc/power-key.sh" "0755"
		d_copy "$SERVICES_DIR/S98_lunch_init" "/etc/init.d/S98_lunch_init" "0755"

		# Verify critical overlay scripts byte-for-byte.
		for f in S01logging S50dropbear S98_lunch_init; do
			local_sum="$(sha256sum "$SERVICES_DIR/$f" | awk '{print $1}')"
			remote_sum="$(d_ssh "sha256sum /etc/init.d/$f" | awk '{print $1}')"
			[ "$local_sum" = "$remote_sum" ] || die "SHA-256 mismatch on /etc/init.d/$f"
		done

		# Apply requested target Wi-Fi mode right before final reboot (so Wi-Fi stays up during provisioning).
		case "${TARGET_WIFI_MODE:-keep}" in
			keep|"")
				info "Target Wi-Fi mode: keep (preserving existing /userdata/cfg/wpa_supplicant.conf)"
				;;
			clear)
				info "Target Wi-Fi mode: clear (removing /userdata/cfg/wpa_supplicant.conf -> boots into SoftAP/BLE Improv)"
				d_ssh 'rm -f /userdata/cfg/wpa_supplicant.conf /userdata/cfg/.wpa_supplicant.conf.bak'
				;;
			set)
				[ -n "${TARGET_WIFI_SSID:-}" ] || die "TARGET_WIFI_MODE=set requires TARGET_WIFI_SSID in .env"
				info "Target Wi-Fi mode: set (writing /userdata/cfg/wpa_supplicant.conf for SSID '${TARGET_WIFI_SSID}')"
				if [ -n "${TARGET_WIFI_PASSPHRASE:-}" ]; then
					printf 'ctrl_interface=/var/run/wpa_supplicant\nap_scan=1\nupdate_config=1\n\nnetwork={\n\tssid="%s"\n\tpsk="%s"\n\tkey_mgmt=WPA-PSK\n}\n' \
						"$TARGET_WIFI_SSID" "$TARGET_WIFI_PASSPHRASE" \
						| d_ssh 'mkdir -p /userdata/cfg && cat > /userdata/cfg/wpa_supplicant.conf && chmod 600 /userdata/cfg/wpa_supplicant.conf'
				else
					printf 'ctrl_interface=/var/run/wpa_supplicant\nap_scan=1\nupdate_config=1\n\nnetwork={\n\tssid="%s"\n\tkey_mgmt=NONE\n}\n' \
						"$TARGET_WIFI_SSID" \
						| d_ssh 'mkdir -p /userdata/cfg && cat > /userdata/cfg/wpa_supplicant.conf && chmod 600 /userdata/cfg/wpa_supplicant.conf'
				fi
				;;
			*)
				die "invalid TARGET_WIFI_MODE '${TARGET_WIFI_MODE}' in .env (expected keep, set, or clear)"
				;;
		esac

		d_ssh "rm -f '$STATE_FILE' && sync && mount -o remount,ro /overlay && (mount -o remount,ro /oem 2>/dev/null || true)"
	fi
	mark_phase "phase_8_boot"
fi

if [ "$dry_run" = 1 ]; then
	info "Dry-run complete. No changes were made to $device."
	exit 0
fi

if [ "$no_reboot" = 1 ]; then
	info "Provisioning staged (--no-reboot). Reboot $device manually, then run:"
	info "  ./scripts/run.sh provision --device $device --verify-only"
	exit 0
fi

info "Rebooting $device into OpenMixPad..."
d_ssh 'sync && reboot' || true

if [ "${TARGET_WIFI_MODE:-keep}" = "clear" ]; then
	info "Provisioning complete! Because TARGET_WIFI_MODE=clear, the MixPad will boot into"
	info "provisioning mode (Wi-Fi hotspot 'OpenMixPad-XXXXXX-Recovery' + BLE 'OpenMixPad-XXXXXX')."
	info "Once you onboard it to your Wi-Fi, run post-boot verification with:"
	info "  ./scripts/run.sh provision --device root@<NEW_LAN_IP> --verify-only"
	info "Full log saved to $PROV_LOG_FILE"
	exit 0
fi

if [ "${TARGET_WIFI_MODE:-keep}" = "set" ] && { [ "${TAKEOVER_MODE:-softap}" != "softap" ] || [ "${TARGET_WIFI_SSID:-}" != "${AP_SSID:-}" ]; }; then
	info "Provisioning complete! Because TARGET_WIFI_MODE=set switched Wi-Fi to '${TARGET_WIFI_SSID}',"
	info "the MixPad is rebooting onto '${TARGET_WIFI_SSID}', so skipping automatic post-reboot wait."
	info "Once it joins '${TARGET_WIFI_SSID}' and you find its IP, run post-boot verification with:"
	info "  ./scripts/run.sh provision --device root@<NEW_LAN_IP> --verify-only"
	info "Full log saved to $PROV_LOG_FILE"
	exit 0
fi

info "Waiting for $device to go down and come back (up to 2 minutes)..."
went_down=0
for _ in $(seq 1 20); do
	if ! d_ssh true >/dev/null 2>&1; then
		went_down=1
		break
	fi
	sleep 2
done
[ "$went_down" = 1 ] || warn "Device did not drop SSH within 40s; continuing wait..."

came_up=0
for _ in $(seq 1 60); do
	if d_ssh true >/dev/null 2>&1; then
		came_up=1
		break
	fi
	sleep 2
done

if [ "$came_up" = 0 ]; then
	warn "$device did not come back at the same IP within 2 minutes."
	warn "Note: Switching to MAC Client ID (Option 61) may cause DHCP to assign a new IP."
	show_leases
	warn "Once you find its new IP, run: ./scripts/run.sh provision --device root@<NEW_IP> --verify-only"
	exit 0
fi

# Give services a few seconds after SSH opens to finish starting webd + mixpad_gui.
sleep 10
verify_post_boot
info "Provisioning complete! Log saved to $PROV_LOG_FILE"
