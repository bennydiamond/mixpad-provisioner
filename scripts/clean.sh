#!/usr/bin/env bash
# Removes generated artifacts created by build.sh and run.sh so you can reclaim
# disk space or start from a clean slate:
#   - Docker containers and locally built images (softap, api)
#   - Downloaded/staged firmware (firmware/, firmware.new/)
#   - Rendered takeover OTA artifacts (packages/*.tar.gz, payload/do_upgrade_oem)
#   - Runtime logs (logs/*.log) and Python bytecode caches (__pycache__, *.pyc)
#
# Never touches .env, keys/, or backups/.
#
# Usage:
#   scripts/clean.sh [OPTIONS]
#
# Options:
#   --dry-run      Show what would be removed without deleting anything
#   --keep-logs    Keep logs/*.log
#   --submodule    Also clean openmixpad-fw-d1 build outputs, caches, and Docker images
#                  (only relevant if you ran build.sh --build-firmware)
#   -h, --help     Show this help message and exit
#
# Examples:
#   ./scripts/clean.sh --dry-run
#   ./scripts/clean.sh
#   ./scripts/clean.sh --submodule
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

dry_run=0
keep_logs=0
clean_submodule=0

while [ $# -gt 0 ]; do
	case "$1" in
		--dry-run) dry_run=1 ;;
		--keep-logs) keep_logs=1 ;;
		--submodule) clean_submodule=1 ;;
		-h|--help) show_help "$0"; exit 0 ;;
		*) usage_error "$0" "unknown option: $1" ;;
	esac
	shift
done

rm_path() {
	local p="$1"
	[ -e "$p" ] || [ -L "$p" ] || return 0
	if [ "$dry_run" = 1 ]; then
		info "[dry-run] remove $p"
	else
		rm -rf "$p"
		info "Removed $p"
	fi
}

# --- 1. Docker containers & locally built images -----------------------------
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
	if docker info >/dev/null 2>&1; then
		dc_args=(-f "$PROV_ROOT/docker-compose.yml" --profile softap --profile dns)
		[ -f "$ENV_FILE" ] && dc_args+=(--env-file "$ENV_FILE")

		if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'takeover-softap'; then
			warn "takeover-softap is currently running. If you started it with --release-wifi, run './scripts/run.sh down --restore-wifi' to return AP_IFACE to NetworkManager."
		fi

		if [ "$dry_run" = 1 ]; then
			while IFS= read -r ctr; do
				[ -n "$ctr" ] && info "[dry-run] remove Docker container: $ctr"
			done < <(AP_IFACE="${AP_IFACE:-}" docker compose "${dc_args[@]}" ps -a --format '{{.Name}}' 2>/dev/null || true)
			while IFS= read -r img; do
				if [ -n "$img" ] && docker image inspect "$img" >/dev/null 2>&1; then
					info "[dry-run] remove Docker image: $img"
				fi
			done < <(AP_IFACE="${AP_IFACE:-}" docker compose "${dc_args[@]}" config --images 2>/dev/null || true)
		else
			info "Removing Docker containers and locally built images (softap, dns, api)..."
			AP_IFACE="${AP_IFACE:-}" docker compose "${dc_args[@]}" down --rmi local --remove-orphans
		fi
	else
		warn "Docker daemon is not reachable — skipping Docker container/image cleanup"
	fi
else
	warn "docker compose not available — skipping Docker container/image cleanup"
fi

# --- 2. Firmware, takeover OTA package, and rendered payload -----------------
rm_path "$FW_DIR"
rm_path "$FW_DIR.new"
rm_path "$PROV_ROOT/payload/do_upgrade_oem"

shopt -s nullglob
for pkg in "$PROV_ROOT"/packages/*.tar.gz; do
	rm_path "$pkg"
done

# --- 3. Runtime logs ---------------------------------------------------------
if [ "$keep_logs" = 0 ]; then
	for log in "$LOG_DIR"/*.log; do
		rm_path "$log"
	done
fi
shopt -u nullglob

# --- 4. Python bytecode caches -----------------------------------------------
while IFS= read -r -d '' cache; do
	rm_path "$cache"
done < <(find "$PROV_ROOT" -maxdepth 3 -path "$SUBMODULE_DIR" -prune -o \( -name '__pycache__' -print0 -prune \) -o \( -name '*.pyc' -print0 \))

# --- 5. Optional: openmixpad-fw-d1 submodule build outputs & images ----------
if [ "$clean_submodule" = 1 ]; then
	if [ -x "$SUBMODULE_DIR/scripts/clean.sh" ]; then
		info "Cleaning openmixpad-fw-d1 submodule (build outputs, caches, Docker images)..."
		if [ "$dry_run" = 1 ]; then
			"$SUBMODULE_DIR/scripts/clean.sh" --all --dry-run
		else
			"$SUBMODULE_DIR/scripts/clean.sh" --all
		fi
	else
		warn "openmixpad-fw-d1/scripts/clean.sh not found — skipping submodule cleanup"
	fi
fi

if [ "$dry_run" = 1 ]; then
	info "Dry run complete (nothing was removed). .env, keys/, and backups/ are never touched."
else
	info "Clean complete (.env, keys/, and backups/ were preserved)."
fi
