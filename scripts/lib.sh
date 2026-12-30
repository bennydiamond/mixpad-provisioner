#!/usr/bin/env bash
# Shared helpers for mixpad-provisioner scripts (init.sh, build.sh, run.sh, clean.sh).
# Sourced, not executed directly.

PROV_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBMODULE_DIR="$PROV_ROOT/openmixpad-fw-d1"
# The firmware that provision installs, laid out like the firmware repository and all of one version. build.sh fills it.
# shellcheck disable=SC2034  # read by the callers
FW_DIR="$PROV_ROOT/firmware"
# shellcheck disable=SC2034
FW_RELEASES="https://github.com/bennydiamond/openmixpad-fw-d1/releases"
ENV_FILE="$PROV_ROOT/.env"
LOG_DIR="$PROV_ROOT/logs"

_ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
info() { printf '[%s] [INFO] %s\n' "$(_ts)" "$*" >&2; }
warn() { printf '[%s] [WARN] %s\n' "$(_ts)" "$*" >&2; }
die()  { printf '[%s] [ERROR] %s\n' "$(_ts)" "$*" >&2; exit 1; }

# Print the leading comment block (lines 2..first non-# line) of the calling script.
show_help() {
	local script="$1"
	awk 'NR==1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$script"
}

usage_error() {
	local script="$1"; shift
	printf 'Error: %s\n\n' "$*" >&2
	show_help "$script" >&2
	exit 2
}

need_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

need_docker() {
	need_cmd docker
	docker compose version >/dev/null 2>&1 || die "Docker Compose plugin ('docker compose') is required"
}

# Start teeing stdout + stderr to logs/<name>.log with a version/context header.
# Never prints AP_PASSPHRASE or ROOT_PASSWORD.
init_log() {
	local kind="$1"; shift
	mkdir -p "$LOG_DIR"
	PROV_LOG_FILE="$LOG_DIR/${kind}.log"
	export PROV_LOG_FILE
	exec > >(tee -a "$PROV_LOG_FILE") 2>&1
	local sub_rev="uninitialized"
	if [ -d "$SUBMODULE_DIR/.git" ] || [ -f "$SUBMODULE_DIR/.git" ]; then
		sub_rev="$(git -C "$SUBMODULE_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
	fi
	printf '\n========================================================================\n'
	printf 'mixpad-provisioner (%s)  started=%s\n' "$kind" "$(_ts)"
	printf '  args:      %s\n' "$*"
	printf '  host:      %s\n' "$(uname -srm)"
	printf '  docker:    %s\n' "$(docker --version 2>/dev/null || echo 'n/a')"
	printf '  submodule: %s\n' "$sub_rev"
	printf '========================================================================\n'
}

# Load .env safely without exporting secrets to logs.
load_env() {
	if [ -f "$ENV_FILE" ]; then
		set -a
		# shellcheck disable=SC1090
		. "$ENV_FILE"
		set +a
	fi
}

require_env() {
	[ -f "$ENV_FILE" ] || die ".env not found at $ENV_FILE — run ./scripts/init.sh first"
	load_env
}

# Resolve relative path against PROV_ROOT.
resolve_path() {
	local p="$1"
	case "$p" in
		"~/"*) printf '%s/%s\n' "$HOME" "${p#\~/}" ;;
		/*) printf '%s\n' "$p" ;;
		*)  printf '%s/%s\n' "$PROV_ROOT" "$p" ;;
	esac
}

# Resolve SSH private/public key paths from .env (falling back to keys/mixpad_ecdsa).
# Validates that the public key is ECDSA or RSA (Dropbear 2019.78 rejects Ed25519).
resolve_ssh_keys() {
	local key="${SSH_KEY_FILE:-keys/mixpad_ecdsa}"
	SSH_KEY_PATH="$(resolve_path "$key")"
	if [ -n "${SSH_PUBKEY_FILE:-}" ]; then
		SSH_PUBKEY_PATH="$(resolve_path "$SSH_PUBKEY_FILE")"
	else
		SSH_PUBKEY_PATH="${SSH_KEY_PATH}.pub"
	fi
	[ -f "$SSH_KEY_PATH" ] || die "SSH private key not found: $SSH_KEY_PATH"
	[ -f "$SSH_PUBKEY_PATH" ] || die "SSH public key not found: $SSH_PUBKEY_PATH"
	chmod 600 "$SSH_KEY_PATH" 2>/dev/null || true

	local key_type
	key_type="$(awk '{print $1; exit}' "$SSH_PUBKEY_PATH")"
	case "$key_type" in
		ecdsa-sha2-*|ssh-rsa) ;;
		*) die "unsupported SSH public key type '$key_type' in $SSH_PUBKEY_PATH (Dropbear 2019.78 requires ECDSA or RSA, not Ed25519)" ;;
	esac
	export SSH_KEY_PATH SSH_PUBKEY_PATH
}

# Generate an MD5-crypt /etc/shadow line for root from a plaintext password.
# Uses openssl passwd -1 (or python3 crypt fallback).
make_shadow_line() {
	local pw="${1:-mixpad}"
	local hash=""
	if command -v openssl >/dev/null 2>&1; then
		hash="$(printf '%s' "$pw" | openssl passwd -1 -stdin)"
	elif command -v python3 >/dev/null 2>&1; then
		hash="$(PW="$pw" python3 -c 'import crypt, os; print(crypt.crypt(os.environ["PW"], crypt.mksalt(crypt.METHOD_MD5)))')"
	else
		die "neither openssl nor python3 is available to hash ROOT_PASSWORD"
	fi
	[ -n "$hash" ] || die "failed to hash ROOT_PASSWORD"
	printf 'root:%s:10933:0:9999:7:::\n' "$hash"
}

validate_mac() {
	printf '%s' "$1" | grep -Eq '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$'
}

validate_mac_list() {
	local list="$1"
	[ -z "$list" ] && return 0
	local old_ifs="$IFS" item trimmed
	IFS=','
	for item in $list; do
		trimmed="$(printf '%s' "$item" | tr -d '[:space:]')"
		[ -z "$trimmed" ] && continue
		if ! validate_mac "$trimmed"; then
			IFS="$old_ifs"
			return 1
		fi
	done
	IFS="$old_ifs"
	return 0
}

# Normalize and validate TAKEOVER_MODE (softap | dns | external-dns).
# Defaults to 'softap' for backwards compatibility with existing .env files.
takeover_mode() {
	local mode="${1:-${TAKEOVER_MODE:-softap}}"
	case "$mode" in
		softap|dns|external-dns) printf '%s\n' "$mode" ;;
		*) die "invalid TAKEOVER_MODE '$mode' (expected softap, dns, or external-dns)" ;;
	esac
}

# Detect this machine's primary non-loopback LAN IPv4 address.
detect_lan_ip() {
	local ip=""
	if command -v ip >/dev/null 2>&1; then
		ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "src") { print $(i+1); exit }}')"
		if [ -z "$ip" ]; then
			ip="$(ip -o -4 addr show scope global 2>/dev/null | awk '!/ (docker|br-|veth|virbr)/ { sub(/\/.*/, "", $4); print $4; exit }')"
		fi
	fi
	if [ -z "$ip" ] && command -v hostname >/dev/null 2>&1; then
		ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
	fi
	printf '%s\n' "$ip"
}

# Return 0 if IPv4 address is assigned to any local interface (or if `ip` is unavailable).
is_local_ip() {
	local target="$1"
	command -v ip >/dev/null 2>&1 || return 0
	ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$target"
}
