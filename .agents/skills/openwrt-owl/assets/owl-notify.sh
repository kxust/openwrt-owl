#!/bin/sh
# Optional zero-flash Telegram / Cloudflare Worker notifier for openwrt-owl.
# Usage:
#   /etc/owl.d/owl-notify.sh event      (invoked by owl-on.sh / owl-off.sh)
#   /etc/owl.d/owl-notify.sh heartbeat  (invoked every 5 min by crond in cloudflare mode)
#   /etc/owl.d/owl-notify.sh test       (manual one-shot delivery test)
#
# Reads /etc/owl.d/notify.conf (must be root-owned and chmod 600).
# All runtime files stay in RAM (/tmp/owl); strict TLS verification is always enforced.

set -u
umask 077

STATE_DIR="${OWL_STATE_DIR:-/tmp/owl}"
[ "$STATE_DIR" != "/" ] && STATE_DIR="${STATE_DIR%/}"
CONF="${OWL_NOTIFY_CONF:-/etc/owl.d/notify.conf}"
PROC_HOSTNAME="${OWL_PROC_HOSTNAME:-/proc/sys/kernel/hostname}"
PROC_UPTIME="${OWL_PROC_UPTIME:-/proc/uptime}"
SYNC_MODE="${OWL_NOTIFY_SYNC:-0}"
ACTION="${1:-event}"

IS_ROOT=0
[ "$(id -u 2>/dev/null)" = "0" ] && IS_ROOT=1

NOTIFY_MODE="off"
NOTIFY_LANG="en"
ROUTER_NAME=""
TG_BOT_TOKEN=""
TG_CHAT_IDS=""
TG_THREAD_ID=""
TG_NOTIFY_MANUAL="0"
CF_WORKER_URL=""
ROUTER_SECRET=""
UC_HAS_HDR=""
EVENT_GEN=""

log_warn() {
	logger -t owl-notify -p daemon.warn "$*" 2>/dev/null || true
	[ "$SYNC_MODE" = "1" ] && printf 'owl-notify: %s\n' "$*" >&2 || true
}

is_uint() {
	case "$1" in
		''|*[!0-9]*) return 1 ;;
		*) return 0 ;;
	esac
}

is_valid_chat_id() {
	case "$1" in
		''|-|*[!0-9-]*|*-*)
			case "$1" in
				-[0-9]*)
					case "${1#-}" in
						''|*[!0-9]*) return 1 ;;
						*) return 0 ;;
					esac
					;;
				*) return 1 ;;
			esac
			;;
		*) return 0 ;;
	esac
}

is_valid_bot_token() {
	case "$1" in
		[0-9]*:[A-Za-z0-9_-]*)
			case "$1" in
				*[!A-Za-z0-9_:-]*|*:*:*) return 1 ;;
				*) return 0 ;;
			esac
			;;
		*) return 1 ;;
	esac
}

is_valid_https_url() {
	case "$1" in
		https://[A-Za-z0-9._-]*)
			case "$1" in
				*[!A-Za-z0-9._:/-]*) return 1 ;;
				*) return 0 ;;
			esac
			;;
		*) return 1 ;;
	esac
}

is_valid_secret() {
	case "$1" in
		''|*[!A-Za-z0-9._-]*) return 1 ;;
		*) [ "${#1}" -ge 16 ] ;;
	esac
}

clean_router_name() {
	printf '%s' "${1:-}" | tr -cd 'A-Za-z0-9 ._-' | cut -c1-40
}

