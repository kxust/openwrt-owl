#!/bin/sh
# Idempotent installer / uninstaller for openwrt-owl (OpenWrt Low-power).
# Run from the repository's openwrt/ directory on the target router (or pass --root DIR for staged tests).

set -eu
umask 022

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR=""
BUTTON_NAME="none"
BUTTON_EXPLICIT=0
ACTION="install"
ENABLE_SVC=0
WITH_NOTIFY=0
NOTIFY_EXPLICIT=0
REMOVE_DHCP=0
DRY_RUN=0

usage() {
	cat <<'EOF'
Usage: install.sh [options]
  --install           Install files and register /etc/sysupgrade.conf (default)
  --uninstall         Restore original state, disable service, remove installed files
  --remove-dhcp       With --uninstall: also remove Static DHCP hosts tagged owl_managed='1'
  --button NAME       Button handler target: none (fresh default), wps, rfkill, both, or auto
                      (omitting --button on upgrade preserves existing openwrt-owl button handler)
  --with-notify       Also install /etc/owl.d/owl-notify.sh (chmod 700) for Telegram/Cloudflare alerts
                      (omitting on upgrade automatically refreshes an existing owl-notify.sh)
  --without-notify    Explicitly skip refreshing /etc/owl.d/owl-notify.sh on upgrade
  --enable            Enable procd service (only if UCI enabled=1 is already configured)
  --root DIR          Target root prefix (for staging/testing; default: /)
  --dry-run           Print actions without writing
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--install) ACTION="install" ;;
		--uninstall) ACTION="uninstall" ;;
		--remove-dhcp) REMOVE_DHCP=1 ;;
		--button)
			shift
			[ "$#" -gt 0 ] || { echo "Missing value for --button" >&2; exit 1; }
			BUTTON_NAME="$1"
			BUTTON_EXPLICIT=1
			;;
		--with-notify) WITH_NOTIFY=1; NOTIFY_EXPLICIT=1 ;;
		--without-notify) WITH_NOTIFY=0; NOTIFY_EXPLICIT=1 ;;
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

atomic_install_file() {
	local src="$1" dst="$2" mode="$3" tmp
	if [ "$DRY_RUN" = "1" ]; then
		printf '[dry-run] install -m %s %s -> %s\n' "$mode" "$src" "$dst"
		return 0
	fi
	tmp="${dst}.new.$$"
	if cp "$src" "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$dst"; then
		return 0
	fi
	rm -f "$tmp" 2>/dev/null || true
	return 1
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
			local gpio_file="${OWL_GPIO_DEBUG:-/sys/kernel/debug/gpio}" gpio_in
			if { [ -z "$ROOT_DIR" ] || [ -n "${OWL_GPIO_DEBUG:-}" ]; } && [ -r "$gpio_file" ]; then
				gpio_in="$(grep ') in ' "$gpio_file" 2>/dev/null || true)"
				if printf '%s\n' "$gpio_in" | grep -qi 'wps' && ! printf '%s\n' "$gpio_in" | grep -qi 'rfkill'; then
					printf 'wps\n'
					return 0
				fi
				if printf '%s\n' "$gpio_in" | grep -qi 'rfkill' && ! printf '%s\n' "$gpio_in" | grep -qi 'wps'; then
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
	if awk -v p="$p" 'BEGIN { f = 0 } $0 == p { f = 1 } { print } END { if (!f) print p }' "$conf" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$conf"; then
		return 0
	fi
	rm -f "$tmp" 2>/dev/null || true
	return 1
}

