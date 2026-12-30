#!/usr/bin/env bash
# Prepares everything needed for stock MixPad D1 takeover and initial provisioning:
#   1. Downloads the latest stable OpenMixPad firmware release into firmware/, or with
#      --build-firmware builds it from the openmixpad-fw-d1 submodule instead.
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
#   --build-firmware   Build the firmware from the openmixpad-fw-d1 submodule instead of
#                      downloading a release (the first time downloads about 1 GB of tools)
#   --takeover-only    Leave the firmware as it is; only rebuild the takeover OTA archive
#                      and Docker images
#   --firmware-only    Only download (or build) the firmware
#   --no-cache         Pass --no-cache to docker compose build
#   --version VER      The release to download (default: the latest stable one), or with
#                      --build-firmware the version label of the built package
#   -h, --help         Show this help message and exit
#
# Examples:
#   ./scripts/build.sh
#   ./scripts/build.sh --version 2026.12.7
#   ./scripts/build.sh --build-firmware
#   ./scripts/build.sh --takeover-only
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

takeover_only=0
firmware_only=0
build_firmware=0
no_cache=0
fw_version=""

while [ $# -gt 0 ]; do
	case "$1" in
		--build-firmware) build_firmware=1 ;;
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
[ "$takeover_only" = 1 ] && [ "$build_firmware" = 1 ] && usage_error "$0" "--takeover-only and --build-firmware cannot be combined"

need_docker
require_env
resolve_ssh_keys

[ -f "$SUBMODULE_DIR/scripts/build.sh" ] || die "openmixpad-fw-d1 submodule not initialized — run ./scripts/init.sh first"

init_log build "$*"

# --- 1. Firmware: a published release, or built from the submodule ------------
# Both fill a new directory that replaces firmware/ only once it is complete.
fw_new="$FW_DIR.new"

download_firmware() {
	local version="$fw_version" name url sums i path sum bin
	need_cmd curl
	if [ -z "$version" ]; then
		url="$(curl -fsSL --retry 3 -o /dev/null -w '%{url_effective}' "$FW_RELEASES/latest")" ||
			die "cannot reach $FW_RELEASES — check the internet connection"
		version="${url##*/}"
	fi
	[[ "$version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+(-(beta|rc)\.[0-9]+)?$ ]] || die "not a firmware release: '$version'"
	name="openmixpad-$version-full.tar.gz"
	info "Step 1/3: Downloading OpenMixPad firmware $version..."
	mkdir -p "$fw_new/build/update/full" "$fw_new/src/recovery"
	sums="$(curl -fsSL --retry 3 "$FW_RELEASES/download/$version/SHA256SUMS")" || die "firmware release $version not found"
	curl -fL --no-progress-meter --retry 3 -o "$fw_new/$name" "$FW_RELEASES/download/$version/$name" || die "download failed: $name"
	sum="$(printf '%s\n' "$sums" | awk -v n="$name" '{ sub(/^\*/, "", $2) } $2 == n { print $1 }')"
	[ -n "$sum" ] && [ "$(sha256sum "$fw_new/$name" | cut -d' ' -f1)" = "$sum" ] || die "SHA-256 mismatch: $name"
	mv "$fw_new/$name" "$fw_new/build/update/full/mixpad-update.tar.gz"

	# provision starts the recovery suite before it applies the package, so it needs these as files.
	i=0
	# The manifest has no final newline, so read fails on the last line although it read it.
	while read -r path sum || [ -n "$path" ]; do
		bin="$fw_new/src/recovery/${path##*/}"
		tar -xzOf "$fw_new/build/update/full/mixpad-update.tar.gz" "$(printf 'recovery/%04d' "$i")" > "$bin"
		[ "$(sha256sum "$bin" | cut -d' ' -f1)" = "$sum" ] || die "SHA-256 mismatch in the package: $path"
		chmod 755 "$bin"
		i=$((i + 1))
	done < <(tar -xzOf "$fw_new/build/update/full/mixpad-update.tar.gz" manifest.json | sed 's/"files":.*//' | tr '{' '\n' |
		sed -n 's/.*"path":"\([^"]*\)".*"sha256":"\([0-9a-f]*\)".*/\1 \2/p')

	# The boot scripts and sounds that are not in the package, from the same version.
	git -C "$SUBMODULE_DIR" fetch --quiet --no-tags origin "refs/tags/$version:refs/tags/$version" ||
		die "cannot fetch the sources of firmware $version"
	git -C "$SUBMODULE_DIR" archive "refs/tags/$version" services assets deploy/bootstrap.sh | tar -x -C "$fw_new"
	printf '%s\n' "$version" > "$fw_new/VERSION"
}

build_firmware() {
	info "Step 1/3: Building the firmware from openmixpad-fw-d1..."
	if [ ! -f "$SUBMODULE_DIR/src/ui/mixpad_flutter_gui/.dart_tool/package_config.json" ]; then
		"$SUBMODULE_DIR/scripts/init.sh"
	fi
	"$SUBMODULE_DIR/scripts/build.sh" native go full ${fw_version:+--version "$fw_version"}
	mkdir -p "$fw_new/build/update/full" "$fw_new/src/recovery" "$fw_new/deploy"
	cp "$SUBMODULE_DIR/build/update/full/mixpad-update.tar.gz" "$fw_new/build/update/full/"
	cp "$SUBMODULE_DIR"/src/recovery/mixpad_{updater,recovery_web,recovery_lcd} "$fw_new/src/recovery/"
	cp "$SUBMODULE_DIR/deploy/bootstrap.sh" "$fw_new/deploy/"
	cp -R "$SUBMODULE_DIR/services" "$SUBMODULE_DIR/assets" "$fw_new/"
	sed -n 's/.*"version": *"\([^"]*\)".*/\1 (built here)/p' "$SUBMODULE_DIR/build/update/full/mixpad-update.json" > "$fw_new/VERSION"
}

if [ "$takeover_only" = 0 ]; then
	rm -rf "$fw_new"
	if [ "$build_firmware" = 1 ]; then build_firmware; else download_firmware; fi
	for bin in mixpad_updater mixpad_recovery_web mixpad_recovery_lcd; do
		[ -s "$fw_new/src/recovery/$bin" ] || die "the firmware package has no $bin"
	done
	rm -rf "$FW_DIR"
	mv "$fw_new" "$FW_DIR"
	info "Firmware ready: $(cat "$FW_DIR/VERSION")"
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
mode="$(takeover_mode)"
dc_profile_args=()
case "$mode" in
	softap)       dc_profile_args=(--profile softap); img_desc="softap, api" ;;
	dns)          dc_profile_args=(--profile dns);    img_desc="dns, api" ;;
	external-dns) dc_profile_args=();                 img_desc="api" ;;
esac
info "Step 3/3: Building takeover Docker images ($img_desc for TAKEOVER_MODE=$mode)..."
if [ "$no_cache" = 1 ]; then
	docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" "${dc_profile_args[@]}" build --no-cache
else
	docker compose -f "$PROV_ROOT/docker-compose.yml" --env-file "$ENV_FILE" "${dc_profile_args[@]}" build
fi

info "Build complete. Log saved to $PROV_LOG_FILE"
if [ "$mode" = "softap" ]; then
	info "Next step: ./scripts/run.sh up --release-wifi"
else
	info "Next step: ./scripts/run.sh up"
fi
