#!/bin/sh
# Example /etc/owl.d/owl-off.sh hook for heavy ARM/x86 routers.
# Restarts services paused by owl-on.sh when 230V grid power returns.

LIST="/tmp/owl/hooks_stopped_svcs"
[ -f "$LIST" ] || exit 0

while IFS= read -r svc; do
	[ -n "$svc" ] && [ -x "/etc/init.d/$svc" ] && /etc/init.d/"$svc" start >/dev/null 2>&1 || true
done < "$LIST"

rm -f "$LIST"
exit 0