remove_sysupgrade_path() {
	local conf="$ROOT_DIR/etc/sysupgrade.conf" p="$1" tmp
	[ -f "$conf" ] || return 0
	[ "$DRY_RUN" = "1" ] && { printf '[dry-run] sysupgrade.conf -= %s\n' "$p"; return 0; }
	tmp="${conf}.tmp.$$"
	if awk -v p="$p" '$0 != p { print }' "$conf" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$conf"; then
		return 0
	fi
	rm -f "$tmp" 2>/dev/null || true
	return 1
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

restore_button_handler() {
	local btn="$1" dst rom_btn
	dst="$ROOT_DIR/etc/rc.button/$btn"
	rom_btn="$ROOT_DIR/rom/etc/rc.button/$btn"
	if [ -f "$dst" ] && grep -q "openwrt-owl" "$dst" 2>/dev/null; then
		if [ -f "${dst}.orig" ]; then
			run_cmd mv -f "${dst}.orig" "$dst"
			remove_sysupgrade_path "/etc/rc.button/${btn}.orig" || true
		elif [ -f "$rom_btn" ] && ! grep -q "openwrt-owl" "$rom_btn" 2>/dev/null; then
			atomic_install_file "$rom_btn" "$dst" 755
		else
			run_cmd rm -f "$dst"
		fi
		remove_sysupgrade_path "/etc/rc.button/${btn}" || true
	fi
}

do_install() {
	local free_kb min_kb=128 btn_target btn_list="" b s_daemon s_init s_uci s_btn s_notify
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

	atomic_install_file "$s_daemon" "$ROOT_DIR/usr/sbin/owld" 755
	atomic_install_file "$s_init" "$ROOT_DIR/etc/init.d/owl" 755

	if [ ! -f "$ROOT_DIR/etc/config/owl" ]; then
		atomic_install_file "$s_uci" "$ROOT_DIR/etc/config/owl" 600
	else
		echo "Preserving existing $ROOT_DIR/etc/config/owl"
	fi

	if [ "$BUTTON_EXPLICIT" = "0" ]; then
		local has_wps=0 has_rfkill=0
		[ -f "$ROOT_DIR/etc/rc.button/wps" ] && grep -q "openwrt-owl" "$ROOT_DIR/etc/rc.button/wps" 2>/dev/null && has_wps=1
		[ -f "$ROOT_DIR/etc/rc.button/rfkill" ] && grep -q "openwrt-owl" "$ROOT_DIR/etc/rc.button/rfkill" 2>/dev/null && has_rfkill=1
		if [ "$has_wps" = "1" ] && [ "$has_rfkill" = "1" ]; then
			BUTTON_NAME="both"
		elif [ "$has_wps" = "1" ]; then
			BUTTON_NAME="wps"
		elif [ "$has_rfkill" = "1" ]; then
			BUTTON_NAME="rfkill"
		fi
	fi

	btn_target="$(detect_button_name)"
	if [ "$btn_target" != "none" ]; then
		btn_list="$btn_target"
		[ "$btn_target" = "both" ] && btn_list="wps rfkill"
		for b in $btn_list; do
			local dst="$ROOT_DIR/etc/rc.button/$b"
			local rom_btn="$ROOT_DIR/rom/etc/rc.button/$b"
			if [ -f "$dst" ] && ! grep -q "openwrt-owl" "$dst" 2>/dev/null && [ ! -f "${dst}.orig" ]; then
				if files_equal "$dst" "$rom_btn"; then
					: # Matches read-only /rom stock handler; restore from /rom on uninstall instead of polluting sysupgrade.conf
				else
					atomic_install_file "$dst" "${dst}.orig" 755
					add_sysupgrade_path "/etc/rc.button/${b}.orig"
				fi
			fi
			atomic_install_file "$s_btn" "$dst" 755
			add_sysupgrade_path "/etc/rc.button/${b}"
		done
	fi
	for b in wps rfkill; do
		case " $btn_list " in
			*" $b "*) ;;
			*) restore_button_handler "$b" ;;
		esac
	done

	if [ "$NOTIFY_EXPLICIT" = "0" ] && [ -f "$ROOT_DIR/etc/owl.d/owl-notify.sh" ]; then
		WITH_NOTIFY=1
	fi

	if [ "$WITH_NOTIFY" = "1" ]; then
		s_notify="$(src_file "examples/owl-notify.sh" "owl-notify.sh")"
		atomic_install_file "$s_notify" "$ROOT_DIR/etc/owl.d/owl-notify.sh" 700
	fi

	add_sysupgrade_path "/usr/sbin/owld"
	add_sysupgrade_path "/etc/init.d/owl"
	add_sysupgrade_path "/etc/config/owl"
	add_sysupgrade_path "/etc/owl.d"

	if [ "$ENABLE_SVC" = "1" ] && [ -z "$ROOT_DIR" ]; then
		run_cmd /etc/init.d/owl enable
	fi

	echo "Installed openwrt-owl successfully (free_kb=${free_kb}, button=${btn_target}, notify=${WITH_NOTIFY})."
}

