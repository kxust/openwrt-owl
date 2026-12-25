#!/bin/sh
# Read-only OpenWrt router discovery & canary validator for openwrt-owl.
# Usage:
#   sh probe_router.sh [--askpass] root@192.168.1.1 [canary_ip1 canary_ip2 ...]
#   sh probe_router.sh --local [canary_ip1 canary_ip2 ...]

set -eu

USE_ASKPASS=0
if [ "${1:-}" = "--askpass" ]; then
	USE_ASKPASS=1
	shift
fi

if [ "$#" -lt 1 ]; then
	echo "Usage: $0 [--askpass] <ssh-target|--local> [canary_ip ...]" >&2
	exit 1
fi

TARGET="$1"
shift

emit_probe_script() {
	cat <<'REMOTE_EOF'
#!/bin/sh
SYS_LEDS="${OWL_SYS_LEDS:-/sys/class/leds}"
DT_ROOT="${OWL_DT_ROOT:-/proc/device-tree}"
SYS_NET="${OWL_SYS_NET:-/sys/class/net}"
SYS_CPUFREQ="${OWL_SYS_CPUFREQ:-/sys/devices/system/cpu/cpufreq}"
SYS_HWMON="${OWL_SYS_HWMON:-/sys/class/hwmon}"
SYS_USB="${OWL_SYS_USB:-/sys/bus/usb/devices}"
ETC_DIR="${OWL_ETC_DIR:-/etc}"
STATE_DIR="${OWL_STATE_DIR:-/tmp/owl}"
DHCP_LEASES="${OWL_DHCP_LEASES:-/tmp/dhcp.leases}"
JSHN_SH="${OWL_JSHN_SH:-/usr/share/libubox/jshn.sh}"
FUNCTIONS_SH="${OWL_FUNCTIONS_SH:-/lib/functions.sh}"

clean_host() {
	printf '%s' "${1:-}" | tr -cd 'A-Za-z0-9._-' | cut -c1-63
}

clean_label() {
	printf '%s' "${1:-}" | tr -cd 'A-Za-z0-9 _.+@:()-' | cut -c1-64
}

ssid_hash() {
	[ -n "${1:-}" ] || { printf 'none\n'; return 0; }
	if command -v md5sum >/dev/null 2>&1; then
		printf '%s' "$1" | md5sum 2>/dev/null | cut -c1-8
	elif command -v sha256sum >/dev/null 2>&1; then
		printf '%s' "$1" | sha256sum 2>/dev/null | cut -c1-8
	elif command -v cksum >/dev/null 2>&1; then
		printf '%s' "$1" | cksum 2>/dev/null | awk '{print $1}'
	else
		printf 'none\n'
	fi
}

resolve_bridge_port() {
	local tip="$1" br="$2" mac="" p="" pno="" d phex
	[ -n "$tip" ] && [ -n "$br" ] && command -v ip >/dev/null 2>&1 || return 0
	mac="$(ip neigh show "$tip" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}')"
	case "$mac" in
		[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) ;;
		*) return 0 ;;
	esac
	if command -v bridge >/dev/null 2>&1; then
		p="$(bridge fdb show 2>/dev/null | awk -v m="$mac" -v br="$br" '
			tolower($1) == m && $0 !~ / permanent/ && $0 !~ / self/ {
				hm = 0; om = 0; dv = ""
				for (i = 2; i <= NF; i++) {
					if ($i == "master") { hm = 1; if ($(i + 1) == br) om = 1 }
					else if ($i == "dev") dv = $(i + 1)
				}
				if ((!hm || om) && dv != "") { print dv; exit }
			}
		')"
	fi
	if [ -z "$p" ] && command -v brctl >/dev/null 2>&1 && [ -d "$SYS_NET/$br/brif" ]; then
		pno="$(brctl showmacs "$br" 2>/dev/null | awk -v m="$mac" 'tolower($2) == m && $3 != "yes" { print $1; exit }')"
		case "$pno" in
			''|*[!0-9]*) ;;
			*)
				for d in "$SYS_NET/$br/brif"/*; do
					[ -r "$d/port_no" ] || continue
					phex="$(cat "$d/port_no" 2>/dev/null || true)"
					if [ -n "$phex" ] && [ "$(printf '%d' "$phex" 2>/dev/null || echo -1)" = "$pno" ]; then
						p="$(basename "$d")"
						break
					fi
				done
				;;
		esac
	fi
	case "$p" in
		''|*[!A-Za-z0-9_.:@-]*) ;;
		*) printf '%s\n' "$p" ;;
	esac
}

echo "=== [SYSTEM] ==="
if command -v ubus >/dev/null 2>&1; then
	ubus call system board 2>/dev/null || true
fi
[ -r "$ETC_DIR/openwrt_release" ] && cat "$ETC_DIR/openwrt_release" 2>/dev/null || true
if command -v apk >/dev/null 2>&1; then
	echo "pkg_manager=apk"
elif command -v opkg >/dev/null 2>&1; then
	echo "pkg_manager=opkg"
else
	echo "pkg_manager=none"
fi

missing_deps=""
for bin in ubus uci awk ping ip; do
	command -v "$bin" >/dev/null 2>&1 || missing_deps="$missing_deps $bin"
done
[ -r "$FUNCTIONS_SH" ] || missing_deps="$missing_deps functions.sh"
[ -r "$JSHN_SH" ] || missing_deps="$missing_deps jshn.sh"
ubus_wl=0
if command -v ubus >/dev/null 2>&1 && ubus list network.wireless >/dev/null 2>&1; then
	ubus_wl=1
fi
wifi_cli="none"
if command -v iw >/dev/null 2>&1; then
	wifi_cli="iw"
elif command -v iwinfo >/dev/null 2>&1; then
	wifi_cli="iwinfo"
fi
tar_ok=0
command -v tar >/dev/null 2>&1 && tar_ok=1
ping_w=0
if command -v ping >/dev/null 2>&1 && ! ping -c 1 -W 1 127.0.0.1 2>&1 | grep -qiE 'invalid|unrecognized|illegal'; then
	ping_w=1
fi
missing_deps="${missing_deps# }"
compat_st="ok"
if [ -n "$missing_deps" ] || [ "$ubus_wl" = "0" ] || [ "$ping_w" = "0" ]; then
	compat_st="warn"
fi
echo "compat_check=$compat_st wifi_cli=$wifi_cli ubus_wireless=$ubus_wl tar_present=$tar_ok ping_w=$ping_w missing=${missing_deps:-none}"
https_cli="none"
https_tls=0
uclient_hdr=0
if command -v uclient-fetch >/dev/null 2>&1; then
	https_cli="uclient-fetch"
	uclient-fetch --help 2>&1 | grep -q -- '--header' && uclient_hdr=1
	_has_ustream=0
	for _l in /usr/lib/libustream*.so* /lib/libustream*.so*; do
		[ -e "$_l" ] && { _has_ustream=1; break; }
	done
	_has_ca=0
	if [ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/ssl/cert.pem ]; then
		_has_ca=1
	else
		for _c in /etc/ssl/certs/*.crt /etc/ssl/certs/*.pem; do
			[ -s "$_c" ] && { _has_ca=1; break; }
		done
	fi
	[ "$_has_ustream" = "1" ] && [ "$_has_ca" = "1" ] && https_tls=1
elif command -v curl >/dev/null 2>&1; then
	https_cli="curl"
	uclient_hdr=1
	if [ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/ssl/cert.pem ]; then
		https_tls=1
	else
		for _c in /etc/ssl/certs/*.crt /etc/ssl/certs/*.pem; do
			[ -s "$_c" ] && { https_tls=1; break; }
		done
	fi
fi
echo "https_client=$https_cli https_tls=$https_tls uclient_header=$uclient_hdr"

if [ -d /overlay ]; then
	ov_kb="$(df -k /overlay 2>/dev/null | awk 'END { print $(NF-2) + 0 }')"
	echo "overlay_free_kb=$ov_kb"
else
	root_kb="$(df -k / 2>/dev/null | awk 'END { print $(NF-2) + 0 }')"
	echo "root_free_kb=$root_kb"
fi

[ -r "$ETC_DIR/config/firewall" ] && grep -E "flow_offloading" "$ETC_DIR/config/firewall" 2>/dev/null || true
if [ -r "$ETC_DIR/config/sqm" ] && grep -q "option enabled '1'" "$ETC_DIR/config/sqm" 2>/dev/null; then
	echo "sqm_enabled=1"
else
	echo "sqm_enabled=0"
fi
[ -r "$ETC_DIR/config/mwan3" ] && echo "mwan3_present=1" || echo "mwan3_present=0"
owl_installed=0
if [ -x "$ETC_DIR/init.d/owl" ] || [ -f "$ETC_DIR/config/owl" ]; then
	owl_installed=1
fi
owl_running=0
if [ -r "$STATE_DIR/daemon.pid" ]; then
	_opid="$(cat "$STATE_DIR/daemon.pid" 2>/dev/null || true)"
	case "$_opid" in
		''|*[!0-9]*) ;;
		*)
			if [ "$_opid" -gt 1 ] && kill -0 "$_opid" 2>/dev/null; then
				if [ ! -r "/proc/$_opid/cmdline" ] || tr '\000' ' ' < "/proc/$_opid/cmdline" 2>/dev/null | grep -q "owld"; then
					owl_running=1
				fi
			fi
			;;
	esac
fi
legacy_eco=0
if [ -x "$ETC_DIR/init.d/eco-blackout" ] || [ -f "$ETC_DIR/config/eco-blackout" ]; then
	legacy_eco=1
fi
echo "owl_installed=$owl_installed owl_running=$owl_running legacy_eco_blackout=$legacy_eco"

echo "=== [SSH] ==="
echo "SSH_CONNECTION=${SSH_CONNECTION:-none}"
if [ -n "${SSH_CONNECTION:-}" ] && command -v ip >/dev/null 2>&1; then
	ssh_src="${SSH_CONNECTION%% *}"
	case "$ssh_src" in
		''|*[!0-9a-fA-F.:]*) ;;
		*)
			echo "ssh_client_ip=$ssh_src"
			ssh_rt="$(ip route get "$ssh_src" 2>/dev/null || true)"
			[ -n "$ssh_rt" ] && printf '%s\n' "$ssh_rt"
			ip neigh show "$ssh_src" 2>/dev/null || true
			ssh_dev="$(printf '%s\n' "$ssh_rt" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
			case "$ssh_dev" in
				br-*)
					ssh_bp="$(resolve_bridge_port "$ssh_src" "$ssh_dev")"
					[ -n "$ssh_bp" ] && echo "ssh_bridge_port=$ssh_bp"
					;;
			esac
			;;
	esac
fi

echo "=== [WIRELESS] ==="
macs_2g=""
high_band_macs=""
if [ -r "$JSHN_SH" ] && command -v ubus >/dev/null 2>&1; then
	. "$JSHN_SH"
	wstatus="$(ubus call network.wireless status 2>/dev/null || true)"
	if [ -n "$wstatus" ]; then
		json_init
		json_load "$wstatus"
		json_get_keys radios
		for r in $radios; do
			up_v=""; band=""; hwmode=""; chan=""; dis=""
			dis="$(uci -q get "wireless.${r}.disabled" 2>/dev/null || echo 0)"
			json_select "$r" 2>/dev/null || continue
			json_get_var up_v up
			if json_select config 2>/dev/null; then
				json_get_var band band
				json_get_var hwmode hwmode
				json_get_var chan channel
				json_select ..
			fi
			dfs_flag=0
			case "$chan" in
				*[!0-9]*|'') ;;
				*) [ "$chan" -ge 52 ] && [ "$chan" -le 144 ] && dfs_flag=1 ;;
			esac
			echo "radio=$r up=${up_v:-0} uci_disabled=${dis:-0} band=${band:-?} hwmode=${hwmode:-?} channel=${chan:-?} dfs=$dfs_flag"
			if json_select interfaces 2>/dev/null; then
				json_get_keys ifaces
				for i in $ifaces; do
					ifname=""; mode=""; ssid=""; mld=""; wds=""
					json_select "$i" 2>/dev/null || continue
					json_get_var ifname ifname
					if json_select config 2>/dev/null; then
						json_get_var mode mode
						json_get_var ssid ssid
						json_get_var mld mld
						json_get_var wds wds
						nets=""
						json_get_type nt network 2>/dev/null || nt=""
						case "$nt" in
							array|object)
								if json_select network 2>/dev/null; then
									json_get_keys nk
									for k in $nk; do
										json_get_var nv "$k"
										nets="$nets $nv"
									done
									json_select ..
								fi
								;;
							string)
								json_get_var nv network
								nets="$nv"
								;;
						esac
						json_select ..
					fi
					ssid_safe="$(clean_label "${ssid:-}")"
					ssid_h="$(ssid_hash "${ssid:-}")"
					echo "  iface=$i ifname=${ifname:-none} mode=${mode:-?} ssid='${ssid_safe}' ssid_hash=${ssid_h} networks='$nets' wds=${wds:-0} mld=${mld:-none}"
					if [ -n "$ifname" ]; then
						macs=""
						if command -v iw >/dev/null 2>&1; then
							macs="$(iw dev "$ifname" station dump 2>/dev/null | awk '/^Station /{printf "%s ", tolower($2)}')"
						elif command -v iwinfo >/dev/null 2>&1; then
							macs="$(iwinfo "$ifname" assoclist 2>/dev/null | awk '/^[0-9A-Fa-f]{2}:/{printf "%s ", tolower($1)}')"
						fi
						[ -n "$macs" ] && echo "    stations[${band:-$hwmode}]=$macs"
						case "$band:$hwmode" in
							2g:*|:11b|:11g|:11ng)
								[ "$mode" = "ap" ] && macs_2g="$macs_2g $macs"
								;;
							5g:*|6g:*|:11a|:11na|:11ac)
								high_band_macs="$high_band_macs $macs"
								;;
						esac
					fi
					json_select ..
				done
				json_select ..
			fi
			json_select ..
		done
	fi
fi

if command -v ubus >/dev/null 2>&1; then
	wnm_ok=0
	if ubus -v list 'hostapd.*' 2>/dev/null | grep -qE 'wnm_disassoc_imminent|bss_transition_request'; then
		wnm_ok=1
	fi
	echo "wpad_wnm_supported=$wnm_ok"
fi

if [ -r /sys/module/mt7915e/parameters/wed_enable ]; then
	echo "mt7915e_wed=$(cat /sys/module/mt7915e/parameters/wed_enable 2>/dev/null)"
fi
if [ -r /sys/module/mt7996e/parameters/wed_enable ]; then
	echo "mt7996e_wed=$(cat /sys/module/mt7996e/parameters/wed_enable 2>/dev/null)"
fi
if command -v opkg >/dev/null 2>&1; then
	opkg list-installed 2>/dev/null | grep -E 'ath10k|wpad|ethtool|phytool' || true
elif command -v apk >/dev/null 2>&1; then
	apk list --installed 2>/dev/null | grep -E 'ath10k|wpad|ethtool|phytool' || true
fi

echo "=== [SWITCH_AND_NET] ==="
if command -v swconfig >/dev/null 2>&1; then
	sw_list="$(swconfig list 2>/dev/null || true)"
	printf '%s\n' "$sw_list"
	sw_dev="$(printf '%s\n' "$sw_list" | awk '/Found:/{print $2; exit}')"
	[ -n "$sw_dev" ] && swconfig dev "$sw_dev" show 2>/dev/null | grep -E 'link:|VLAN|ports:' | head -n 25 || true
else
	echo "swconfig=none (DSA or multi-NIC)"
fi
command -v ethtool >/dev/null 2>&1 && echo "ethtool_present=1" || echo "ethtool_present=0"
rt_devs=""
wan_ifaces="wan wan6 wwan wwan6"
wan_ports=""
if command -v ip >/dev/null 2>&1; then
	rt_default="$({ ip -4 route show default 2>/dev/null; ip -6 route show default 2>/dev/null; } | awk '$1 == "default"' || true)"
	if [ -n "$rt_default" ]; then
		printf '%s\n' "$rt_default" | sed 's/^/default_route=/'
		rt_devs="$(printf '%s\n' "$rt_default" | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") printf "%s ", $(i + 1) }')"
		gw_pairs="$(printf '%s\n' "$rt_default" | awk '
			{
				gw = ""; dv = ""
				for (i = 1; i < NF; i++) {
					if ($i == "via") gw = $(i + 1)
					else if ($i == "dev") dv = $(i + 1)
				}
				if (gw != "" && dv ~ /^br-/) print gw "|" dv
			}
		')"
		for gp in $gw_pairs; do
			gw_bp="$(resolve_bridge_port "${gp%%|*}" "${gp#*|}")"
			if [ -n "$gw_bp" ]; then
				echo "gw_bridge_port=$gw_bp"
				rt_devs="$rt_devs $gw_bp"
			fi
		done
	fi
fi
if command -v uci >/dev/null 2>&1; then
	fw_wan="$(uci show firewall 2>/dev/null | awk '
		{
			eq = index($0, "=")
			if (eq <= 1) next
			lhs = substr($0, 1, eq - 1); val = substr($0, eq + 1)
			gsub("\047|\"", "", val)
			rest = lhs; sub(/^firewall\./, "", rest); dot = index(rest, ".")
			if (dot == 0) next
			sec = substr(rest, 1, dot - 1); key = substr(rest, dot + 1)
			if (key == "name") zn[sec] = tolower(val)
			else if (key == "network") znet[sec] = znet[sec] " " val
		}
		END { for (s in zn) if (zn[s] ~ /^wan/) printf "%s ", znet[s] }
	')"
	for w in $fw_wan; do
		case " $wan_ifaces " in *" $w "*) ;; *) wan_ifaces="$wan_ifaces $w" ;; esac
	done
	net_res="$(uci show network 2>/dev/null | awk -v up_ifaces="$wan_ifaces" -v seed_devs="$rt_devs" '
		BEGIN {
			n = split(up_ifaces, uarr, /[[:space:]]+/)
			for (i = 1; i <= n; i++) if (uarr[i] != "") up[uarr[i]] = 1
			n = split(seed_devs, sarr, /[[:space:]]+/)
			for (i = 1; i <= n; i++) if (sarr[i] != "") devs[sarr[i]] = 1
			lan_br["br-lan"] = 1
		}
		{
			eq = index($0, "=")
			if (eq <= 1) next
			lhs = substr($0, 1, eq - 1); val = substr($0, eq + 1)
			gsub("\047|\"", "", val)
			rest = lhs; sub(/^network\./, "", rest); dot = index(rest, ".")
			if (dot == 0) { sec_type[rest] = val; next }
			sec = substr(rest, 1, dot - 1); key = substr(rest, dot + 1)
			if (key == "device") { if_dev[sec] = if_dev[sec] " " val; bv_dev[sec] = val }
			else if (key == "ifname") { if_ifn[sec] = if_ifn[sec] " " val; dev_ifn[sec] = dev_ifn[sec] " " val }
			else if (key == "name") dev_name[sec] = val
			else if (key == "ports") { dev_ports[sec] = dev_ports[sec] " " val; bv_ports[sec] = bv_ports[sec] " " val }
			else if (key == "vlan") bv_vlan[sec] = val
		}
		END {
			for (s in sec_type) {
				if (sec_type[s] == "interface" && s == "lan") {
					n = split(if_dev[s] " " if_ifn[s], larr, /[[:space:]]+/)
					for (i = 1; i <= n; i++) if (larr[i] != "") { lan_br[larr[i]] = 1; sub(/\..*$/, "", larr[i]); if (larr[i] != "") lan_br[larr[i]] = 1 }
				} else if (sec_type[s] == "device" && dev_name[s] != "") by_dn[dev_name[s]] = s
				else if (sec_type[s] == "bridge-vlan" && bv_dev[s] != "" && bv_vlan[s] != "") {
					bk = bv_dev[s] "|" bv_vlan[s]; bvm[bk] = bvm[bk] " " bv_ports[s]
				} else if (sec_type[s] == "interface" && (s ~ /^wan/ || s ~ /^wwan/)) up[s] = 1
			}
			for (hop = 0; hop < 4; hop++) {
				ch = 0
				for (u in up) {
					n = split(if_dev[u] " " if_ifn[u], arr, /[[:space:]]+/)
					for (i = 1; i <= n; i++) {
						t = arr[i]; if (t == "") continue
						if (substr(t, 1, 1) == "@") { al = substr(t, 2); if (al != "" && !(al in up)) { up[al] = 1; ch = 1 } }
						else devs[t] = 1
					}
				}
				if (!ch) break
			}
			for (hop = 0; hop < 4; hop++) {
				ch = 0; cur_n = 0
				for (d in devs) cur[++cur_n] = d
				for (i = 1; i <= cur_n; i++) {
					d = cur[i]; dotp = index(d, ".")
					if (dotp > 1) {
						br_base = substr(d, 1, dotp - 1); v = substr(d, dotp + 1)
						if ((br_base "|" v) in bvm) {
							m = split(bvm[br_base "|" v], parr, /[[:space:]]+/)
							for (j = 1; j <= m; j++) { p = parr[j]; sub(/:.*$/, "", p); if (p != "" && !(p in devs)) { devs[p] = 1; ch = 1 } }
						} else if (!(br_base in lan_br) && !(br_base in devs)) { devs[br_base] = 1; ch = 1 }
					}
					if (d in by_dn) {
						ds = by_dn[d]
						m = split(dev_ifn[ds], iarr, /[[:space:]]+/)
						for (j = 1; j <= m; j++) if (iarr[j] != "" && !(iarr[j] in devs)) { devs[iarr[j]] = 1; ch = 1 }
						if (!(d in lan_br)) {
							m = split(dev_ports[ds], parr, /[[:space:]]+/)
							for (j = 1; j <= m; j++) { p = parr[j]; sub(/:.*$/, "", p); if (p != "" && !(p in devs)) { devs[p] = 1; ch = 1 } }
						}
					}
				}
				if (!ch) break
			}
			ou = ""; od = ""; ol = ""
			for (lb in lan_br) ol = (ol == "" ? lb : ol " " lb)
			for (u in up) if (if_dev[u] != "" || if_ifn[u] != "") ou = (ou == "" ? u : ou " " u)
			for (dv in devs) od = (od == "" ? dv : od " " dv)
			printf "%s|%s|%s\n", ol, ou, od
		}
	')"
	lan_brs="${net_res%%|*}"
	_rest="${net_res#*|}"
	[ -n "${_rest%%|*}" ] && wan_ifaces="${_rest%%|*}"
	wan_ports="${_rest#*|}"
else
	lan_brs="br-lan"
	wan_ports="$rt_devs"
fi
for wp in $wan_ports; do
	[ -d "$SYS_NET/$wp" ] || continue
	for ld in "$SYS_NET/$wp"/lower_*; do
		[ -e "$ld" ] || [ -L "$ld" ] || continue
		lw="${ld##*/lower_}"
		case " $lan_brs " in *" $lw "*) continue ;; esac
		case " $wan_ports " in *" $lw "*) ;; *) wan_ports="$wan_ports $lw" ;; esac
	done
	case " $lan_brs " in
		*" $wp "*) ;;
		*)
			if [ -d "$SYS_NET/$wp/brif" ]; then
				for bd in "$SYS_NET/$wp/brif"/*; do
					[ -e "$bd" ] || [ -L "$bd" ] || continue
					bp="$(basename "$bd")"
					case " $wan_ports " in *" $bp "*) ;; *) wan_ports="$wan_ports $bp" ;; esac
				done
			fi
			;;
	esac
done
if [ -n "$wan_ports" ]; then
	echo "wan_ifaces=$wan_ifaces"
	echo "wan_ports=$wan_ports"
fi
for d in "$SYS_NET"/*; do
	[ -d "$d" ] || continue
	ifn="$(basename "$d")"
	case "$ifn" in
		lo) continue ;;
	esac
	car="$(cat "$d/carrier" 2>/dev/null || echo ?)"
	spd="$(cat "$d/speed" 2>/dev/null || echo ?)"
	echo "netif=$ifn carrier=$car speed=$spd"
	if command -v ethtool >/dev/null 2>&1 && [ -e "$d/device" ] && [ "$car" = "1" ]; then
		case "$spd" in
			*[!0-9]*|'') ;;
			*)
				if [ "$spd" -ge 1000 ]; then
					modes="$(ethtool "$ifn" 2>/dev/null | awk '
						/Supported link modes:/ { f=1; sub(/.*Supported link modes:[[:space:]]*/, ""); if ($0 != "") printf "%s ", $0; next }
						f { if (/^[[:space:]]*[A-Za-z].*:/) exit; gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if ($0 != "") printf "%s ", $0 }
					')"
					[ -n "$modes" ] && echo "  ethtool_modes[$ifn]=$modes"
				fi
				;;
		esac
	fi