urlencode_form() {
	awk '
		{
			s = $0
			gsub(/%/, "%25", s)
			gsub(/\+/, "%2B", s)
			gsub(/&/, "%26", s)
			gsub(/=/, "%3D", s)
			gsub(/#/, "%23", s)
			gsub(/\?/, "%3F", s)
			gsub(/ /, "%20", s)
			if (NR > 1) printf "%s", "%0A"
			printf "%s", s
		}
	'
}

_state_dir_ok() {
	[ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] || return 1
	if [ "$IS_ROOT" = "1" ]; then
		ls -ldn "$STATE_DIR" 2>/dev/null | awk 'NR==1 { seen=1; exit ($3 == 0 ? 0 : 1) } END { if (!seen) exit 1 }' || return 1
	fi
	return 0
}

ensure_state_dir() {
	local parent
	if [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ]; then
		if ! _state_dir_ok; then
			if [ -L "$STATE_DIR" ] || [ ! -d "$STATE_DIR" ]; then
				rm -f "$STATE_DIR" 2>/dev/null || return 1
			else
				rm -rf "$STATE_DIR" 2>/dev/null || return 1
			fi
		fi
	fi
	if ! _state_dir_ok; then
		parent="${STATE_DIR%/*}"
		if [ -n "$parent" ] && [ "$parent" != "$STATE_DIR" ] && [ ! -d "$parent" ]; then
			mkdir -p "$parent" 2>/dev/null || return 1
		fi
		mkdir -m 700 "$STATE_DIR" 2>/dev/null || return 1
	fi
	_state_dir_ok || return 1
	chmod 700 "$STATE_DIR" 2>/dev/null || true
	_state_dir_ok
}

load_notify_conf() {
	local line k v cr tab sq dq
	[ -f "$CONF" ] && [ ! -L "$CONF" ] && [ -r "$CONF" ] || return 1
	if ! ls -ln "$CONF" 2>/dev/null | awk -v root="$IS_ROOT" -v strict="${OWL_STRICT_PERMS:-0}" '
		NR == 1 {
			seen = 1
			if (substr($1, 9, 1) == "w") exit 1
			if (root == 1 || strict == 1) {
				if (substr($1, 5, 6) != "------") exit 1
				if (root == 1 && $3 != 0) exit 1
			}
			exit 0
		}
		END { if (!seen) exit 1 }
	'; then
		log_warn "Refusing to read $CONF (must be root-owned and chmod 600)"
		return 1
	fi

	cr="$(printf '\r')"
	tab="$(printf '\t')"
	sq="'"
	dq='"'
	while IFS= read -r line || [ -n "$line" ]; do
		line="${line%"$cr"}"
		while :; do
			case "$line" in
				' '*|"$tab"*) line="${line#?}" ;;
				*) break ;;
			esac
		done
		case "$line" in
			''|'#'*) continue ;;
			*=*)
				k="${line%%=*}"
				v="${line#*=}"
				while :; do
					case "$k" in
						*' '|*"$tab") k="${k%?}" ;;
						*) break ;;
					esac
				done
				while :; do
					case "$v" in
						' '*|"$tab"*) v="${v#?}" ;;
						*) break ;;
					esac
				done
				case "$v" in
					"$sq"*)
						v="${v#?}"
						case "$v" in
							*"$sq"*) v="${v%%"$sq"*}" ;;
						esac
						;;
					"$dq"*)
						v="${v#?}"
						case "$v" in
							*"$dq"*) v="${v%%"$dq"*}" ;;
						esac
						;;
					*)
						v="${v%%#*}"
						while :; do
							case "$v" in
								*' '|*"$tab") v="${v%?}" ;;
								*) break ;;
							esac
						done
						;;
				esac
				case "$k" in
					NOTIFY_MODE) NOTIFY_MODE="$v" ;;
					NOTIFY_LANG) NOTIFY_LANG="$v" ;;
					ROUTER_NAME) ROUTER_NAME="$v" ;;
					TG_BOT_TOKEN) TG_BOT_TOKEN="$v" ;;
					TG_CHAT_IDS) TG_CHAT_IDS="$v" ;;
					TG_THREAD_ID) TG_THREAD_ID="$v" ;;
					TG_NOTIFY_MANUAL) TG_NOTIFY_MANUAL="$v" ;;
					CF_WORKER_URL) CF_WORKER_URL="$v" ;;
					ROUTER_SECRET) ROUTER_SECRET="$v" ;;
				esac
				;;
		esac
	done < "$CONF"
	return 0
}

wait_for_ntp_clock() {
	local i=0 yr
	[ "$SYNC_MODE" = "1" ] && return 0
	while [ "$i" -lt 6 ]; do
		yr="$(date +%Y 2>/dev/null || echo 1970)"
		is_uint "$yr" && [ "$yr" -ge 2025 ] && return 0
		sleep 5
		i=$((i + 1))
	done
	return 0
}

mono_sec() {
	local up="" _rest=""
	if [ -r "$PROC_UPTIME" ]; then
		IFS='. ' read -r up _rest < "$PROC_UPTIME" 2>/dev/null || up=""
		if is_uint "$up"; then
			printf 'up:%s\n' "$up"
			return 0
		fi
	fi
	up="$(date +%s 2>/dev/null || echo 0)"
	is_uint "$up" || up=0
	printf 'ep:%s\n' "$up"
}