cleanup_notify_hook_wrapper() {
	local hf="$1" tmp mode
	[ -f "$hf" ] && [ ! -L "$hf" ] || return 0
	grep -qF '/etc/owl.d/owl-notify.sh event' "$hf" 2>/dev/null || return 0
	if [ "$DRY_RUN" = "1" ]; then
		printf '[dry-run] clean owl-notify.sh hook entry in %s\n' "$hf"
		return 0
	fi
	tmp="${hf}.tmp.$$"
	awk '
		/^[[:space:]]*#[[:space:]]*managed-by:[[:space:]]*openwrt-owl-notify[[:space:]]*$/ { next }
		/^[[:space:]]*\[ -x \/etc\/owl\.d\/owl-notify\.sh \] && \/etc\/owl\.d\/owl-notify\.sh event[[:space:]]*$/ { next }
		{ print }
	' "$hf" > "$tmp" || { rm -f "$tmp" 2>/dev/null || true; return 0; }
	if files_equal "$hf" "$tmp"; then
		rm -f "$tmp" 2>/dev/null || true
		return 0
	fi
	if ! awk '
		/^[[:space:]]*$/ { next }
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*exit([[:space:]]+0)?[[:space:]]*$/ { next }
		{ found = 1; exit }
		END { exit (found ? 0 : 1) }
	' "$tmp"; then
		rm -f "$tmp" "$hf" 2>/dev/null || true
	elif sh -n "$tmp" 2>/dev/null; then
		mode="$(ls -ln "$hf" 2>/dev/null | awk '
			NR == 1 && length($1) >= 10 {
				s = substr($1, 2, 9)
				m = 0
				for (i = 0; i < 3; i++) {
					d = 0
					if (substr(s, i*3+1, 1) == "r") d += 4
					if (substr(s, i*3+2, 1) == "w") d += 2
					c = substr(s, i*3+3, 1)
					if (c == "x" || c == "s" || c == "t") d += 1
					m = m * 10 + d
				}
				printf "%03d\n", m
				exit
			}
		')"
		case "$mode" in
			[0-7][0-7][0-7]) ;;
			*) mode="755" ;;
		esac
		chmod "$mode" "$tmp" 2>/dev/null || true
		mv -f "$tmp" "$hf"
	else
		rm -f "$tmp" 2>/dev/null || true
	fi
}

remove_managed_dhcp_hosts() {
	local removed=0 iter=0 sec idx list
	command -v uci >/dev/null 2>&1 || return 0
	if [ "$DRY_RUN" = "1" ]; then
		list="$(uci show dhcp 2>/dev/null | awk '
			/^dhcp\.[^.=]+=host$/ { s=$0; sub(/^dhcp\./,"",s); sub(/=host$/,"",s); is_host[s]=1 }
			/^dhcp\.[^.=]+\.owl_managed=/ {
				s=$0; sub(/^dhcp\./,"",s); sub(/\.owl_managed=.*$/,"",s)
				v=$0; sub(/^[^=]+=/,"",v); gsub("\047|\"","",v)
				if (v == "1") managed[s]=1
			}
			END { for (s in managed) if (s in is_host) print s }
		')"
		for sec in $list; do
			printf '[dry-run] uci delete dhcp.%s (owl_managed=1)\n' "$sec"
		done
		return 0
	fi
	while [ "$iter" -lt 50 ]; do
		sec="$(uci show dhcp 2>/dev/null | awk '
			/^dhcp\.[^.=]+=host$/ { s=$0; sub(/^dhcp\./,"",s); sub(/=host$/,"",s); is_host[s]=1 }
			/^dhcp\.[^.=]+\.owl_managed=/ {
				s=$0; sub(/^dhcp\./,"",s); sub(/\.owl_managed=.*$/,"",s)
				v=$0; sub(/^[^=]+=/,"",v); gsub("\047|\"","",v)
				if (v == "1") managed[s]=1
			}
			END { for (s in managed) if (s in is_host) { print s; exit } }
		')"
		[ -n "$sec" ] || break
		case "$sec" in
			@host\[*\])
				idx="${sec#@host\[}"
				idx="${idx%\]}"
				case "$idx" in
					''|*[!0-9]*) break ;;
				esac
				;;
			''|*[!A-Za-z0-9_-]*) break ;;
		esac
		uci delete "dhcp.${sec}" >/dev/null 2>&1 || break
		removed=$((removed + 1))
		iter=$((iter + 1))
	done
	if [ "$removed" -gt 0 ]; then
		uci commit dhcp >/dev/null 2>&1 || true
		if [ -z "$ROOT_DIR" ] && [ -x /etc/init.d/dnsmasq ]; then
			/etc/init.d/dnsmasq reload >/dev/null 2>&1 || /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
			sleep 1
			/etc/init.d/dnsmasq running >/dev/null 2>&1 || /etc/init.d/dnsmasq start >/dev/null 2>&1 || true
		fi
		echo "Removed ${removed} openwrt-owl managed Static DHCP host(s)."
	fi
}

