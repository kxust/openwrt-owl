#!/bin/sh
# Example /etc/owl.d/owl-off.sh hook for heavy ARM/x86 routers.
# Restarts services paused by owl-on.sh when 230V grid power returns.

STATE_DIR="${OWL_STATE_DIR:-/tmp/owl}"
LIST="$STATE_DIR/hooks_stopped_svcs"
[ -f "$LIST" ] && [ ! -L "$LIST" ] || exit 0

while IFS= read -r svc; do
	case "$svc" in
		''|*[!A-Za-z0-9_-]*) continue ;;
	esac
	[ -x "/etc/init.d/$svc" ] && /etc/init.d/"$svc" start >/dev/null 2>&1 || true
done < "$LIST"

rm -f "$LIST"
exit 0