format_duration() {
	local sec="$1" h m
	is_uint "$sec" || { printf ''; return 0; }
	h=$((sec / 3600))
	m=$(((sec % 3600) / 60))
	if [ "$NOTIFY_LANG" = "uk" ]; then
		if [ "$h" -gt 0 ]; then
			printf '%d год %d хв' "$h" "$m"
		elif [ "$m" -gt 0 ]; then
			printf '%d хв' "$m"
		else
			printf '%d с' "$sec"
		fi
	else
		if [ "$h" -gt 0 ]; then
			printf '%dh %dm' "$h" "$m"
		elif [ "$m" -gt 0 ]; then
			printf '%dm' "$m"
		else
			printf '%ds' "$sec"
		fi
	fi
}

uclient_supports_header() {
	if [ -z "$UC_HAS_HDR" ]; then
		if uclient-fetch --help 2>&1 | grep -q -- '--header'; then
			UC_HAS_HDR=1
		else
			UC_HAS_HDR=0
		fi
	fi
	[ "$UC_HAS_HDR" = "1" ]
}

make_post_file() {
	local f i=0
	if command -v mktemp >/dev/null 2>&1; then
		f="$(mktemp "$STATE_DIR/.post.XXXXXX" 2>/dev/null)" && [ -n "$f" ] && { printf '%s\n' "$f"; return 0; }
	fi
	while [ "$i" -lt 20 ]; do
		f="$STATE_DIR/.post.$$.$i"
		if ( set -C; : > "$f" ) 2>/dev/null; then
			printf '%s\n' "$f"
			return 0
		fi
		i=$((i + 1))
	done
	return 1
}

is_superseded() {
	[ -n "$EVENT_GEN" ] || return 1
	[ "$(cat "$STATE_DIR/notify_event.gen" 2>/dev/null || true)" != "$EVENT_GEN" ]
}

kill_prev_event_pid() {
	local pidfile="$1" old_pid cmd
	[ -f "$pidfile" ] || return 0
	old_pid="$(cat "$pidfile" 2>/dev/null || true)"
	is_uint "$old_pid" && [ "$old_pid" -gt 1 ] || return 0
	if [ -r "/proc/$old_pid/cmdline" ]; then
		cmd="$(tr '\0' ' ' < "/proc/$old_pid/cmdline" 2>/dev/null || true)"
		case "$cmd" in
			*owl-notify*) kill "$old_pid" 2>/dev/null || true ;;
		esac
	fi
}

uclient_has_tls() {
	if [ -n "${OWL_UCLIENT_TLS:-}" ]; then
		[ "$OWL_UCLIENT_TLS" = "1" ]
		return $?
	fi
	if [ -r /etc/openwrt_release ]; then
		[ -e /lib/libustream-ssl.so ] || [ -e /usr/lib/libustream-ssl.so ]
		return $?
	fi
	return 0
}

http_post() {
	local url="$1" body="$2" bearer="${3:-}" body_file rc=1
	ensure_state_dir || return 1
	body_file="$(make_post_file)" || return 1
	printf '%s' "$body" > "$body_file" || { rm -f "$body_file" 2>/dev/null || true; return 1; }

	if command -v uclient-fetch >/dev/null 2>&1 && uclient_has_tls; then
		if [ -n "$bearer" ]; then
			if uclient_supports_header; then
				uclient-fetch -q -T 8 --header="Authorization: Bearer $bearer" --post-file="$body_file" -O /dev/null "$url" >/dev/null 2>&1 && rc=0
			else
				# Fallback for older OpenWrt 22.03 uclient-fetch without --header (still inside TLS POST body, never URL)
				printf '%s&token=%s' "$body" "$(printf '%s' "$bearer" | urlencode_form)" > "$body_file"
				uclient-fetch -q -T 8 --post-file="$body_file" -O /dev/null "$url" >/dev/null 2>&1 && rc=0
			fi
		else
			uclient-fetch -q -T 8 --post-file="$body_file" -O /dev/null "$url" >/dev/null 2>&1 && rc=0
		fi
	elif command -v curl >/dev/null 2>&1; then
		# Pass URL and Authorization header via stdin (-K -) so secrets never appear in /proc/<pid>/cmdline
		if [ -n "$bearer" ]; then
			printf 'url = "%s"\nheader = "Authorization: Bearer %s"\n' "$url" "$bearer" | \
				curl -fsS --max-time 8 -K - --data-binary "@$body_file" -o /dev/null >/dev/null 2>&1 && rc=0
		else
			printf 'url = "%s"\n' "$url" | \
				curl -fsS --max-time 8 -K - --data-binary "@$body_file" -o /dev/null >/dev/null 2>&1 && rc=0
		fi
	else
		log_warn "No HTTPS-capable client (uclient-fetch with libustream-ssl or curl) found"
	fi

	rm -f "$body_file" 2>/dev/null || true
	return "$rc"
}