do_uninstall() {
	local cur_cron new_cron tmp_cr
	if [ -z "$ROOT_DIR" ] && [ -x /etc/init.d/owl ]; then
		run_cmd /etc/init.d/owl stop || true
		run_cmd /etc/init.d/owl disable || true
	fi
	if [ -z "$ROOT_DIR" ] && [ -x /usr/sbin/owld ]; then
		run_cmd /usr/sbin/owld --restore || true
	fi

	# Remove openwrt-owl files first to reclaim ~80 KiB on /overlay before rewriting crontab/sysupgrade.conf
	run_cmd rm -f \
		"$ROOT_DIR/usr/sbin/owld" \
		"$ROOT_DIR/etc/init.d/owl" \
		"$ROOT_DIR/etc/config/owl" \
		"$ROOT_DIR/etc/owl.d/owl-notify.sh" \
		"$ROOT_DIR/etc/owl.d/notify.conf"
	run_cmd rm -rf "$ROOT_DIR/tmp/owl"

	for btn in wps rfkill; do
		restore_button_handler "$btn"
	done

	if [ -z "$ROOT_DIR" ] && command -v crontab >/dev/null 2>&1; then
		cur_cron="$(crontab -l 2>/dev/null || true)"
		case "$cur_cron" in
			*'owl-notify.sh heartbeat'*)
				if [ "$DRY_RUN" = "1" ]; then
					printf '[dry-run] crontab -= owl-notify.sh heartbeat\n'
				else
					new_cron="$(printf '%s\n' "$cur_cron" | grep -v 'owl-notify.sh heartbeat' || true)"
					if [ -n "$new_cron" ]; then
						printf '%s\n' "$new_cron" | crontab - 2>/dev/null || true
					else
						crontab -r 2>/dev/null || true
					fi
				fi
				;;
		esac
	elif [ -n "$ROOT_DIR" ] && [ -f "$ROOT_DIR/etc/crontabs/root" ] && grep -q 'owl-notify.sh heartbeat' "$ROOT_DIR/etc/crontabs/root" 2>/dev/null; then
		if [ "$DRY_RUN" = "1" ]; then
			printf '[dry-run] %s/etc/crontabs/root -= owl-notify.sh heartbeat\n' "$ROOT_DIR"
		else
			tmp_cr="$ROOT_DIR/etc/crontabs/root.tmp.$$"
			if awk 'index($0, "owl-notify.sh heartbeat") == 0 { print }' "$ROOT_DIR/etc/crontabs/root" > "$tmp_cr" && mv -f "$tmp_cr" "$ROOT_DIR/etc/crontabs/root"; then
				:
			else
				rm -f "$tmp_cr" 2>/dev/null || true
			fi
		fi
	fi

	cleanup_notify_hook_wrapper "$ROOT_DIR/etc/owl.d/owl-on.sh"
	cleanup_notify_hook_wrapper "$ROOT_DIR/etc/owl.d/owl-off.sh"

	remove_sysupgrade_path "/usr/sbin/owld" || true
	remove_sysupgrade_path "/etc/init.d/owl" || true
	remove_sysupgrade_path "/etc/config/owl" || true
	if [ -d "$ROOT_DIR/etc/owl.d" ] && [ -z "$(ls -A "$ROOT_DIR/etc/owl.d" 2>/dev/null || true)" ]; then
		run_cmd rmdir "$ROOT_DIR/etc/owl.d" 2>/dev/null || true
		remove_sysupgrade_path "/etc/owl.d" || true
	elif [ ! -d "$ROOT_DIR/etc/owl.d" ]; then
		remove_sysupgrade_path "/etc/owl.d" || true
	fi

	if [ "$REMOVE_DHCP" = "1" ] && { [ -z "$ROOT_DIR" ] || [ "${OWL_TEST_UCI:-0}" = "1" ]; }; then
		remove_managed_dhcp_hosts
	fi

	echo "Uninstalled openwrt-owl cleanly."
}

case "$ACTION" in
	install) do_install ;;
	uninstall) do_uninstall ;;
	*) usage >&2; exit 1 ;;
esac