done

echo "=== [LEDS_AND_BUTTONS] ==="
if [ -d "$SYS_LEDS" ]; then
	for l in "$SYS_LEDS"/*; do
		[ -d "$l" ] || continue
		tr="$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$l/trigger" 2>/dev/null || echo none)"
		br="$(cat "$l/brightness" 2>/dev/null || echo 0)"
		echo "led=$(basename "$l") trigger=${tr:-none} brightness=$br"
	done
	power_led_timer=0
	dt_led=""
	if [ -r "$DT_ROOT/aliases/led-running" ]; then
		dt_p="$(tr -d '\000\r\n' < "$DT_ROOT/aliases/led-running" 2>/dev/null)"
		case "$dt_p" in
			/*)
				case "$dt_p" in
					*..*) ;;
					*)
						if [ -r "${DT_ROOT}${dt_p}/label" ]; then
							dt_lbl="$(tr -d '\000\r\n' < "${DT_ROOT}${dt_p}/label" 2>/dev/null)"
							case "$dt_lbl" in
								''|*/*|*..*) ;;
								*) [ -d "$SYS_LEDS/$dt_lbl" ] && dt_led="$SYS_LEDS/$dt_lbl" ;;
							esac
						fi
						;;
				esac
				;;
		esac
	fi
	if [ -n "$dt_led" ] && grep -qw "timer" "$dt_led/trigger" 2>/dev/null; then
		power_led_timer=1
	fi
	if [ "$power_led_timer" = "0" ]; then
		for l in "$SYS_LEDS"/*power* "$SYS_LEDS"/*status* "$SYS_LEDS"/*:system "$SYS_LEDS"/*:sys; do
			[ -d "$l" ] || continue
			if grep -qw "timer" "$l/trigger" 2>/dev/null; then
				power_led_timer=1
				break
			fi
		done
	fi
	echo "power_led_timer=$power_led_timer"
fi
if [ -d "$ETC_DIR/rc.button" ]; then
	ls -l "$ETC_DIR/rc.button" 2>/dev/null || true
fi
if [ -r /sys/kernel/debug/gpio ]; then
	grep -iE 'wps|rfkill|wifi|reset|button' /sys/kernel/debug/gpio 2>/dev/null || true
fi
if [ -r /proc/bus/input/devices ]; then
	grep -iE 'Name=|Handlers=' /proc/bus/input/devices 2>/dev/null | head -n 12 || true
fi

echo "=== [CPU_AND_POWER] ==="
if [ -d "$SYS_CPUFREQ/policy0" ]; then
	echo "cpufreq_driver=$(cat "$SYS_CPUFREQ/policy0/scaling_driver" 2>/dev/null || echo ?)"
	echo "cpufreq_gov=$(cat "$SYS_CPUFREQ/policy0/scaling_governor" 2>/dev/null || echo ?)"
	echo "cpufreq_avail=$(cat "$SYS_CPUFREQ/policy0/scaling_available_governors" 2>/dev/null || echo ?)"
else
	echo "cpufreq=none"
fi
command -v upsc >/dev/null 2>&1 && { upsc -l 2>/dev/null || echo "nut_upsc=available"; } || echo "nut_upsc=none"
if [ -d "$SYS_HWMON" ]; then
	for h in "$SYS_HWMON"/hwmon*/in*_input; do
		[ -r "$h" ] && echo "hwmon_mv:$h=$(cat "$h" 2>/dev/null)"
	done