send_direct_telegram() {
	local msg="$1" retries="${2:-1}" enc_msg cid body url attempt pending="" failed chat_ids
	is_valid_bot_token "$TG_BOT_TOKEN" || { log_warn "Invalid TG_BOT_TOKEN format"; return 1; }
	chat_ids="$(printf '%s' "$TG_CHAT_IDS" | tr ',' ' ')"
	set -f
	for cid in $chat_ids; do
		is_valid_chat_id "$cid" && pending="${pending:+$pending }$cid"
	done
	set +f
	[ -n "$pending" ] || { log_warn "Empty or invalid TG_CHAT_IDS"; return 1; }
	enc_msg="$(printf '%s' "$msg" | urlencode_form)"
	url="https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage"

	wait_for_ntp_clock
	attempt=0
	while [ "$attempt" -le "$retries" ]; do
		is_superseded && return 0
		failed=""
		for cid in $pending; do
			is_superseded && return 0
			body="chat_id=${cid}&disable_web_page_preview=true&text=${enc_msg}"
			case "$cid" in
				-100*)
					if is_uint "$TG_THREAD_ID" && [ "$TG_THREAD_ID" -gt 0 ]; then
						body="${body}&message_thread_id=${TG_THREAD_ID}"
					fi
					;;
			esac
			if ! http_post "$url" "$body" ""; then
				failed="${failed:+$failed }$cid"
			fi
		done
		[ -z "$failed" ] && return 0
		pending="$failed"
		attempt=$((attempt + 1))
		[ "$attempt" -le "$retries" ] && [ "$SYNC_MODE" != "1" ] && sleep $((attempt * 10))
	done
	log_warn "Telegram sendMessage delivery failed (check TG_BOT_TOKEN, TG_CHAT_IDS, TLS, or WAN)"
	return 1
}

send_cloudflare() {
	local endpoint="$1" body="$2" retries="${3:-1}" base url attempt send_ts payload
	is_valid_https_url "$CF_WORKER_URL" || { log_warn "Invalid CF_WORKER_URL (must be https://)"; return 1; }
	is_valid_secret "$ROUTER_SECRET" || { log_warn "Invalid ROUTER_SECRET (min 16 safe chars)"; return 1; }
	base="${CF_WORKER_URL%/}"
	url="${base}/${endpoint}"

	wait_for_ntp_clock
	payload="$body"
	if [ "$endpoint" = "event" ]; then
		send_ts="$(date +%s 2>/dev/null || echo 0)"
		is_uint "$send_ts" || send_ts=0
		payload="${body}&ts=${send_ts}"
	fi
	attempt=0
	while [ "$attempt" -le "$retries" ]; do
		is_superseded && return 0
		if http_post "$url" "$payload" "$ROUTER_SECRET"; then
			return 0
		fi
		attempt=$((attempt + 1))
		[ "$attempt" -le "$retries" ] && [ "$SYNC_MODE" != "1" ] && sleep $((attempt * 10))
	done
	log_warn "Cloudflare Worker /${endpoint} delivery failed (check CF_WORKER_URL, ROUTER_SECRET, TLS, or WAN)"
	return 1
}

dispatch_bg() {
	local pidfile="$1"
	shift
	if [ "$SYNC_MODE" = "1" ]; then
		"$@"
		return $?
	fi
	if [ -n "$pidfile" ]; then
		ensure_state_dir || true
		kill_prev_event_pid "$pidfile"
		(
			trap '' HUP
			"$@"
			if [ -n "$EVENT_GEN" ] && [ "$(cat "$STATE_DIR/notify_event.gen" 2>/dev/null || true)" = "$EVENT_GEN" ]; then
				rm -f "$pidfile" 2>/dev/null || true
			fi
		) </dev/null >/dev/null 2>&1 &
		printf '%s\n' "$!" > "$pidfile" 2>/dev/null || true
	else
		( trap '' HUP; "$@" ) </dev/null >/dev/null 2>&1 &
	fi
}

