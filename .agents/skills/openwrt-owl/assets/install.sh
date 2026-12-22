#!/bin/sh
# Idempotent installer / uninstaller for openwrt-owl (OpenWrt Low-power).
# Run from the repository's openwrt/ directory on the target router (or pass --root DIR for staged tests).

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR=""
BUTTON_NAME="none"
ACTION="install"
ENABLE_SVC=0
DRY_RUN=0

usage() {
	cat <<'EOF'
Usage: install.sh [options]
  --install           Install files and register /etc/sysupgrade.conf (default)
  --uninstall         Restore original state, disable service, remove installed files
  --button NAME       Button handler target: none (default), wps, rfkill, both, or auto
  --enable            Enable procd service (only if UCI enabled=1 is already configured)
  --root DIR          Target root prefix (for staging/testing; default: /)
  --dry-run           Print actions without writing
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--install) ACTION="install" ;;
		--uninstall) ACTION="uninstall" ;;
		--button)
			shift
			[ "$#" -gt 0 ] || { echo "Missing value for --button" >&2; exit 1; }
			BUTTON_NAME="$1"
			;;
		--enable) ENABLE_SVC=1 ;;
		--root)
			shift
			[ "$#" -gt 0 ] || { echo "Missing value for --root" >&2; exit 1; }
			ROOT_DIR="${1%/}"
			;;
		--dry-run) DRY_RUN=1 ;;
		-h|--help) usage; exit 0 ;;
		*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
	esac
	shift
done

run_cmd() {
	if [ "$DRY_RUN" = "1" ]; then
		printf '[dry-run] %s\n' "$*"
	else
		"$@"
	fi
}

free_overlay_kb() {
	local target="$ROOT_DIR/overlay" out
	[ -d "$target" ] || target="${ROOT_DIR:-/}"
	out="$(df -k "$target" 2>/dev/null | awk 'NR > 1 && NF >= 4 { v = $(NF-2) } END { if (v ~ /^[0-9]+$/) print v }')"
	[ -n "$out" ] && printf '%s\n' "$out" || printf '%s\n' "-1"
}

detect_button_name() {
	case "$BUTTON_NAME" in
		none|wps|rfkill|both)
			printf '%s\n' "$BUTTON_NAME"
			return 0
			;;
		auto)
			if [ -z "$ROOT_DIR" ] && [ -r /sys/kernel/debug/gpio ]; then
				if grep -qiE 'wps|wifi' /sys/kernel/debug/gpio 2>/dev/null && ! grep -qi 'rfkill' /sys/kernel/debug/gpio 2>/dev/null; then
					printf 'wps\n'
					return 0
				fi
				if grep -qi 'rfkill' /sys/kernel/debug/gpio 2>/dev/null && ! grep -qi 'wps' /sys/kernel/debug/gpio 2>/dev/null; then
					printf 'rfkill\n'
					return 0
				fi
			fi
			if [ -e "$ROOT_DIR/etc/rc.button/rfkill" ] && [ ! -e "$ROOT_DIR/etc/rc.button/wps" ]; then
				printf 'rfkill\n'
			else
				printf 'wps\n'
			fi
			return 0
			;;
		*)
			echo "Invalid --button '$BUTTON_NAME' (expected auto|wps|rfkill|both|none)" >&2
			exit 1
			;;
	esac
}

add_sysupgrade_path() {
	local conf="$ROOT_DIR/etc/sysupgrade.conf" p="$1" tmp
	[ "$DRY_RUN" = "1" ] && { printf '[dry-run] sysupgrade.conf += %s\n' "$p"; return 0; }
	touch "$conf"
	tmp="${conf}.tmp.$$"
	awk -v p="$p" 'BEGIN { f = 0 } $0 == p { f = 1 } { print } END { if (!f) print p }' "$conf" > "$tmp" && mv -f "$tmp" "$conf"
}

remove_sysupgrade_path() {
	local conf="$ROOT_DIR/etc/sysupgrade.conf" p="$1" tmp
	[ -f "$conf" ] || return 0
	[ "$DRY_RUN" = "1" ] && { printf '[dry-run] sysupgrade.conf -= %s\n' "$p"; return 0; }
	tmp="${conf}.tmp.$$"
	grep -vxF "$p" "$conf" > "$tmp" 2>/dev/null || true
	mv -f "$tmp" "$conf"
}

src_file() {
	local rel="$1" flat="$2"
	if [ -f "$SCRIPT_DIR/$rel" ]; then
		printf '%s\n' "$SCRIPT_DIR/$rel"
	elif [ -f "$SCRIPT_DIR/$flat" ]; then
		printf '%s\n' "$SCRIPT_DIR/$flat"
	else
		echo "ERROR: Missing source file $rel (or $flat)" >&2
		exit 1
	fi
}

files_equal() {
	local f1="$1" f2="$2" h1 h2
	[ -f "$f1" ] && [ -f "$f2" ] || return 1
	if command -v cmp >/dev/null 2>&1; then
		cmp -s "$f1" "$f2" 2>/dev/null
		return $?
	fi
	if command -v md5sum >/dev/null 2>&1; then
		h1="$(md5sum "$f1" 2>/dev/null | awk '{print $1}')"
		h2="$(md5sum "$f2" 2>/dev/null | awk '{print $1}')"
		[ -n "$h1" ] && [ "$h1" = "$h2" ]
		return $?
	fi
	awk 'NR==FNR { a[NR]=$0; n=NR; next } { m=FNR; if (m>n || a[m]!=$0) exit 1 } END { if (m!=n) exit 1 }' "$f1" "$f2" 2>/dev/null
}