fi
if [ -d "$SYS_USB" ]; then
	for u in "$SYS_USB"/*/product; do
		[ -r "$u" ] && echo "usb_device=$(clean_label "$(cat "$u" 2>/dev/null || true)")"
	done
fi
if command -v ubus >/dev/null 2>&1 && ubus list poe >/dev/null 2>&1; then
	echo "poe_ubus=1"
	ubus call poe info 2>/dev/null || true
else
	echo "poe_ubus=0"
fi
usb_mounts="$(mount 2>/dev/null | grep -E '/dev/sd|/dev/nvme|/mnt/' || true)"
if [ -n "$usb_mounts" ]; then
	printf '%s\n' "$usb_mounts" | while IFS= read -r _um; do
		_um_safe="$(printf '%s' "$_um" | tr -cd 'A-Za-z0-9 /_.:,()=-' | cut -c1-120)"
		[ -n "$_um_safe" ] && printf 'usb_mount=%s\n' "$_um_safe"
	done
else
	echo "usb_mount=none"
fi
for svc in transmission qbittorrent ksmbd samba4 minidlna; do
	if [ -x "$ETC_DIR/init.d/$svc" ]; then
		if "$ETC_DIR/init.d/$svc" enabled 2>/dev/null; then
			echo "power_service=${svc}:enabled"
		else
			echo "power_service=${svc}:present"
		fi
	fi
done

echo "=== [CANDIDATES_AND_DHCP] ==="
static_hosts=""
if command -v uci >/dev/null 2>&1; then
	static_hosts="$(uci show dhcp 2>/dev/null | awk '
		/^dhcp\.[^.=]+\.mac=/ {
			sec=$0; sub(/^dhcp\./,"",sec); sub(/\.mac=.*$/,"",sec)
			v=$0; sub(/^[^=]+=/,"",v); gsub("\047","",v)
			mac[sec]=tolower(v)
		}
		/^dhcp\.[^.=]+\.ip=/ {
			sec=$0; sub(/^dhcp\./,"",sec); sub(/\.ip=.*$/,"",sec)
			v=$0; sub(/^[^=]+=/,"",v); gsub("\047","",v)
			ip[sec]=v
		}
		/^dhcp\.[^.=]+\.name=/ {
			sec=$0; sub(/^dhcp\./,"",sec); sub(/\.name=.*$/,"",sec)
			v=$0; sub(/^[^=]+=/,"",v); gsub("\047","",v)
			name[sec]=v
		}
		END {
			for (s in mac) {
				n=split(mac[s], a, /[[:space:]]+/)
				for (i=1; i<=n; i++) {
					if (a[i] != "") printf "%s|%s|%s\n", a[i], (s in ip ? ip[s] : ""), (s in name ? name[s] : "")
				}
			}
		}
	')"
fi

neigh_all=""
command -v ip >/dev/null 2>&1 && neigh_all="$(ip neigh show 2>/dev/null || true)"

sanitize_probe_ip() {
	case "$1" in
		''|-*|*[!0-9a-fA-F.:]*|fe80:*|FE80:*) return 1 ;;
		[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]) return 1 ;;
	esac
	printf '%s\n' "$1"
}

lookup_static_by_mac() {
	printf '%s\n' "$static_hosts" | awk -F'|' -v m="$1" '$1 == m { print $2 "|" $3; exit }'
}
lookup_static_by_ip() {
	printf '%s\n' "$static_hosts" | awk -F'|' -v ip="$1" '$2 == ip { print $1 "|" $3; exit }'
}
lookup_lease_by_mac() {
	[ -r "$DHCP_LEASES" ] || return 0
	awk -v m="$1" 'tolower($2) == m { print $3 "|" $4; exit }' "$DHCP_LEASES" 2>/dev/null
}
lookup_lease_by_ip() {
	[ -r "$DHCP_LEASES" ] || return 0
	awk -v ip="$1" '$3 == ip { print tolower($2) "|" $4; exit }' "$DHCP_LEASES" 2>/dev/null
}
lookup_neigh_ip_by_mac() {
	[ -n "$neigh_all" ] || return 0
	printf '%s\n' "$neigh_all" | awk -v m="$1" '
		{
			for(i=1;i<=NF;i++) if($i=="lladdr" && tolower($(i+1))==m) {
				addr=$1
				if(addr !~ /:/) { v4=addr; exit }
				if(tolower(addr) !~ /^fe80:/ && v6=="") v6=addr
				break
			}
		}
		END { if(v4!="") print v4; else if(v6!="") print v6 }
	'
}
lookup_neigh_mac_by_ip() {
	[ -n "$neigh_all" ] || return 0
	printf '%s\n' "$neigh_all" | awk -v ip="$1" '$1 == ip {for(i=1;i<=NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}'
}

# Single-pass awk join for static hosts + 2.4 GHz / LAN candidates (avoids 60-90 per-device forks on MIPS)
{
	printf '__STATIC__\n'
	[ -n "$static_hosts" ] && printf '%s\n' "$static_hosts"
	printf '__NEIGH__\n'
	[ -n "$neigh_all" ] && printf '%s\n' "$neigh_all"
	printf '__LEASES__\n'
	[ -r "$DHCP_LEASES" ] && cat "$DHCP_LEASES" 2>/dev/null || true
} | awk -v macs_2g="$macs_2g" -v high_macs="$high_band_macs" '
	function c_host(s) {
		gsub(/[^A-Za-z0-9._-]/, "", s)
		return substr(s, 1, 63)
	}
	function is_mac(m) {
		return (m ~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/)
	}
	function c_ip(ip) {
		if (ip == "" || ip ~ /^-/ || ip ~ /[^0-9a-fA-F.:]/ || tolower(ip) ~ /^fe80:/) return ""
		return ip
	}
	$0 == "__STATIC__" { mode = 1; next }
	$0 == "__NEIGH__"  { mode = 2; next }
	$0 == "__LEASES__" { mode = 3; next }
	mode == 1 && NF > 0 {
		n = split($0, a, "|")
		m = tolower(a[1]); si = (n >= 2 ? c_ip(a[2]) : ""); sn = (n >= 3 ? c_host(a[3]) : "")
		if (m != "") {
			if (!(m in st_seen)) {
				st_seen[m] = 1
				st_ip[m] = si
				st_name[m] = sn
			}
			static_cnt++
			printf "static_host mac=%s ip=%s name=%s\n", m, (si != "" ? si : "none"), (sn != "" ? sn : "unknown")
		}
		next
	}
	mode == 2 {
		for (i = 1; i < NF; i++) {
			if ($i == "lladdr") {
				m = tolower($(i + 1))
				addr = c_ip($1)
				if (is_mac(m) && addr != "") {
					if (index(addr, ":") == 0) {
						if (!(m in n_v4)) n_v4[m] = addr
					} else {
						if (!(m in n_v6)) n_v6[m] = addr
					}
				}
				break
			}
		}
		next
	}
	mode == 3 && NF >= 3 {
		m = tolower($2); lip = c_ip($3); lhn = (NF >= 4 ? $4 : "")
		if (lhn == "*") lhn = ""
		lhn = c_host(lhn)
		if (is_mac(m)) {
			if (!(m in ls_seen)) {
				ls_seen[m] = 1
				ls_ip[m] = lip
				ls_name[m] = lhn
			}
			lease_order[++lease_n] = m
			lease_row_ip[lease_n] = lip
			lease_row_hn[lease_n] = lhn
		}
		next
	}
	END {
		if (static_cnt == 0) print "static_hosts=none"
		nh = split(high_macs, harr, /[[:space:]]+/)
		for (i = 1; i <= nh; i++) if (harr[i] != "") is_high[tolower(harr[i])] = 1

		n2 = split(macs_2g, m2arr, /[[:space:]]+/)
		for (i = 1; i <= n2; i++) {
			m = tolower(m2arr[i])
			if (m == "" || (m in seen_cand)) continue
			seen_cand[m] = 1
			ip_c = (m in st_ip ? st_ip[m] : "")
			if (ip_c == "" && (m in ls_ip)) ip_c = ls_ip[m]
			if (ip_c == "" && (m in n_v4)) ip_c = n_v4[m]
			if (ip_c == "" && (m in n_v6)) ip_c = n_v6[m]
			hn = (m in st_name ? st_name[m] : "")
			if (hn == "" && (m in ls_name)) hn = ls_name[m]
			st_flag = ((m in st_ip) && st_ip[m] != "" ? "yes" : "no")
			printf "candidate source=wifi_2g mac=%s ip=%s hostname=%s static_dhcp=%s\n", m, (ip_c != "" ? ip_c : "unknown"), (hn != "" ? hn : "unknown"), st_flag
		}
		for (i = 1; i <= lease_n; i++) {
			m = lease_order[i]
			if ((m in is_high) || (m in seen_cand)) continue
			seen_cand[m] = 1
			lip = lease_row_ip[i]
			lhn = (m in st_name ? st_name[m] : "")
			if (lhn == "") lhn = lease_row_hn[i]
			st_flag = ((m in st_ip) && st_ip[m] != "" ? "yes" : "no")
			printf "candidate source=dhcp_lan mac=%s ip=%s hostname=%s static_dhcp=%s\n", m, (lip != "" ? lip : "unknown"), (lhn != "" ? lhn : "unknown"), st_flag
		}
	}
'

if [ "$#" -gt 0 ]; then
	echo "=== [CANARY_CHECK] ==="
	cand_rows=""
	for arg in "$@"; do
		case "$arg" in
			fe80:*|FE80:*)
				echo "canary=$arg status=REJECT_LINK_LOCAL_IPV6"
				continue
				;;
			''|-*|*[!0-9a-fA-F.:]*)
				echo "canary=$arg status=INVALID_FORMAT"
				continue
				;;
		esac
		ip="" mac="" is_static="no"
		case "$arg" in
			[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F])
				mac="$(printf '%s' "$arg" | tr 'A-F' 'a-f')"
				st_res="$(lookup_static_by_mac "$mac")"
				[ -n "${st_res%%|*}" ] && { is_static="yes"; ip="${st_res%%|*}"; }
				if [ -z "$ip" ]; then
					ls_res="$(lookup_lease_by_mac "$mac")"
					ip="${ls_res%%|*}"
				fi
				[ -z "$ip" ] && ip="$(lookup_neigh_ip_by_mac "$mac")"
				;;
			*)
				ip="$arg"
				mac="$(lookup_neigh_mac_by_ip "$ip")"
				if [ -z "$mac" ]; then
					ls_res="$(lookup_lease_by_ip "$ip")"
					mac="${ls_res%%|*}"
				fi
				st_by_ip="$(lookup_static_by_ip "$ip")"
				if [ -n "$st_by_ip" ]; then
					is_static="yes"
					[ -z "$mac" ] && mac="${st_by_ip%%|*}"
				elif [ -n "$mac" ]; then
					st_by_mac="$(lookup_static_by_mac "$mac")"
					[ -n "${st_by_mac%%|*}" ] && is_static="yes"
				fi
				;;
		esac
		ip="$(sanitize_probe_ip "$ip" 2>/dev/null || true)"

		on_high=0
		if [ -n "$mac" ]; then
			case " $high_band_macs " in
				*" $mac "*) on_high=1 ;;
			esac
		fi
		ppid=0
		if [ -n "$ip" ]; then
			case "$ip" in
				*:*)
					if command -v ping6 >/dev/null 2>&1; then
						ping6 -c 3 -W 2 -q "$ip" >/dev/null 2>&1 &
					else
						ping -6 -c 3 -W 2 -q "$ip" >/dev/null 2>&1 &
					fi
					;;
				*)
					ping -c 3 -W 2 -q "$ip" >/dev/null 2>&1 &
					;;
			esac
			ppid=$!
		fi
		cand_rows="$cand_rows ${arg}|${ip}|${mac}|${is_static}|${on_high}|${ppid}"
	done
	for row in $cand_rows; do
		_r="$row"
		arg="${_r%%|*}"; _r="${_r#*|}"
		ip="${_r%%|*}"; _r="${_r#*|}"
		mac="${_r%%|*}"; _r="${_r#*|}"
		is_static="${_r%%|*}"; _r="${_r#*|}"
		on_high="${_r%%|*}"; ppid="${_r#*|}"
		ping_ok=0
		if [ "$ppid" != "0" ]; then
			wait "$ppid" 2>/dev/null && ping_ok=1 || true
		fi
		if [ "$on_high" = "1" ]; then
			echo "canary=$arg ip=${ip:-none} mac=$mac static_dhcp=$is_static ping_ok=$ping_ok verdict=REJECT_ON_5G_OR_6G"
		elif [ -z "$ip" ]; then
			echo "canary=$arg ip=none mac=${mac:-unknown} static_dhcp=$is_static ping_ok=0 verdict=UNRESOLVED_MAC"
		elif [ "$ping_ok" = "1" ]; then
			echo "canary=$arg ip=$ip mac=${mac:-unknown} static_dhcp=$is_static ping_ok=1 verdict=OK_SAFE_CANARY"
		else
			echo "canary=$arg ip=$ip mac=${mac:-unknown} static_dhcp=$is_static ping_ok=0 verdict=UNREACHABLE_ICMP"
		fi
	done
fi
REMOTE_EOF
}

SAFE_ARGS=""
for arg in "$@"; do
	case "$arg" in
		''|*[!0-9a-fA-F.:]*)
			echo "Invalid candidate canary IP/MAC (expected IPv4, IPv6, or MAC): $arg" >&2
			exit 1
			;;
		*)
			SAFE_ARGS="$SAFE_ARGS $arg"
			;;
	esac
done

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUI_FILE="$SCRIPT_DIR/iot-oui.tsv"
[ -r "$OUI_FILE" ] || OUI_FILE=""

enrich_candidates() {
	awk -v oui_file="$OUI_FILE" '
		BEGIN {
			if (oui_file != "") {
				while ((getline row < oui_file) > 0) {
					gsub(/\r/, "", row)
					if (row == "" || substr(row, 1, 1) == "#") continue
					n = split(row, kv, "\t")
					if (n >= 2 && kv[1] != "") oui[tolower(kv[1])] = kv[2]
				}
				close(oui_file)
			}
		}
		/^candidate / {
			mac = ""
			for (i = 2; i <= NF; i++) {
				if (substr($i, 1, 4) == "mac=") {
					mac = tolower(substr($i, 5))
					break
				}
			}
			if (mac != "") {
				hex = mac
				gsub(/:/, "", hex)
				c2 = substr(hex, 2, 1)
				mac_type = (c2 == "2" || c2 == "6" || c2 == "a" || c2 == "e") ? "laa_random" : "universal"
				vendor = "unknown"
				p9 = substr(hex, 1, 9)
				p7 = substr(hex, 1, 7)
				p6 = substr(hex, 1, 6)
				if (p9 in oui) vendor = oui[p9]
				else if (p7 in oui) vendor = oui[p7]
				else if (p6 in oui) vendor = oui[p6]
				print $0 " vendor=" vendor " mac_type=" mac_type
				next
			}
		}
		{ print }
	'
}

umask 077
TMP_OUT="$(mktemp "${TMPDIR:-/tmp}/owl-probe.XXXXXX" 2>/dev/null || mktemp 2>/dev/null || {
	_fb="${TMPDIR:-/tmp}/owl-probe.$$.$(date +%s 2>/dev/null || echo 0)"
	(set -C; : > "$_fb") && printf '%s' "$_fb"
})"
[ -n "$TMP_OUT" ] && [ -f "$TMP_OUT" ] && [ ! -L "$TMP_OUT" ] || { echo "Failed to create temporary file" >&2; exit 1; }
trap 'rm -f "$TMP_OUT"' EXIT
trap 'rm -f "$TMP_OUT"; exit 130' INT
trap 'rm -f "$TMP_OUT"; exit 143' TERM

if [ "$TARGET" = "--local" ]; then
	emit_probe_script | sh -s -- "$@" > "$TMP_OUT"
else
	case "$TARGET" in
		''|-*|*[!A-Za-z0-9_.@:-]*|*@*@*)
			echo "Invalid SSH target: $TARGET" >&2
			exit 1
			;;
	esac
	ssh_rc=0
	if [ "$USE_ASKPASS" = "1" ]; then
		if [ -z "${SSH_ASKPASS:-}" ] && ! ( : < /dev/tty ) 2>/dev/null; then
			echo "ERROR: --askpass requires an interactive TTY or SSH_ASKPASS (with SSH_ASKPASS_REQUIRE=force) set in the environment." >&2
			exit 1
		fi
		# shellcheck disable=SC2086
		emit_probe_script | ssh -o ConnectTimeout=8 -- "$TARGET" "sh -s --$SAFE_ARGS" > "$TMP_OUT" || ssh_rc=$?
	else
		# shellcheck disable=SC2086
		emit_probe_script | ssh -o BatchMode=yes -o ConnectTimeout=8 -- "$TARGET" "sh -s --$SAFE_ARGS" > "$TMP_OUT" || ssh_rc=$?
		if [ "$ssh_rc" -ne 0 ]; then
			echo "SSH BatchMode failed (exit $ssh_rc). For password auth / SSH_ASKPASS, re-run with --askpass." >&2
		fi
	fi
	[ "$ssh_rc" -eq 0 ] || exit "$ssh_rc"
fi

enrich_candidates < "$TMP_OUT"