load_notify_conf || { [ "$SYNC_MODE" = "1" ] && exit 1; exit 0; }
case "$NOTIFY_MODE" in
	telegram|cloudflare) ;;
	*)
		[ "$SYNC_MODE" = "1" ] && { log_warn "Unsupported or disabled NOTIFY_MODE='$NOTIFY_MODE'"; exit 1; }
		exit 0
		;;
esac

if [ -z "$ROUTER_NAME" ]; then
	if [ -r "$PROC_HOSTNAME" ]; then
		IFS= read -r ROUTER_NAME < "$PROC_HOSTNAME" 2>/dev/null || ROUTER_NAME=""
		case "$ROUTER_NAME" in
			''|'(none)'|localhost) ROUTER_NAME="" ;;
		esac
	fi
	if [ -z "$ROUTER_NAME" ]; then
		ROUTER_NAME="$(uci -q get system.@system[0].hostname 2>/dev/null || hostname 2>/dev/null || echo OpenWrt)"
	fi
fi
ROUTER_NAME="$(clean_router_name "$ROUTER_NAME")"
[ -n "$ROUTER_NAME" ] || ROUTER_NAME="OpenWrt"

OUTAGE_SINCE="$STATE_DIR/outage_since"
NOW_TS="$(date +%s 2>/dev/null || echo 0)"
is_uint "$NOW_TS" || NOW_TS=0

if [ "$ACTION" = "heartbeat" ]; then
	[ "$NOTIFY_MODE" = "cloudflare" ] || exit 0
	cur_st="$(cat "$STATE_DIR/state" 2>/dev/null || echo NORMAL)"
	cur_ovr="$(cat "$STATE_DIR/override" 2>/dev/null || echo AUTO)"
	live_grid="$(cat "$STATE_DIR/grid" 2>/dev/null || true)"
	case "$cur_st" in
		NORMAL|OWL_STAGE1|OWL_STAGE2) ;;
		*) cur_st="NORMAL" ;;
	esac
	case "$cur_ovr" in
		AUTO|FORCE_OWL|FORCE_NORMAL) ;;
		*) cur_ovr="AUTO" ;;
	esac
	grid="unknown"
	case "$live_grid" in
		ONLINE) grid="online" ;;
		OFFLINE) grid="offline" ;;
		UNKNOWN) grid="unknown" ;;
		*)
			case "$cur_st:$cur_ovr" in
				OWL_STAGE1:AUTO|OWL_STAGE2:AUTO) grid="offline" ;;
				*:FORCE_NORMAL|*:FORCE_OWL)
					ovr_g="$(cat "$STATE_DIR/override_grid" 2>/dev/null || true)"
					case "$ovr_g" in
						OFFLINE) grid="offline" ;;
						ONLINE) grid="online" ;;
					esac
					;;
			esac
			;;
	esac
	enc_r="$(printf '%s' "$ROUTER_NAME" | urlencode_form)"
	hb_body="grid=${grid}&state=${cur_st}&override=${cur_ovr}&router=${enc_r}"
	rc=0
	dispatch_bg "" send_cloudflare "heartbeat" "$hb_body" 0 || rc=$?
	[ "$SYNC_MODE" = "1" ] && exit "$rc"
	exit 0
fi

EV="${OWL_EVENT:-on}"
REASON="${OWL_REASON:-outage}"
PROF="${OWL_PROFILE:-unknown}"
case "$EV" in
	on|off) ;;
	*) EV="on" ;;
esac
case "$PROF" in
	comfort|smart|aggressive|unknown) ;;
	*) PROF="unknown" ;;
esac
if [ "$ACTION" = "test" ]; then
	EV="on"
	REASON="test"
fi

case "$REASON" in
	shutdown|restore) exit 0 ;;
	manual) [ "$TG_NOTIFY_MANUAL" = "1" ] || exit 0 ;;
	outage|recovery|test) ;;
	*) exit 0 ;;
esac

