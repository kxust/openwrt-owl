#!/bin/sh
# Example /etc/owl.d/owl-on.sh hook for heavy ARM/x86 routers.
# Copy to /etc/owl.d/owl-on.sh and chmod 755 if needed.
# NEVER stop critical DNS/network services (dnsmasq, AdGuardHome, network, firewall).

umask 077
STATE_DIR="${OWL_STATE_DIR:-/tmp/owl}"
LIST="$STATE_DIR/hooks_stopped_svcs"

for svc in transmission minidlna samba4 ksmbd; do
	if [ -x "/etc/init.d/$svc" ] && /etc/init.d/"$svc" running 2>/dev/null; then
		/etc/init.d/"$svc" stop >/dev/null 2>&1 || true
		[ -L "$STATE_DIR" ] && exit 1
		mkdir -p "$STATE_DIR"
		chmod 700 "$STATE_DIR" 2>/dev/null || true
		if [ ! -f "$LIST" ] || ! grep -qxF "$svc" "$LIST" 2>/dev/null; then
			printf '%s\n' "$svc" >> "$LIST"
		fi
	fi
done

exit 0
