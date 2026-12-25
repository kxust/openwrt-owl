#!/bin/sh
# Example /etc/owl.d/owl-off.sh hook for heavy ARM/x86 routers.
# Restarts services paused by owl-on.sh when 230V grid power returns.
# Note: place any notification call (e.g. /etc/owl.d/owl-notify.sh event) at the top,
# before conditional checks, so alerts fire even when no services were stopped.

STATE_DIR="${OWL_STATE_DIR:-/tmp/owl}"
LIST="$STATE_DIR/hooks_stopped_svcs"
if [ -f "$LIST" ] && [ ! -L "$LIST" ]; then
	while IFS= read -r svc; do
		case "$svc" in
			''|*[!A-Za-z0-9_-]*) continue ;;
		esac
		[ -x "/etc/init.d/$svc" ] && /etc/init.d/"$svc" start >/dev/null 2>&1 || true
	done < "$LIST"
	rm -f "$LIST"
fi

exit 0