DUR_SEC=0
DUR_TXT=""
if [ "$EV" = "on" ] && [ "$REASON" = "outage" ]; then
	ensure_state_dir && printf '%s\n' "$(mono_sec)" > "$OUTAGE_SINCE"
elif [ "$EV" = "off" ] && [ "$REASON" = "recovery" ]; then
	if [ -f "$OUTAGE_SINCE" ]; then
		start_raw="$(cat "$OUTAGE_SINCE" 2>/dev/null || true)"
		rm -f "$OUTAGE_SINCE" 2>/dev/null || true
		now_raw="$(mono_sec)"
		start_tag="${start_raw%%:*}"; start_val="${start_raw#*:}"
		now_tag="${now_raw%%:*}"; now_val="${now_raw#*:}"
		if [ "$start_tag" = "$start_raw" ]; then
			start_tag="ep"; start_val="$start_raw"
		fi
		if [ "$start_tag" = "$now_tag" ] && is_uint "$start_val" && is_uint "$now_val" && [ "$now_val" -ge "$start_val" ]; then
			if [ "$start_tag" != "ep" ] || [ "$start_val" -gt 0 ]; then
				DUR_SEC=$((now_val - start_val))
				DUR_TXT="$(format_duration "$DUR_SEC")"
			fi
		fi
	fi
fi

EVENT_PIDFILE=""
if [ "$ACTION" = "event" ] && ensure_state_dir; then
	EVENT_GEN="${NOW_TS}.$$"
	printf '%s\n' "$EVENT_GEN" > "$STATE_DIR/notify_event.gen" 2>/dev/null || EVENT_GEN=""
	[ -n "$EVENT_GEN" ] && EVENT_PIDFILE="$STATE_DIR/notify_event.pid"
fi

rc=0
if [ "$NOTIFY_MODE" = "telegram" ]; then
	MSG=""
	RETRIES=1
	if [ "$NOTIFY_LANG" = "uk" ]; then
		case "$EV:$REASON" in
			on:outage)    MSG="⚡ ${ROUTER_NAME}: Світло зникло (230 В). Режим економії (${PROF}) активовано." ;;
			off:recovery)
				MSG="✅ ${ROUTER_NAME}: Світло повернулося (230 В). Звичайний режим відновлено."
				[ -n "$DUR_TXT" ] && MSG="${MSG}
Не було світла: ${DUR_TXT}."
				RETRIES=2
				;;
			on:manual)    MSG="🔘 ${ROUTER_NAME}: Увімкнено ручний режим економії (${PROF})." ;;
			off:manual)   MSG="🔘 ${ROUTER_NAME}: Ручний режим економії вимкнено." ;;
			*:test)       MSG="🧪 ${ROUTER_NAME}: Тестове сповіщення openwrt-owl (профіль: ${PROF})." ;;
		esac
	else
		case "$EV:$REASON" in
			on:outage)    MSG="⚡ ${ROUTER_NAME}: Mains power lost (230V). Low-power mode (${PROF}) active." ;;
			off:recovery)
				MSG="✅ ${ROUTER_NAME}: Mains power restored (230V). Normal mode restored."
				[ -n "$DUR_TXT" ] && MSG="${MSG}
Outage duration: ${DUR_TXT}."
				RETRIES=2
				;;
			on:manual)    MSG="🔘 ${ROUTER_NAME}: Manual low-power mode enabled (${PROF})." ;;
			off:manual)   MSG="🔘 ${ROUTER_NAME}: Manual low-power mode disabled." ;;
			*:test)       MSG="🧪 ${ROUTER_NAME}: openwrt-owl test notification (profile: ${PROF})." ;;
		esac
	fi
	if [ -n "$MSG" ]; then
		dispatch_bg "$EVENT_PIDFILE" send_direct_telegram "$MSG" "$RETRIES" || rc=$?
	fi
elif [ "$NOTIFY_MODE" = "cloudflare" ]; then
	RETRIES=1
	[ "$REASON" = "recovery" ] && RETRIES=2
	enc_r="$(printf '%s' "$ROUTER_NAME" | urlencode_form)"
	ev_body="event=${EV}&reason=${REASON}&profile=${PROF}&duration_sec=${DUR_SEC}&router=${enc_r}"
	dispatch_bg "$EVENT_PIDFILE" send_cloudflare "event" "$ev_body" "$RETRIES" || rc=$?
fi

[ "$SYNC_MODE" = "1" ] && exit "$rc"
exit 0