do_install() {
	local free_kb min_kb=128 btn_target s_daemon s_init s_uci s_btn
	free_kb="$(free_overlay_kb)"
	if [ -f "$ROOT_DIR/usr/sbin/owld" ]; then
		min_kb=64
	fi
	if [ "$free_kb" -ge 0 ] && [ "$free_kb" -lt "$min_kb" ]; then
		echo "ERROR: Insufficient free space in /overlay (${free_kb} KiB < ${min_kb} KiB required to keep JFFS2 headroom)" >&2
		exit 1
	fi

	for cmd in ubus iw; do
		command -v "$cmd" >/dev/null 2>&1 || echo "WARN: '$cmd' not found in PATH" >&2
	done

	s_daemon="$(src_file "usr/sbin/owld" "owld")"
	s_init="$(src_file "etc/init.d/owl" "owl.init")"
	s_uci="$(src_file "etc/config/owl" "owl.uci")"
	s_btn="$(src_file "etc/rc.button/wps" "wps.button")"

	run_cmd mkdir -p \
		"$ROOT_DIR/usr/sbin" \
		"$ROOT_DIR/etc/init.d" \
		"$ROOT_DIR/etc/config" \
		"$ROOT_DIR/etc/rc.button" \
		"$ROOT_DIR/etc/owl.d"

	run_cmd cp "$s_daemon" "$ROOT_DIR/usr/sbin/owld"
	run_cmd chmod 755 "$ROOT_DIR/usr/sbin/owld"

	run_cmd cp "$s_init" "$ROOT_DIR/etc/init.d/owl"
	run_cmd chmod 755 "$ROOT_DIR/etc/init.d/owl"

	if [ ! -f "$ROOT_DIR/etc/config/owl" ]; then
		run_cmd cp "$s_uci" "$ROOT_DIR/etc/config/owl"
		run_cmd chmod 600 "$ROOT_DIR/etc/config/owl"
	else
		echo "Preserving existing $ROOT_DIR/etc/config/owl"
	fi

	btn_target="$(detect_button_name)"
	if [ "$btn_target" != "none" ]; then
		local btn_list="$btn_target" b
		[ "$btn_target" = "both" ] && btn_list="wps rfkill"
		for b in $btn_list; do
			local dst="$ROOT_DIR/etc/rc.button/$b"
			local rom_btn="$ROOT_DIR/rom/etc/rc.button/$b"
			if [ -f "$dst" ] && ! grep -q "openwrt-owl" "$dst" 2>/dev/null && [ ! -f "${dst}.orig" ]; then
				if files_equal "$dst" "$rom_btn"; then
					: # Matches read-only /rom stock handler; restore from /rom on uninstall instead of polluting sysupgrade.conf
				else
					run_cmd cp "$dst" "${dst}.orig"
					run_cmd chmod 755 "${dst}.orig"
					add_sysupgrade_path "/etc/rc.button/${b}.orig"
				fi
			fi
			run_cmd cp "$s_btn" "$dst"
			run_cmd chmod 755 "$dst"
			add_sysupgrade_path "/etc/rc.button/${b}"
		done
	fi

	add_sysupgrade_path "/usr/sbin/owld"
	add_sysupgrade_path "/etc/init.d/owl"
	add_sysupgrade_path "/etc/config/owl"
	add_sysupgrade_path "/etc/owl.d"

	if [ "$ENABLE_SVC" = "1" ] && [ -z "$ROOT_DIR" ]; then
		run_cmd /etc/init.d/owl enable
	fi

	echo "Installed openwrt-owl successfully (free_kb=${free_kb}, button=${btn_target})."
}

do_uninstall() {
	if [ -z "$ROOT_DIR" ] && [ -x /etc/init.d/owl ]; then
		run_cmd /etc/init.d/owl stop || true
		run_cmd /etc/init.d/owl disable || true
	fi
	if [ -z "$ROOT_DIR" ] && [ -x /usr/sbin/owld ]; then
		run_cmd /usr/sbin/owld --restore || true
	fi

	for btn in wps rfkill; do
		local dst="$ROOT_DIR/etc/rc.button/$btn"
		local rom_btn="$ROOT_DIR/rom/etc/rc.button/$btn"
		if [ -f "$dst" ] && grep -q "openwrt-owl" "$dst" 2>/dev/null; then
			if [ -f "${dst}.orig" ]; then
				run_cmd mv -f "${dst}.orig" "$dst"
				remove_sysupgrade_path "/etc/rc.button/${btn}.orig"
			elif [ -f "$rom_btn" ]; then
				run_cmd cp "$rom_btn" "$dst"
				run_cmd chmod 755 "$dst"
			else
				run_cmd rm -f "$dst"
			fi
			remove_sysupgrade_path "/etc/rc.button/${btn}"
		fi
	done

	run_cmd rm -f \
		"$ROOT_DIR/usr/sbin/owld" \
		"$ROOT_DIR/etc/init.d/owl" \
		"$ROOT_DIR/etc/config/owl"
	run_cmd rm -rf "$ROOT_DIR/tmp/owl"

	remove_sysupgrade_path "/usr/sbin/owld"
	remove_sysupgrade_path "/etc/init.d/owl"
	remove_sysupgrade_path "/etc/config/owl"
	remove_sysupgrade_path "/etc/owl.d"

	echo "Uninstalled openwrt-owl cleanly."
}

case "$ACTION" in
	install) do_install ;;
	uninstall) do_uninstall ;;
	*) usage >&2; exit 1 ;;
esac
