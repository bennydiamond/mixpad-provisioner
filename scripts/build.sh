#!/usr/bin/env bash
# Builds everything needed for stock MixPad D1 takeover and initial provisioning:
#   1. Builds the full firmware update package + recovery suite inside the
#      openmixpad-fw-d1 submodule (openmixpad-fw-d1/scripts/build.sh full).
#   2. Renders payload/do_upgrade_oem with your SSH public key and hashed root
#      password from .env, and packs packages/HomeAI_OS_takeover_OTA.tar.gz.
#   3. Builds the softap and api Docker images (docker compose build).
#
# All output is logged to logs/build.log (with secrets redacted).
#
# Usage:
#   scripts/build.sh [OPTIONS]
#
# Options:
#   --takeover-only    Skip building openmixpad-fw-d1 firmware; only rebuild the
#                      takeover OTA archive and Docker images
#   --firmware-only    Only build openmixpad-fw-d1 full update package + recovery suite
#   --no-cache         Pass --no-cache to docker compose build
#   --version VER      Pass --version VER to openmixpad-fw-d1/scripts/build.sh full
#   -h, --help         Show this help message and exit
#
# Examples:
#   ./scripts/build.sh
#   ./scripts/build.sh --takeover-only
#   ./scripts/build.sh --version 2026.12.25
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

takeover_only=0
firmware_only=0
no_cache=0
fw_version=""

while [ $# -gt 0 ]; do
	case "$1" in
		--takeover-only) takeover_only=1 ;;
		--firmware-only) firmware_only=1 ;;
		--no-cache) no_cache=1 ;;
		--version)
			[ $# -ge 2 ] || usage_error "$0" "--version requires a value"
			fw_version="$2"; shift ;;
		-h|--help) show_help "$0"; exit 0 ;;
		*) usage_error "$0" "unknown option: $1" ;;
	esac
	shift
done

[ "$takeover_only" = 1 ] && [ "$firmware_only" = 1 ] && usage_error "$0" "--takeover-only and --firmware-only cannot be combined"

need_docker
require_env
resolve_ssh_keys

[ -f "$SUBMODULE_DIR/scripts/build.sh" ] || die "openmixpad-fw-d1 submodule not initialized — run ./scripts/init.sh first"

init_log build "$*"

# --- 1. Build openmixpad-fw-d1 full update package + recovery suite ----------------
if [ "$takeover_only" = 0 ]; then
	info "Step 1/3: Building openmixpad-fw-d1 full update package and recovery suite..."
	if [ -n "$fw_version" ]; then
		"$SUBMODULE_DIR/scripts/build.sh" native go full --version "$fw_version"
	else
		"$SUBMODULE_DIR/scripts/build.sh" native go full
	fi
	[ -f "$SUBMODULE_DIR/build/update/full/mixpad-update.tar.gz" ] || die "missing mixpad-update.tar.gz after build"
	info "Firmware package ready: $SUBMODULE_DIR/build/update/full/mixpad-update.tar.gz"
fi

if [ "$firmware_only" = 1 ]; then
	info "Done (--firmware-only). Log saved to $PROV_LOG_FILE"
	exit 0
fi

# --- 2. Render do_upgrade_oem and build takeover OTA tarball -----------------
info "Step 2/3: Rendering takeover payload and building OTA package..."
pubkey="$(tr -d '\r\n' < "$SSH_PUBKEY_PATH")"
[ -n "$pubkey" ] || die "SSH public key file is empty: $SSH_PUBKEY_PATH"
shadow_line="$(make_shadow_line "${ROOT_PASSWORD:-mixpad}")"

tpl="$PROV_ROOT/payload/do_upgrade_oem.in"
[ -f "$tpl" ] || die "missing payload template: $tpl"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

PUBKEY="$pubkey" SHADOW_LINE="$shadow_line" python3 - "$tpl" "$stage/do_upgrade_oem" <<'PY'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src, "r", encoding="utf-8").read()
text = text.replace("@SSH_PUBKEY@", os.environ["PUBKEY"])
text = text.replace("@SHADOW_LINE@", os.environ["SHADOW_LINE"])
with open(dst, "w", encoding="utf-8") as fh:
    fh.write(text)
PY

chmod 0755 "$stage/do_upgrade_oem"
sh -n "$stage/do_upgrade_oem" || die "syntax check failed on rendered do_upgrade_oem"

pkg_name="${PACKAGE_NAME:-HomeAI_OS_takeover_OTA.tar.gz}"
mkdir -p "$PROV_ROOT/packages"
out="$PROV_ROOT/packages/$pkg_name"

tar --numeric-owner --owner=0 --group=0 --sort=name \
	-C "$stage" -czf "$out" do_upgrade_oem

size="$(wc -c < "$out")"
if command -v md5sum >/dev/null 2>&1; then
	md5="$(md5sum "$out" | cut -d' ' -f1)"
else
	md5="$(md5 -q "$out")"
fi
info "Built $out ($size bytes, md5=$md5)"

# --- 3. Build takeover Docker images -----------------------------------------
info "Step 3/3: Building takeover Docker images (softap, api)..."
if [ "$no_cache" = 1 ]; then
	docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" build --no-cache
else
	docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" build
fi

info "Build complete. Log saved to $PROV_LOG_FILE"
info "Next step: ./scripts/run.sh up"
