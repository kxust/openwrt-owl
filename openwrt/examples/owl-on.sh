#!/bin/sh
# Example /etc/owl.d/owl-on.sh hook for heavy ARM/x86 routers.
# Copy to /etc/owl.d/owl-on.sh and chmod 755 if needed.
# NEVER stop critical DNS/network services (dnsmasq, AdGuardHome, network, firewall).

umask 077
STATE_DIR="${OWL_STATE_DIR:-/tmp/owl}"
[ "$STATE_DIR" != "/" ] && STATE_DIR="${STATE_DIR%/}"
LIST="$STATE_DIR/hooks_stopped_svcs"
IS_ROOT=0
[ "$(id -u 2>/dev/null)" = "0" ] && IS_ROOT=1

_state_dir_ok() {
	[ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] || return 1
	if [ "$IS_ROOT" = "1" ]; then
		ls -ldn "$STATE_DIR" 2>/dev/null | awk 'NR==1 { seen=1; exit ($3 == 0 ? 0 : 1) } END { if (!seen) exit 1 }' || return 1
	fi
	return 0
}

for svc in transmission minidlna samba4 ksmbd; do
	if [ -x "/etc/init.d/$svc" ] && /etc/init.d/"$svc" running 2>/dev/null; then
		/etc/init.d/"$svc" stop >/dev/null 2>&1 || true
		if [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ]; then
			if ! _state_dir_ok; then
				if [ -L "$STATE_DIR" ] || [ ! -d "$STATE_DIR" ]; then
					rm -f "$STATE_DIR" 2>/dev/null || exit 1
				else
					rm -rf "$STATE_DIR" 2>/dev/null || exit 1
				fi
			fi
		fi
		if ! _state_dir_ok; then
			_parent="${STATE_DIR%/*}"
			if [ -n "$_parent" ] && [ "$_parent" != "$STATE_DIR" ] && [ ! -d "$_parent" ]; then
				mkdir -p "$_parent" 2>/dev/null || exit 1
			fi
			mkdir -m 700 "$STATE_DIR" 2>/dev/null || exit 1
		fi
		_state_dir_ok || exit 1
		chmod 700 "$STATE_DIR" 2>/dev/null || true
		_state_dir_ok || exit 1
		[ ! -L "$LIST" ] || rm -f "$LIST" 2>/dev/null || exit 1
		if [ ! -f "$LIST" ] || ! grep -qxF "$svc" "$LIST" 2>/dev/null; then
			printf '%s\n' "$svc" >> "$LIST"
		fi
	fi
done

exit 0
