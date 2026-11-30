#!/bin/sh
# Example /etc/owl.d/owl-on.sh hook for heavy ARM/x86 routers.
# Copy to /etc/owl.d/owl-on.sh and chmod 755 if needed.
# NEVER stop critical DNS/network services (dnsmasq, AdGuardHome, network, firewall).

for svc in transmission minidlna samba4 ksmbd; do
	if [ -x "/etc/init.d/$svc" ] && /etc/init.d/"$svc" running 2>/dev/null; then
		/etc/init.d/"$svc" stop >/dev/null 2>&1 || true
		mkdir -p /tmp/owl
		printf '%s\n' "$svc" >> /tmp/owl/hooks_stopped_svcs
	fi
done

exit 0
