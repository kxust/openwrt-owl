#!/bin/sh
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
DAEMON="$REPO_ROOT/openwrt/usr/sbin/owld"
INIT_SCR="$REPO_ROOT/openwrt/etc/init.d/owl"
BTN_SCR="$REPO_ROOT/openwrt/etc/rc.button/wps"
INSTALLER="$REPO_ROOT/openwrt/install.sh"
PROBE="$REPO_ROOT/.agents/skills/openwrt-owl/scripts/probe_router.sh"

PY=""
for cand in python3 python; do
	if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys' >/dev/null 2>&1; then
		PY="$cand"
		break
	fi
done
if [ -z "$PY" ]; then
	echo "ERROR: working python3 or python interpreter is required for tests" >&2
	exit 1
fi

echo "=== 1. Static repo, LF, parity, and skill checks ==="
"$PY" "$REPO_ROOT/tests/check_repo.py"

echo "=== 2. Shell syntax checks (sh -n) ==="
for f in \
	"$DAEMON" \
	"$INIT_SCR" \
	"$BTN_SCR" \
	"$INSTALLER" \
	"$REPO_ROOT/openwrt/examples/owl-on.sh" \
	"$REPO_ROOT/openwrt/examples/owl-off.sh" \
	"$REPO_ROOT/openwrt/examples/owl-notify.sh" \
	"$PROBE" \
	"$REPO_ROOT/tests/run_tests.sh"
do
	sh -n "$f"
	echo "  [OK] sh -n $f"
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MOCK_BIN="$TMP/bin"
MOCK_SYS="$TMP/sys"
MOCK_ETC="$TMP/etc"
MOCK_STATE="$TMP/state"
MOCK_LIB="$TMP/lib"
mkdir -p "$MOCK_BIN" "$MOCK_SYS/leds" "$MOCK_SYS/net" "$MOCK_SYS/cpufreq/policy0" "$MOCK_SYS/hwmon/hwmon0" \
	"$MOCK_ETC/config" "$MOCK_ETC/rc.button" "$MOCK_ETC/init.d" "$MOCK_ETC/owl.d" "$MOCK_STATE" "$MOCK_LIB"

# Build mock jshn.sh (faithful to OpenWrt libubox jshn: bool->1/0, arrays 1-indexed)
cat > "$MOCK_LIB/jshn.sh" <<EOF
JSHN_PY="$PY"
JSHN_ROOT="$TMP/jshn_store"
JSHN_STACK=""

json_init() {
	JSHN_STACK=""
}

json_load() {
	local key
	JSHN_STACK=""
	key="\$(printf '%s' "\$1" | cksum | cut -d' ' -f1,2 | tr ' ' '_')"
	JSHN_ROOT="$TMP/jshn_cache/\$key"
	[ -d "\$JSHN_ROOT" ] && return 0
	mkdir -p "\$JSHN_ROOT"
	printf '%s' "\$1" | "\$JSHN_PY" -c '
import json, os, sys
root = sys.argv[1]
raw = sys.stdin.read()
data = json.loads(raw) if raw.strip() else {}
def dump(node, path):
    os.makedirs(path, exist_ok=True)
    if isinstance(node, dict):
        open(os.path.join(path, "__type__"), "w").write("object")
        keys = list(node.keys())
        open(os.path.join(path, "__keys__"), "w").write(" ".join(keys))
        for k, v in node.items():
            dump(v, os.path.join(path, k))
    elif isinstance(node, list):
        open(os.path.join(path, "__type__"), "w").write("array")
        keys = [str(i + 1) for i in range(len(node))]
        open(os.path.join(path, "__keys__"), "w").write(" ".join(keys))
        for i, v in enumerate(node):
            dump(v, os.path.join(path, str(i + 1)))
    else:
        if isinstance(node, bool):
            t, val = "boolean", ("1" if node else "0")
        elif isinstance(node, int):
            t, val = "int", str(node)
        elif node is None:
            t, val = "null", ""
        else:
            t, val = "string", str(node)
        open(os.path.join(path, "__type__"), "w").write(t)
        open(os.path.join(path, "__val__"), "w").write(val)
dump(data, root)
' "\$JSHN_ROOT"
}

_jshn_cur() {
	if [ -z "\$JSHN_STACK" ]; then
		printf '%s\n' "\$JSHN_ROOT"
	else
		printf '%s/%s\n' "\$JSHN_ROOT" "\$JSHN_STACK"
	fi
}

json_select() {
	local key="\$1" cur
	if [ "\$key" = ".." ]; then
		if [ -n "\$JSHN_STACK" ]; then
			case "\$JSHN_STACK" in
				*/*) JSHN_STACK="\${JSHN_STACK%/*}" ;;
				*) JSHN_STACK="" ;;
			esac
		fi
		return 0
	fi
	cur="\$(_jshn_cur)"
	[ -d "\$cur/\$key" ] || return 1
	local t
	t="\$(cat "\$cur/\$key/__type__" 2>/dev/null || true)"
	[ "\$t" = "object" ] || [ "\$t" = "array" ] || return 1
	if [ -z "\$JSHN_STACK" ]; then
		JSHN_STACK="\$key"
	else
		JSHN_STACK="\$JSHN_STACK/\$key"
	fi
	return 0
}

json_get_keys() {
	local var="\$1" cur val
	cur="\$(_jshn_cur)"
	val="\$(cat "\$cur/__keys__" 2>/dev/null || true)"
	eval "\$var=\"\$val\""
}

json_get_type() {
	local var="\$1" key="\$2" cur val
	cur="\$(_jshn_cur)"
	[ -d "\$cur/\$key" ] || return 1
	val="\$(cat "\$cur/\$key/__type__" 2>/dev/null || true)"
	eval "\$var=\"\$val\""
}

json_get_var() {
	local var="\$1" key="\$2" cur val=""
	cur="\$(_jshn_cur)"
	if [ -f "\$cur/\$key/__val__" ]; then
		val="\$(cat "\$cur/\$key/__val__" 2>/dev/null || true)"
	fi
	eval "\$var=\"\$val\""
}
EOF

# Build fast pure-awk mock functions.sh (UCI parser supporting config/option/list)
cat > "$MOCK_LIB/functions.sh" <<'EOF'
MOCK_UCI_FILE="${OWL_ETC_DIR}/config/owl"
config_load() {
	MOCK_UCI_FILE="${OWL_ETC_DIR}/config/$1"
	[ -r "$MOCK_UCI_FILE" ]
}
config_get() {
	local __cg_var="$1" __cg_sec="$2" __cg_opt="$3" __cg_def="${4:-}" __cg_val
	__cg_val="$(awk -v sec="$__cg_sec" -v opt="$__cg_opt" '
		/^[[:space:]]*(#|$)/ { next }
		$1 == "config" {
			s = $3; gsub("^(\047|\")|(\047|\")$", "", s)
			in_sec = (s == sec)
			next
		}
		in_sec && $1 == "option" && $2 == opt {
			sub(/^[[:space:]]*option[[:space:]]+[^[:space:]]+[[:space:]]+/, "")
			gsub("^(\047|\")|(\047|\")$", "")
			val = $0
		}
		END { printf "%s", val }
	' "$MOCK_UCI_FILE")"
	[ -z "$__cg_val" ] && __cg_val="$__cg_def"
	eval "$__cg_var=\"\$__cg_val\""
}
config_get_bool() {
	local __cgb_var="$1" __cgb_sec="$2" __cgb_opt="$3" __cgb_def="${4:-0}" __cgb_val=""
	config_get __cgb_val "$__cgb_sec" "$__cgb_opt" "$__cgb_def"
	case "$__cgb_val" in
		1|on|true|yes|enabled) __cgb_val=1 ;;
		*) __cgb_val=0 ;;
	esac
	eval "$__cgb_var=\"\$__cgb_val\""
}
config_list_foreach() {
	local __clf_sec="$1" __clf_opt="$2" __clf_fn="$3" __clf_items __clf_line
	__clf_items="$(awk -v sec="$__clf_sec" -v opt="$__clf_opt" '
		/^[[:space:]]*(#|$)/ { next }
		$1 == "config" {
			s = $3; gsub("^(\047|\")|(\047|\")$", "", s)
			in_sec = (s == sec)
			next
		}
		in_sec && $1 == "list" && $2 == opt {
			sub(/^[[:space:]]*list[[:space:]]+[^[:space:]]+[[:space:]]+/, "")
			gsub("^(\047|\")|(\047|\")$", "")
			if (length($0) > 0) print $0
		}
	' "$MOCK_UCI_FILE")"
	for __clf_line in $__clf_items; do
		"$__clf_fn" "$__clf_line"
	done
}
EOF

# Build mock commands in MOCK_BIN
cat > "$MOCK_BIN/logger" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$TMP/log.txt"
EOF

cat > "$MOCK_BIN/uci" <<EOF
#!/bin/sh
# Minimal uci -q get <key> and uci show <cfg>
printf '%s %s\n' "\$1" "\${2:-}" >> "$TMP/uci_calls.log"
if [ "\$1" = "-q" ] && [ "\$2" = "get" ]; then
	cat "$TMP/uci_\$3" 2>/dev/null || true
	exit 0
elif [ "\$1" = "show" ] && [ -n "\${2:-}" ]; then
	cat "$TMP/uci_\$2.txt" 2>/dev/null || true
	exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/ubus" <<EOF
#!/bin/sh
if [ "\$1" = "call" ] && [ "\$2" = "system" ] && [ "\$3" = "board" ]; then
	echo '{"model":"TP-Link Archer C6 v2 (EU/RU/JP)","board_name":"tplink,archer-c6-v2"}'
	exit 0
elif [ "\$1" = "call" ] && [ "\$2" = "network.wireless" ] && [ "\$3" = "status" ]; then
	cat "$TMP/wireless_status.json"
	exit 0
elif [ "\$1" = "call" ] && [ "\$2" = "network.interface" ] && [ "\$3" = "dump" ]; then
	cat "$TMP/network_dump.json" 2>/dev/null || echo '{"interface":[]}'
	exit 0
elif [ "\$1" = "call" ] && [ "\$2" = "network.wireless" ] && [ "\$3" = "down" ]; then
	printf 'down %s\n' "\$4" >> "$TMP/ubus_calls.log"
	printf '%s' "\$4" | "$PY" -c '
import json, sys
p, val = sys.argv[1], bool(int(sys.argv[2]))
payload = json.loads(sys.stdin.read())
d = json.load(open(p))
dev = payload["device"]
if dev in d: d[dev]["up"] = val
json.dump(d, open(p, "w"))
' "$TMP/wireless_status.json" 0
	exit 0
elif [ "\$1" = "call" ] && [ "\$2" = "network.wireless" ] && [ "\$3" = "up" ]; then
	printf 'up %s\n' "\$4" >> "$TMP/ubus_calls.log"
	printf '%s' "\$4" | "$PY" -c '
import json, sys
p, val = sys.argv[1], bool(int(sys.argv[2]))
payload = json.loads(sys.stdin.read())
d = json.load(open(p))
dev = payload["device"]
if dev in d: d[dev]["up"] = val
json.dump(d, open(p, "w"))
' "$TMP/wireless_status.json" 1
	mkdir -p "$MOCK_SYS/net/phy0-ap0/statistics"
	exit 0
elif [ "\$1" = "-v" ] && [ "\$2" = "list" ]; then
	echo "'hostapd.phy0-ap0'@{}"
	exit 0
elif [ "\$1" = "list" ] && [ "\$2" = "network.wireless" ]; then
	echo "network.wireless"
	exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/iw" <<EOF
#!/bin/sh
if [ "\$1" = "dev" ] && [ "\$3" = "station" ] && [ "\$4" = "dump" ]; then
	cat "$TMP/iw_\$2.txt" 2>/dev/null || true
	exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/swconfig" <<EOF
#!/bin/sh
if [ "\$1" = "list" ]; then
	echo "Found: switch0 - ar8337"
elif [ "\$1" = "dev" ] && [ "\$3" = "port" ] && [ "\$5" = "get" ] && [ "\$6" = "link" ]; then
	cat "$TMP/sw_port_\$4" 2>/dev/null || echo "port:\$4 link:down"
elif [ "\$1" = "dev" ] && [ "\$3" = "show" ]; then
	echo "Global attributes:"
	echo "Port 2: link:down"
fi
exit 0
EOF

export OWL_TMP="$TMP"
cat > "$MOCK_BIN/ping" <<'EOF'
#!/bin/sh
for last; do :; done
[ -f "$OWL_TMP/ping_ok_$last" ] && exit 0
if [ -f "$OWL_TMP/ping_slow_marker" ]; then
	echo "$$" > "$OWL_TMP/ping_in_flight"
	trap 'kill "$spid" 2>/dev/null || true; exit 1' TERM INT
	sleep 6 &
	spid=$!
	wait "$spid" 2>/dev/null || true
fi
exit 1
EOF

cat > "$MOCK_BIN/ethtool" <<EOF
#!/bin/sh
if [ "\$1" != "-s" ] && [ "\$#" -eq 1 ]; then
	if [ -f "$TMP/ethtool_fiber_\$1" ]; then
		printf 'Settings for %s:\n\tSupported ports: [ FIBRE ]\n\tSupported link modes:   2500baseX/Full\n' "\$1"
		exit 0
	fi
	cat <<'ETHEOF'
Settings for \$1:
	Supported ports: [ TP ]
	Supported link modes:   100baseT/Full
	                        1000baseT/Full
	                        2500baseT/Full
	Pause frame use: Symmetric
ETHEOF
	exit 0
fi
printf '%s\n' "\$*" >> "$TMP/ethtool_calls.log"
exit 0
EOF

cat > "$MOCK_BIN/upsc" <<EOF
#!/bin/sh
cat "$TMP/nut_status" 2>/dev/null || exit 1
EOF

cat > "$MOCK_BIN/ip" <<EOF
#!/bin/sh
if [ "\$1" = "neigh" ] && [ "\$2" = "show" ]; then
	if [ -n "\${3:-}" ]; then
		cat "$TMP/neigh_\$3" 2>/dev/null || true
	else
		cat "$TMP"/neigh_* 2>/dev/null || true
	fi
elif [ "\$1" = "route" ] || [ "\$2" = "route" ]; then
	cat "$TMP/ip_route_default.txt" 2>/dev/null || true
fi
exit 0
EOF

cat > "$MOCK_BIN/bridge" <<EOF
#!/bin/sh
if [ "\$1" = "fdb" ]; then
	cat "$TMP/bridge_fdb.txt" 2>/dev/null || true
fi
exit 0
EOF

cat > "$MOCK_ETC/init.d/led" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$TMP/led_init_calls.log"
# Simulate OpenWrt /etc/init.d/led restart resetting switch0 mode when UCI lacks option mode
if [ "\$1" = "restart" ] && [ -d "$MOCK_SYS/leds/green:lan" ]; then
	echo "none [switch0] timer" > "$MOCK_SYS/leds/green:lan/trigger"
	echo "0x3c" > "$MOCK_SYS/leds/green:lan/port_mask"
	printf '' > "$MOCK_SYS/leds/green:lan/mode"
fi
EOF

chmod +x "$MOCK_BIN"/* "$MOCK_ETC/init.d/led"

export PATH="$MOCK_BIN:$PATH"
export OWL_STATE_DIR="$MOCK_STATE"
export OWL_SYS_LEDS="$MOCK_SYS/leds"
export OWL_SYS_NET="$MOCK_SYS/net"
export OWL_SYS_CPUFREQ="$MOCK_SYS/cpufreq"
export OWL_PROC_UPTIME="$TMP/uptime"
export OWL_DHCP_LEASES="$TMP/dhcp.leases"
export OWL_LED_INIT="$MOCK_ETC/init.d/led"
export OWL_HOOK_DIR="$MOCK_ETC/owl.d"
export OWL_JSHN_SH="$MOCK_LIB/jshn.sh"
export OWL_FUNCTIONS_SH="$MOCK_LIB/functions.sh"
export OWL_ETC_DIR="$MOCK_ETC"

echo "1000.00 500.00" > "$TMP/uptime"

# Populate mock wireless status (radio1=2g AP lan, radio0=5g AP lan, radio2=6g AP guest, radio3=5g sta, radio4=5g disabled)
cat > "$TMP/wireless_status.json" <<'EOF'
{
  "radio0": {
    "up": true,
    "config": {"band": "5g", "channel": "36"},
    "interfaces": [
      {"ifname": "phy0-ap0", "config": {"mode": "ap", "ssid": "Home", "network": ["lan"]}}
    ]
  },
  "radio1": {
    "up": true,
    "config": {"band": "2g", "channel": "6"},
    "interfaces": [
      {"ifname": "phy1-ap0", "config": {"mode": "ap", "ssid": "Home", "network": ["lan"]}}
    ]
  },
  "radio2": {
    "up": true,
    "config": {"band": "6g", "channel": "5"},
    "interfaces": [
      {"ifname": "phy2-ap0", "config": {"mode": "ap", "ssid": "Home6", "network": ["guest"]}}
    ]
  },
  "radio3": {
    "up": true,
    "config": {"band": "5g", "channel": "40"},
    "interfaces": [
      {"ifname": "phy3-sta0", "config": {"mode": "sta", "network": ["wwan"]}}
    ]
  },
  "radio4": {
    "up": true,
    "config": {"band": "5g", "channel": "44"},
    "interfaces": [
      {"ifname": "phy4-ap0", "config": {"mode": "ap", "ssid": "Home", "network": ["lan"]}}
    ]
  }
}
EOF
echo "1" > "$TMP/uci_wireless.radio4.disabled"

# Mock LEDs (power=default-on, wlan5g=netdev, lan=switch0, custom=none)
mkdir -p "$MOCK_SYS/leds/green:power" "$MOCK_SYS/leds/green:wlan5g" "$MOCK_SYS/leds/green:lan" "$MOCK_SYS/leds/amber:wan"
echo "none [default-on] timer" > "$MOCK_SYS/leds/green:power/trigger"
echo "255" > "$MOCK_SYS/leds/green:power/brightness"
echo "none [netdev] timer" > "$MOCK_SYS/leds/green:wlan5g/trigger"
echo "0" > "$MOCK_SYS/leds/green:wlan5g/brightness"
echo "phy0-ap0" > "$MOCK_SYS/leds/green:wlan5g/device_name"
echo "1" > "$MOCK_SYS/leds/green:wlan5g/link"
echo "1" > "$MOCK_SYS/leds/green:wlan5g/tx"
echo "1" > "$MOCK_SYS/leds/green:wlan5g/rx"
echo "none [switch0] timer" > "$MOCK_SYS/leds/green:lan/trigger"
echo "0" > "$MOCK_SYS/leds/green:lan/brightness"
echo "0x3c" > "$MOCK_SYS/leds/green:lan/port_mask"
printf 'link tx rx \n' > "$MOCK_SYS/leds/green:lan/mode"
echo "[none] timer" > "$MOCK_SYS/leds/amber:wan/trigger"
echo "0" > "$MOCK_SYS/leds/amber:wan/brightness"

# Mock netdevs
mkdir -p "$MOCK_SYS/net/phy0-ap0/statistics" "$MOCK_SYS/net/phy1-ap0/statistics" "$MOCK_SYS/net/eth1/statistics" "$MOCK_SYS/net/eth0/statistics"
echo "10" > "$MOCK_SYS/net/phy0-ap0/ifindex"
echo "1000" > "$MOCK_SYS/net/phy0-ap0/statistics/rx_bytes"
echo "2000" > "$MOCK_SYS/net/phy0-ap0/statistics/tx_bytes"
echo "11" > "$MOCK_SYS/net/phy1-ap0/ifindex"
echo "500" > "$MOCK_SYS/net/phy1-ap0/statistics/rx_bytes"
echo "500" > "$MOCK_SYS/net/phy1-ap0/statistics/tx_bytes"
touch "$MOCK_SYS/net/eth1/device" "$MOCK_SYS/net/eth0/device"
echo "1" > "$MOCK_SYS/net/eth1/carrier"
echo "2500" > "$MOCK_SYS/net/eth1/speed"
echo "1" > "$MOCK_SYS/net/eth0/carrier"
echo "1000" > "$MOCK_SYS/net/eth0/speed"

# Mock cpufreq (ARM driver)
echo "cpufreq-dt" > "$MOCK_SYS/cpufreq/policy0/scaling_driver"
echo "performance" > "$MOCK_SYS/cpufreq/policy0/scaling_governor"
echo "conservative ondemand userspace powersave performance schedutil" > "$MOCK_SYS/cpufreq/policy0/scaling_available_governors"

# Mock hooks
cat > "$MOCK_ETC/owl.d/owl-on.sh" <<EOF
#!/bin/sh
echo "on" >> "$TMP/hooks.log"
EOF
cat > "$MOCK_ETC/owl.d/owl-off.sh" <<EOF
#!/bin/sh
echo "off" >> "$TMP/hooks.log"
EOF
chmod +x "$MOCK_ETC/owl.d/owl-on.sh" "$MOCK_ETC/owl.d/owl-off.sh"

# Mock UCI config
cat > "$MOCK_ETC/config/owl" <<'EOF'
config owl 'main'
	option enabled '1'
	option profile 'smart'
	option poll_interval '5'
	option outage_cycles '2'
	option recovery_cycles '1'
	option traffic_threshold_kbps '500'
	option idle_minutes '1'
	option allow_vlan_mismatch '0'
	list canary_ip '192.168.1.50'
	list canary_sw_port '2'
	option sw_dev 'switch0'
	option manage_leds '1'
	option power_led_heartbeat '1'
	option downshift_2500m '1'
	option downshift_speed '1000'
	option manage_cpufreq '1'
EOF

# Load daemon functions for unit tests (without executing main case dispatch)
sed '/^case "\${1:---daemon}"/,$d' "$DAEMON" > "$TMP/owl_lib.sh"
. "$TMP/owl_lib.sh"
load_config

echo "=== 3. Unit tests: Radio discovery, traffic wrap, outage fail-safe ==="
assert_eq() {
	if [ "$1" != "$2" ]; then
		echo "FAIL: $3 (expected '$2', got '$1')" >&2
		exit 1
	fi
}

# Test 3a: get_owl_radios filters VLAN mismatch, sta, disabled radios, and refuses 5/6G shutdown if 2.4G AP netdev is missing
owl_r="$(get_owl_radios 0 | tr '\n' ' ' | sed 's/ $//')"
assert_eq "$owl_r" "radio0" "get_owl_radios strict VLAN parity"
mv "$MOCK_SYS/net/phy1-ap0" "$TMP/phy1-ap0.hidden"
assert_eq "$(get_owl_radios 0)" "" "get_owl_radios must return empty when 2.4G AP netdev is down/absent"
mv "$TMP/phy1-ap0.hidden" "$MOCK_SYS/net/phy1-ap0"

# Anti-lockout & TOCTOU guard: ensure_state_dir replaces pre-planted regular file or symlink without chmodding symlink target, and acquire_lock breaks stale/reused PID
mkdir -p "$TMP/protected_sym_target"
chmod 755 "$TMP/protected_sym_target"
SYM_TARGET_PRE="$(ls -ldn "$TMP/protected_sym_target" 2>/dev/null | awk 'NR==1 { print substr($1, 2, 9) }')"
rm -rf "$MOCK_STATE"
ln -s "$TMP/protected_sym_target" "$MOCK_STATE"
ensure_state_dir || { echo "FAIL: ensure_state_dir must recover from pre-planted symlink" >&2; exit 1; }
[ -d "$MOCK_STATE" ] && [ ! -L "$MOCK_STATE" ] || { echo "FAIL: ensure_state_dir did not replace symlink with real directory" >&2; exit 1; }
if [ "$SYM_TARGET_PRE" = "rwxr-xr-x" ]; then
	SYM_TARGET_POST="$(ls -ldn "$TMP/protected_sym_target" 2>/dev/null | awk 'NR==1 { print substr($1, 2, 9) }')"
	assert_eq "$SYM_TARGET_POST" "rwxr-xr-x" "ensure_state_dir must NEVER chmod 700 a symlink target directory"
fi
rm -rf "$TMP/protected_sym_target"
rm -rf "$MOCK_STATE"
printf 'preplanted_file' > "$MOCK_STATE"
ensure_state_dir || { echo "FAIL: ensure_state_dir must recover from pre-planted non-directory file" >&2; exit 1; }
[ -d "$MOCK_STATE" ] && [ ! -L "$MOCK_STATE" ] || { echo "FAIL: ensure_state_dir did not recreate directory" >&2; exit 1; }
mkdir -p "$MOCK_STATE/.lock"
printf '%s\n' "-1" > "$MOCK_STATE/.lock/pid"
acquire_lock || { echo "FAIL: acquire_lock must break invalid/negative PID (-1)" >&2; exit 1; }
release_lock
sleep 5 &
_lpid=$!
mkdir -p "$MOCK_STATE/.lock"
printf '%s\n' "$_lpid" > "$MOCK_STATE/.lock/pid"
acquire_lock || { kill "$_lpid" 2>/dev/null || true; echo "FAIL: acquire_lock must break reused non-owld PID" >&2; exit 1; }
release_lock
kill "$_lpid" 2>/dev/null || true
wait "$_lpid" 2>/dev/null || true

owl_r_allow="$(get_owl_radios 1 | tr '\n' ' ' | sed 's/ $//')"
assert_eq "$owl_r_allow" "radio0 radio2" "get_owl_radios allow_vlan_mismatch=1"

# Test 3b: measure_radios_traffic baseline, kbps, 32-bit wrap & reset guard
printf 'Station aa:bb:cc:dd:ee:01 (on phy0-ap0)\nStation aa:bb:cc:dd:ee:02 (on phy0-ap0)\n' > "$TMP/iw_phy0-ap0.txt"
s1="$(measure_radios_traffic "radio0" 30)"
assert_eq "$s1" "0 1 2 0" "measure first call valid=0"

# Add 375000 bytes in 30s -> 100 kbps
echo "376000" > "$MOCK_SYS/net/phy0-ap0/statistics/rx_bytes"
s2="$(measure_radios_traffic "radio0" 30)"
assert_eq "$s2" "1 1 2 100" "measure 100 kbps"

# 32-bit counter wrap: rx near 4GiB + tx=3000000000 (sum > 4GiB!)
echo "4294900000" > "$MOCK_SYS/net/phy0-ap0/statistics/rx_bytes"
echo "3000000000" > "$MOCK_SYS/net/phy0-ap0/statistics/tx_bytes"
measure_radios_traffic "radio0" 30 >/dev/null
# Wrap rx from 4294900000 -> 100000 => delta = 167296 bytes => 45 kbps over 30s
echo "100000" > "$MOCK_SYS/net/phy0-ap0/statistics/rx_bytes"
s3="$(measure_radios_traffic "radio0" 30)"
assert_eq "$s3" "1 1 2 45" "32-bit wrap while rx+tx > 4GiB"

# Reset guard: rx=5000000 -> 1000 with same ifindex must NOT spike to 4.29GB
echo "5000000" > "$MOCK_SYS/net/phy0-ap0/statistics/rx_bytes"
measure_radios_traffic "radio0" 30 >/dev/null
echo "1000" > "$MOCK_SYS/net/phy0-ap0/statistics/rx_bytes"
s4="$(measure_radios_traffic "radio0" 30)"
assert_eq "$s4" "1 1 2 0" "reset counter must not produce 4.29GB spike"

# Test 3c: Empty detectors fail-safe, single unreadable sensor fail-safe, & STOP_REQ=1 abort guard
CANARY_IPS=""; CANARY_MACS=""; CANARY_SW_PORTS=""; CANARY_NET_IFACES=""; NUT_UPS=""; HWMON_VOLT_FILE=""
check_grid_online || { echo "FAIL: empty detectors must return 0 (online)" >&2; exit 1; }
NUT_UPS="ups@localhost"
rm -f "$TMP/nut_status"
check_grid_online || { echo "FAIL: unreadable single NUT sensor must fail-safe to 0 (online)" >&2; exit 1; }
echo "Error: Data stale" > "$TMP/nut_status"
check_grid_online || { echo "FAIL: stale NUT sensor output without OL/OB must fail-safe to 0 (online)" >&2; exit 1; }
echo "OB DISCHRG" > "$TMP/nut_status"
if check_grid_online; then
	echo "FAIL: NUT sensor reporting OB must return 1 (offline)" >&2
	exit 1
fi
rm -f "$TMP/nut_status"; NUT_UPS=""
HWMON_VOLT_FILE="$MOCK_SYS/hwmon/hwmon0/in0_input"; HWMON_MIN_MV=22000
printf 'garbage\n' > "$HWMON_VOLT_FILE"
check_grid_online || { echo "FAIL: unreadable single hwmon sensor must fail-safe to 0 (online)" >&2; exit 1; }
echo "12000" > "$HWMON_VOLT_FILE"
if check_grid_online; then
	echo "FAIL: hwmon voltage below min_mv must return 1 (offline)" >&2
	exit 1
fi
rm -f "$HWMON_VOLT_FILE"; HWMON_VOLT_FILE=""; HWMON_MIN_MV=0
( trap - EXIT; STOP_REQ=1; CANARY_IPS="192.0.0.1"; check_grid_online ) || { echo "FAIL: STOP_REQ=1 must abort check_grid_online safely as online" >&2; exit 1; }

# Power LED selection priority: green:power beats amber:power; :system / :sys & DT led-running supported
mkdir -p "$MOCK_SYS/leds/amber:power"
echo "none timer" > "$MOCK_SYS/leds/amber:power/trigger"
echo "none [default-on] timer" > "$MOCK_SYS/leds/green:power/trigger"
assert_eq "$(basename "$(find_power_led)")" "green:power" "find_power_led must prefer green:power over amber:power"
rm -rf "$MOCK_SYS/leds/amber:power"

mv "$MOCK_SYS/leds/green:power" "$TMP/green_power.saved"
mkdir -p "$MOCK_SYS/leds/blue:system" "$MOCK_SYS/leds/white:custom_run"
echo "none [default-on] timer" > "$MOCK_SYS/leds/blue:system/trigger"
echo "none [default-on] timer" > "$MOCK_SYS/leds/white:custom_run/trigger"
assert_eq "$(basename "$(find_power_led)")" "blue:system" "find_power_led must detect *:system LED"
mkdir -p "$TMP/mock_dt/aliases" "$TMP/mock_dt/leds/led-0"
printf '/leds/led-0\0' > "$TMP/mock_dt/aliases/led-running"
printf 'white:custom_run\0' > "$TMP/mock_dt/leds/led-0/label"
DT_ROOT="$TMP/mock_dt"
assert_eq "$(basename "$(find_power_led)")" "white:custom_run" "find_power_led must prefer DeviceTree aliases/led-running"
DT_ROOT="/proc/device-tree"
rm -rf "$TMP/mock_dt" "$MOCK_SYS/leds/blue:system" "$MOCK_SYS/leds/white:custom_run"
mv "$TMP/green_power.saved" "$MOCK_SYS/leds/green:power"

# Verify load_config() resets scalar options (NUT_UPS, HWMON_VOLT_FILE, POWER_LED_NAME) on SIGHUP reload when removed from UCI
NUT_UPS="stale@ups"
HWMON_VOLT_FILE="/sys/class/hwmon/hwmon0/in0_input"
POWER_LED_NAME="stale:power"
load_config
assert_eq "$NUT_UPS" "" "load_config must reset removed nut_ups on reload"
assert_eq "$HWMON_VOLT_FILE" "" "load_config must reset removed hwmon_volt_file on reload"
assert_eq "$POWER_LED_NAME" "" "load_config must reset removed power_led_name on reload"

# Test 3d: Wired down + ping up => online (0); both down => offline (1)
echo "port:2 link:down" > "$TMP/sw_port_2"
touch "$TMP/ping_ok_192.168.1.50"
check_grid_online || { echo "FAIL: alive canary IP should be online" >&2; exit 1; }
rm -f "$TMP/ping_ok_192.168.1.50"
if check_grid_online; then
	echo "FAIL: dead wired + dead IP should be offline" >&2
	exit 1
fi

# Test 3e: canary_mac resolution (uci dhcp static lease, dhcp.leases, ip neigh)
cat > "$TMP/uci_dhcp.txt" <<'EOF'
dhcp.@host[0]=host
dhcp.@host[0].name='boiler-plug'
dhcp.@host[0].mac='11:22:33:44:55:66'
dhcp.@host[0].ip='192.168.1.50'
dhcp.@host[1]=host
dhcp.@host[1].name='hall-relay-noip'
dhcp.@host[1].mac='22:33:44:55:66:77'
EOF
cat > "$TMP/dhcp.leases" <<'EOF'
1700000000 11:22:33:44:55:66 192.168.1.50 boiler-plug *
1700000000 22:33:44:55:66:77 192.168.1.51 hall-relay *
1700000000 44:55:66:77:88:99 192.168.1.53 smart-lamp *
EOF
echo "192.168.1.52 dev br-lan lladdr 33:44:55:66:77:88 REACHABLE" > "$TMP/neigh_192.168.1.52"
printf 'fe80::dead:beef dev br-lan lladdr 66:77:88:99:aa:bb REACHABLE\n192.168.1.54 dev br-lan lladdr 66:77:88:99:aa:bb REACHABLE\n' > "$TMP/neigh_fe80_mix"
echo "fe80::cafe:babe dev br-lan lladdr 77:88:99:aa:bb:cc REACHABLE" > "$TMP/neigh_fe80_only"
assert_eq "$(resolve_mac_to_ip 11:22:33:44:55:66)" "192.168.1.50" "resolve_mac_to_ip via matching lease/static dhcp"
assert_eq "$(resolve_mac_to_ip 22:33:44:55:66:77)" "192.168.1.51" "resolve_mac_to_ip via dhcp.leases"
assert_eq "$(resolve_mac_to_ip 33:44:55:66:77:88)" "192.168.1.52" "resolve_mac_to_ip via ip neigh"
assert_eq "$(resolve_mac_to_ip 66:77:88:99:aa:bb)" "192.168.1.54" "resolve_mac_to_ip prefers IPv4 over fe80::"
# Live-first priority: active dhcp.leases (.88) must override unrenewed static UCI (.50), while static-only UCI (.60) works as post-reboot fallback
cp "$TMP/dhcp.leases" "$TMP/dhcp.leases.bak"
cp "$TMP/uci_dhcp.txt" "$TMP/uci_dhcp.txt.bak"
sed 's/192\.168\.1\.50/192.168.1.88/' "$TMP/dhcp.leases.bak" > "$TMP/dhcp.leases"
cat >> "$TMP/uci_dhcp.txt" <<'EOF'
dhcp.@host[2]=host
dhcp.@host[2].name='reboot-only-plug'
dhcp.@host[2].mac='aa:bb:cc:11:22:33'
dhcp.@host[2].ip='192.168.1.60'
EOF
assert_eq "$(resolve_mac_to_ip 11:22:33:44:55:66)" "192.168.1.88" "resolve_mac_to_ip must prefer live dhcp.leases IP over unrenewed static UCI IP"
assert_eq "$(resolve_mac_to_ip aa:bb:cc:11:22:33)" "192.168.1.60" "resolve_mac_to_ip must fall back to static UCI IP when absent from dhcp.leases and ip neigh"
mv -f "$TMP/dhcp.leases.bak" "$TMP/dhcp.leases"
mv -f "$TMP/uci_dhcp.txt.bak" "$TMP/uci_dhcp.txt"
if resolve_mac_to_ip 77:88:99:aa:bb:cc >/dev/null 2>&1; then
	echo "FAIL: resolve_mac_to_ip must reject bare link-local fe80::" >&2
	exit 1
fi
if is_valid_ipv6 "de:ad:be:ef:01:02" || is_valid_ip "de:ad:be:ef:01:02"; then
	echo "FAIL: MAC address must never pass is_valid_ipv6 / is_valid_ip" >&2
	exit 1
fi
if is_valid_ipv6 "fe80::1" || is_valid_ipv6 "::" || is_valid_ipv6 "1:2:3:4:5:6:7::8"; then
	echo "FAIL: bare link-local fe80::1, ::, and 8-group-with-:: must be rejected by is_valid_ipv6" >&2
	exit 1
fi
is_valid_ipv6 "::1" || { echo "FAIL: ::1 should pass is_valid_ipv6" >&2; exit 1; }
is_valid_ipv6 "1:2:3:4:5:6::7" || { echo "FAIL: 7-group compressed IPv6 should pass" >&2; exit 1; }
is_valid_ipv6 "2001:db8::50" || { echo "FAIL: compressed IPv6 2001:db8::50 should pass" >&2; exit 1; }
is_valid_ipv6 "2001:0db8:0000:0000:0000:0000:0000:0001" || { echo "FAIL: full 8-group IPv6 should pass" >&2; exit 1; }

# Custom hook without hooks_stopped_svcs when leds=0, downshift=0, cpufreq=0: must not double-fire, pass OWL_EVENT/OWL_REASON, and run owl-off.sh on restore
cat > "$MOCK_ETC/owl.d/owl-on.sh" <<EOF
#!/bin/sh
echo "on:\${OWL_EVENT}:\${OWL_REASON}" >> "$TMP/hook_calls.log"
EOF
cat > "$MOCK_ETC/owl.d/owl-off.sh" <<EOF
#!/bin/sh
echo "off:\${OWL_EVENT}:\${OWL_REASON}" >> "$TMP/hook_calls.log"
EOF
chmod 755 "$MOCK_ETC/owl.d/owl-on.sh" "$MOCK_ETC/owl.d/owl-off.sh"
MANAGE_LEDS=0; DOWNSHIFT_2500M=0; MANAGE_CPUFREQ=0
rm -f "$LED_BAK" "$PORTS_BAK" "$CPUFREQ_BAK" "$HOOK_MARK" "$MOCK_STATE/hooks_stopped_svcs" "$TMP/hook_calls.log"
apply_owl_stage1 "outage"
apply_owl_stage1 "outage"
assert_eq "$(wc -l < "$TMP/hook_calls.log" | tr -d ' ')" "1" "custom hook must run only once across repeated apply_owl_stage1"
[ -f "$HOOK_MARK" ] || { echo "FAIL: hook.active marker missing" >&2; exit 1; }
restore_normal 0 "recovery"
assert_eq "$(tr '\n' ' ' < "$TMP/hook_calls.log")" "on:on:outage off:off:recovery " "restore_normal must pass OWL_EVENT/OWL_REASON and invoke owl-off.sh via hook.active"
[ ! -f "$HOOK_MARK" ] || { echo "FAIL: hook.active marker must be removed after restore_normal" >&2; exit 1; }
rm -f "$MOCK_ETC/owl.d/owl-on.sh" "$MOCK_ETC/owl.d/owl-off.sh" "$TMP/hook_calls.log"
load_config

# Optional owl-notify.sh tests (Option 1 direct Telegram + Option 2 Cloudflare Worker + security guards)
NOTIFY_SCR="$REPO_ROOT/openwrt/examples/owl-notify.sh"
mkdir -p "$TMP/uf_bin"
cat > "$TMP/uf_bin/uclient-fetch" <<EOF
#!/bin/sh
if [ "\$1" = "--help" ]; then
	echo "help" >> "$TMP/uf_help_calls.log"
	[ "\${MOCK_NO_HEADER:-0}" = "1" ] && echo "Usage: uclient-fetch [--post-file=FILE]" || echo "Usage: uclient-fetch [--header=HDR] [--post-file=FILE]"
	exit 0
fi
hdr=""; pfile=""; url=""
for a in "\$@"; do
	case "\$a" in
		--header=*) hdr="\${a#--header=}" ;;
		--post-file=*) pfile="\${a#--post-file=}" ;;
		https://*|http://*) url="\$a" ;;
	esac
done
body=""
[ -n "\$pfile" ] && [ -r "\$pfile" ] && body="\$(cat "\$pfile")"
if [ -f "$TMP/uf_fail_once" ]; then
	pat="\$(cat "$TMP/uf_fail_once")"
	case "\$body" in
		*"\$pat"*)
			rm -f "$TMP/uf_fail_once"
			printf 'FAIL|%s|%s|%s\n' "\$url" "\$hdr" "\$body" >> "$TMP/notify_http.log"
			exit 1
			;;
	esac
fi
printf '%s|%s|%s\n' "\$url" "\$hdr" "\$body" >> "$TMP/notify_http.log"
exit 0
EOF
chmod +x "$TMP/uf_bin/uclient-fetch"

# Option 1: Direct Telegram multi-chat + thread_id only on -100 supergroup + manual suppression + duration tracking
cat > "$TMP/notify_tg.conf" <<'EOF'
NOTIFY_MODE='telegram'
NOTIFY_LANG='uk'
ROUTER_NAME='TestRouter'
TG_BOT_TOKEN='123456:AAHtest_token-123'
TG_CHAT_IDS='111111 -100999888'
TG_THREAD_ID='42'
TG_NOTIFY_MANUAL='0'
EOF
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_tg.conf" OWL_EVENT=on OWL_REASON=manual OWL_PROFILE=aggressive sh "$NOTIFY_SCR" event
[ ! -s "$TMP/notify_http.log" ] || { echo "FAIL: TG_NOTIFY_MANUAL=0 must suppress manual button alerts" >&2; exit 1; }
echo "100.00 50.00" > "$TMP/mock_up"
PATH="$TMP/uf_bin:$PATH" OWL_PROC_UPTIME="$TMP/mock_up" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_tg.conf" OWL_EVENT=on OWL_REASON=outage OWL_PROFILE=aggressive sh "$NOTIFY_SCR" event
grep -q "https://api.telegram.org/bot123456:AAHtest_token-123/sendMessage||chat_id=111111&disable_web_page_preview=true&text=" "$TMP/notify_http.log" || { echo "FAIL: direct Telegram DM post missing" >&2; exit 1; }
if grep "chat_id=111111&" "$TMP/notify_http.log" | grep -q "message_thread_id="; then
	echo "FAIL: message_thread_id must NOT be attached to private DM chat_id" >&2
	exit 1
fi
grep -q "chat_id=-100999888&.*&message_thread_id=42" "$TMP/notify_http.log" || { echo "FAIL: direct Telegram supergroup post missing thread_id=42" >&2; exit 1; }
assert_eq "$(cat "$MOCK_STATE/outage_since" 2>/dev/null || true)" "up:100" "outage_since must record monotonic /proc/uptime"
echo "460.00 200.00" > "$TMP/mock_up"
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_PROC_UPTIME="$TMP/mock_up" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_tg.conf" OWL_EVENT=off OWL_REASON=recovery OWL_PROFILE=aggressive sh "$NOTIFY_SCR" event
grep -q "chat_id=111111&.*6%20" "$TMP/notify_http.log" || { echo "FAIL: recovery Telegram alert missing 6m monotonic uptime duration" >&2; exit 1; }
[ ! -f "$MOCK_STATE/outage_since" ] || { echo "FAIL: outage_since must be cleaned after recovery" >&2; exit 1; }
rm -f "$TMP/mock_up"

# Partial multi-chat retry: fail only -100999888 on attempt 1 -> chat 111111 must NOT receive duplicate on retry
: > "$TMP/notify_http.log"
printf '%s' 'chat_id=-100999888&' > "$TMP/uf_fail_once"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_tg.conf" OWL_EVENT=on OWL_REASON=outage OWL_PROFILE=aggressive sh "$NOTIFY_SCR" event
assert_eq "$(grep -c '^https://.*chat_id=111111&' "$TMP/notify_http.log")" "1" "partial retry must NOT duplicate send to already-delivered chat 111111"
assert_eq "$(grep -c '^FAIL|.*chat_id=-100999888&' "$TMP/notify_http.log")" "1" "chat -100999888 should fail once"
assert_eq "$(grep -c '^https://.*chat_id=-100999888&' "$TMP/notify_http.log")" "1" "chat -100999888 must succeed on targeted retry"
rm -f "$MOCK_STATE/outage_since"

# Security: invalid HTTP (non-HTTPS) CF_WORKER_URL and invalid token must never call uclient-fetch
cat > "$TMP/notify_bad.conf" <<'EOF'
NOTIFY_MODE='cloudflare'
CF_WORKER_URL='http://insecure.example.com'
ROUTER_SECRET='0123456789abcdef0123456789abcdef'
EOF
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_bad.conf" sh "$NOTIFY_SCR" test || true
[ ! -s "$TMP/notify_http.log" ] || { echo "FAIL: non-HTTPS CF_WORKER_URL must be rejected" >&2; exit 1; }

# Option 2: Cloudflare Worker Bearer header + ts= field + cached --help + OpenWrt 22.03 body fallback + heartbeat
cat > "$TMP/notify_cf.conf" <<'EOF'
NOTIFY_MODE='cloudflare'
NOTIFY_LANG='en'
ROUTER_NAME='TestRouter'
CF_WORKER_URL='https://owl-notify.example.workers.dev/'
ROUTER_SECRET='0123456789abcdef0123456789abcdef'
EOF
: > "$TMP/notify_http.log"
: > "$TMP/uf_help_calls.log"
printf '%s' 'reason=test' > "$TMP/uf_fail_once"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_cf.conf" sh "$NOTIFY_SCR" test
grep -qE "^https://owl-notify.example.workers.dev/event\|Authorization: Bearer 0123456789abcdef0123456789abcdef\|event=on&reason=test&.*&router=TestRouter&ts=[0-9]+$" "$TMP/notify_http.log" || { echo "FAIL: Cloudflare Worker Bearer header event post with ts= failed" >&2; exit 1; }
assert_eq "$(wc -l < "$TMP/uf_help_calls.log" | tr -d ' ')" "1" "uclient-fetch --help capability must be cached across retries"
: > "$TMP/notify_http.log"
printf 'ONLINE\n' > "$MOCK_STATE/grid"
MOCK_NO_HEADER=1 PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_cf.conf" sh "$NOTIFY_SCR" heartbeat
grep -q "https://owl-notify.example.workers.dev/heartbeat||grid=online&.*&token=0123456789abcdef0123456789abcdef" "$TMP/notify_http.log" || { echo "FAIL: Cloudflare Worker 22.03 POST-body token fallback failed" >&2; exit 1; }
rm -f "$MOCK_STATE/grid"

# Zero-fork /proc/sys/kernel/hostname fast-path + (none) fallback + curl -K - secret-free argv test
cat > "$TMP/notify_host.conf" <<'EOF'
NOTIFY_MODE='cloudflare'
NOTIFY_LANG='en'
CF_WORKER_URL='https://owl-notify.example.workers.dev'
ROUTER_SECRET='fedcba9876543210fedcba9876543210'
EOF
printf 'FastKernelRouter\n' > "$TMP/proc_hostname"
: > "$TMP/notify_http.log"
: > "$TMP/uci_calls.log"
PATH="$TMP/uf_bin:$PATH" OWL_PROC_HOSTNAME="$TMP/proc_hostname" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_host.conf" sh "$NOTIFY_SCR" test
grep -q "router=FastKernelRouter" "$TMP/notify_http.log" || { echo "FAIL: /proc/sys/kernel/hostname fast-path did not set router name" >&2; exit 1; }
if grep -q "get system.@system" "$TMP/uci_calls.log" 2>/dev/null; then
	echo "FAIL: /proc/sys/kernel/hostname fast-path must avoid calling uci" >&2
	exit 1
fi
printf '(none)\n' > "$TMP/proc_hostname"
printf 'FallbackUciRouter\n' > "$TMP/uci_system.@system[0].hostname"
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_PROC_HOSTNAME="$TMP/proc_hostname" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_host.conf" sh "$NOTIFY_SCR" test
grep -q "router=FallbackUciRouter" "$TMP/notify_http.log" || { echo "FAIL: (none) kernel hostname must fall back to uci hostname" >&2; exit 1; }
rm -f "$TMP/proc_hostname" "$TMP/uci_system.@system[0].hostname"

# curl -K - fallback: secret & URL passed via stdin, never in argv
mkdir -p "$TMP/curl_bin"
cat > "$TMP/curl_bin/curl" <<EOF
#!/bin/sh
printf 'ARGV:%s\n' "\$*" >> "$TMP/curl_check.log"
cat >> "$TMP/curl_check.log"
exit 0
EOF
chmod +x "$TMP/curl_bin/curl"
: > "$TMP/curl_check.log"
PATH="$TMP/curl_bin:$MOCK_BIN:/usr/bin:/bin" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_host.conf" sh "$NOTIFY_SCR" test
if grep '^ARGV:' "$TMP/curl_check.log" | grep -q "fedcba9876543210"; then
	echo "FAIL: curl must pass ROUTER_SECRET via stdin (-K -), never in command-line argv" >&2
	exit 1
fi
grep -q '^header = "Authorization: Bearer fedcba9876543210fedcba9876543210"$' "$TMP/curl_check.log" || { echo "FAIL: curl -K - stdin missing Authorization header" >&2; exit 1; }
rm -f "$TMP/notify_tg.conf" "$TMP/notify_bad.conf" "$TMP/notify_cf.conf" "$TMP/notify_host.conf" "$TMP/notify_http.log" "$TMP/uf_help_calls.log" "$TMP/curl_check.log"

# Hook timeout & owl-off.sh service-name injection guard
cat > "$MOCK_ETC/owl.d/owl-hang.sh" <<'EOF'
#!/bin/sh
sleep 15
EOF
chmod 755 "$MOCK_ETC/owl.d/owl-hang.sh"
HOOK_TIMEOUT=1
run_hook "$MOCK_ETC/owl.d/owl-hang.sh" || true
HOOK_TIMEOUT=15
rm -f "$MOCK_ETC/owl.d/owl-hang.sh"

printf '../../tmp/evil_svc\n;reboot\ntransmission\n' > "$MOCK_STATE/hooks_stopped_svcs"
OWL_STATE_DIR="$MOCK_STATE" sh "$REPO_ROOT/openwrt/examples/owl-off.sh"
[ ! -f "$MOCK_STATE/hooks_stopped_svcs" ] || { echo "FAIL: owl-off.sh did not clean hooks_stopped_svcs" >&2; exit 1; }

# CANARY_IPS fast-path must skip uci show dhcp when static IP answers, and still fall back to CANARY_MACS if IP is dead
CANARY_IPS="192.168.1.50"; CANARY_SW_PORTS=""; CANARY_NET_IFACES=""; CANARY_MACS="22:33:44:55:66:77"
touch "$TMP/ping_ok_192.168.1.50"
: > "$TMP/uci_calls.log"
check_grid_online || { echo "FAIL: alive CANARY_IPS fast-path should be online" >&2; exit 1; }
if grep -q "show dhcp" "$TMP/uci_calls.log"; then
	echo "FAIL: CANARY_IPS fast-path must NOT invoke uci show dhcp when static IP already replies" >&2
	exit 1
fi
rm -f "$TMP/ping_ok_192.168.1.50"
touch "$TMP/ping_ok_192.168.1.51"
check_grid_online || { echo "FAIL: dead CANARY_IPS must fall back to CANARY_MACS resolution" >&2; exit 1; }
if grep -q "show dhcp" "$TMP/uci_calls.log"; then
	echo "FAIL: live dhcp.leases CANARY_MACS resolution must NOT need uci show dhcp" >&2
	exit 1
fi
rm -f "$TMP/ping_ok_192.168.1.51"
if check_grid_online; then
	echo "FAIL: dead CANARY_IPS + dead CANARY_MACS should be offline" >&2
	exit 1
fi
# Reboot fallback: MAC only in static UCI (absent from dhcp.leases and ip neigh) queries uci show dhcp
cp "$TMP/uci_dhcp.txt" "$TMP/uci_dhcp.txt.bak"
cat >> "$TMP/uci_dhcp.txt" <<'EOF'
dhcp.@host[2]=host
dhcp.@host[2].name='static-only-canary'
dhcp.@host[2].mac='aa:bb:cc:11:22:33'
dhcp.@host[2].ip='192.168.1.60'
EOF
CANARY_IPS=""; CANARY_MACS="aa:bb:cc:11:22:33"
: > "$TMP/uci_calls.log"
touch "$TMP/ping_ok_192.168.1.60"
check_grid_online || { echo "FAIL: static-UCI-only CANARY_MACS fallback should be online" >&2; exit 1; }
grep -q "show dhcp" "$TMP/uci_calls.log" || { echo "FAIL: static-UCI-only CANARY_MACS must fall back to uci show dhcp" >&2; exit 1; }
rm -f "$TMP/ping_ok_192.168.1.60"
mv -f "$TMP/uci_dhcp.txt.bak" "$TMP/uci_dhcp.txt"
CANARY_IPS=""; CANARY_SW_PORTS=""; CANARY_NET_IFACES=""; CANARY_MACS="22:33:44:55:66:77"
touch "$TMP/ping_ok_192.168.1.51"
check_grid_online || { echo "FAIL: alive canary_mac-only should be online" >&2; exit 1; }
rm -f "$TMP/ping_ok_192.168.1.51"
if check_grid_online; then
	echo "FAIL: dead canary_mac-only should be offline" >&2
	exit 1
fi

# Test 3f: Auto-protection for custom / reassigned WAN ports (DSA VLAN, bridge-vlan, firewall wan* zone, ubus/route, Dumb AP)
mkdir -p "$MOCK_SYS/net/lan1" "$MOCK_SYS/net/lan4" "$MOCK_SYS/net/lan4.100" "$MOCK_SYS/net/br-lan/brif" "$MOCK_SYS/net/br-lan.2" "$MOCK_SYS/net/eth2" "$MOCK_SYS/net/eth3"
touch "$MOCK_SYS/net/lan1/device" "$MOCK_SYS/net/lan4/device" "$MOCK_SYS/net/eth2/device" "$MOCK_SYS/net/eth3/device"
echo "1" > "$MOCK_SYS/net/lan1/carrier"; echo "2500" > "$MOCK_SYS/net/lan1/speed"
echo "1" > "$MOCK_SYS/net/lan4/carrier"; echo "2500" > "$MOCK_SYS/net/lan4/speed"
echo "1" > "$MOCK_SYS/net/eth2/carrier"; echo "2500" > "$MOCK_SYS/net/eth2/speed"
echo "1" > "$MOCK_SYS/net/eth3/carrier"; echo "2500" > "$MOCK_SYS/net/eth3/speed"
: > "$MOCK_SYS/net/lan4.100/lower_lan4"
: > "$MOCK_SYS/net/br-lan/brif/lan1"
: > "$MOCK_SYS/net/br-lan/brif/eth1"
: > "$MOCK_SYS/net/br-lan.2/lower_br-lan"

# 3f-1: Reassigned DSA WAN lan4.100 -> protects lan4, leaves eth1 2.5G LAN downshiftable
cat > "$TMP/uci_network.txt" <<'EOF'
network.lan=interface
network.lan.device='br-lan'
network.wan=interface
network.wan.device='lan4.100'
network.wan6=interface
network.wan6.device='@wan'
EOF
load_config
is_port_protected "lan4" || { echo "FAIL: reassigned DSA WAN lan4.100 must auto-protect lan4" >&2; exit 1; }
if is_port_protected "eth1"; then
	echo "FAIL: eth1 must stay eligible when wan is lan4.100" >&2
	exit 1
fi
: > "$TMP/ethtool_calls.log"
rm -f "$MOCK_STATE/ports.bak"
ports_downshift
grep -q "eth1 speed 1000" "$TMP/ethtool_calls.log" || { echo "FAIL: eth1 2.5G LAN should downshift" >&2; exit 1; }
if grep -q "lan4 speed" "$TMP/ethtool_calls.log"; then
	echo "FAIL: auto-protected reassigned WAN lan4 must NEVER downshift" >&2
	exit 1
fi
rm -f "$MOCK_STATE/ports.bak"
: > "$TMP/ethtool_calls.log"

# 3f-2: DSA bridge-vlan br-lan.2 -> protects ONLY lan4, NOT lan1
cat > "$TMP/uci_network.txt" <<'EOF'
network.@device[0]=device
network.@device[0].name='br-lan'
network.@device[0].ports='lan1' 'lan2' 'lan3' 'lan4'
network.@bridge-vlan[0]=bridge-vlan
network.@bridge-vlan[0].device='br-lan'
network.@bridge-vlan[0].vlan='1'
network.@bridge-vlan[0].ports='lan1:u*' 'lan2:u*'
network.@bridge-vlan[1]=bridge-vlan
network.@bridge-vlan[1].device='br-lan'
network.@bridge-vlan[1].vlan='2'
network.@bridge-vlan[1].ports='lan4:u*'
network.lan=interface
network.lan.device='br-lan.1'
network.wan=interface
network.wan.device='br-lan.2'
EOF
load_config
is_port_protected "lan4" || { echo "FAIL: bridge-vlan br-lan.2 must auto-protect lan4" >&2; exit 1; }
if is_port_protected "lan1"; then
	echo "FAIL: bridge-vlan br-lan.2 must NOT falsely protect LAN port lan1" >&2
	exit 1
fi

# 3f-3: Custom named WAN (isp2) in firewall wan zone -> br-wan2 bridging eth2
cat > "$TMP/uci_firewall.txt" <<'EOF'
firewall.@zone[0]=zone
firewall.@zone[0].name='lan'
firewall.@zone[0].network='lan'
firewall.@zone[1]=zone
firewall.@zone[1].name='wan'
firewall.@zone[1].network='wan' 'isp2'
EOF
cat > "$TMP/uci_network.txt" <<'EOF'
network.lan=interface
network.lan.device='br-lan'
network.isp2=interface
network.isp2.device='br-wan2'
network.@device[1]=device
network.@device[1].name='br-wan2'
network.@device[1].ports='eth2'
EOF
load_config
is_port_protected "eth2" || { echo "FAIL: custom firewall wan zone isp2 -> br-wan2 must protect eth2" >&2; exit 1; }

# 3f-4: Dynamic ubus default route + 8021q named device -> eth3
rm -f "$TMP/uci_firewall.txt"
cat > "$TMP/uci_network.txt" <<'EOF'
network.lan=interface
network.lan.device='br-lan'
network.wan_vlan=device
network.wan_vlan.name='wan_vlan'
network.wan_vlan.ifname='eth3'
EOF
cat > "$TMP/network_dump.json" <<'EOF'
{
  "interface": [
    {"interface": "lan", "device": "br-lan", "l3_device": "br-lan", "route": []},
    {"interface": "uplink9", "device": "wan_vlan", "l3_device": "wan_vlan", "route": [{"target": "0.0.0.0", "mask": 0}]}
  ]
}
EOF
cat > "$TMP/ip_route_default.txt" <<'EOF'
default via 10.0.0.1 dev wan_vlan
192.168.50.0/24 dev br-guest proto kernel scope link src 192.168.50.1
fe80::/64 dev eth2 proto kernel metric 256
EOF
mkdir -p "$MOCK_SYS/net/br-guest/brif"
: > "$MOCK_SYS/net/br-guest/brif/eth2"
load_config
is_port_protected "eth3" || { echo "FAIL: ubus default route + 8021q named device must protect eth3" >&2; exit 1; }
if is_port_protected "eth2"; then
	echo "FAIL: BusyBox full routing table dump must NOT pollute auto_protected_ports with non-default eth2" >&2
	exit 1
fi
case " $AUTO_PROTECTED_PORTS " in
	*" eth2 "*|*" br-guest "*)
		echo "FAIL: BusyBox full routing table dump must NOT add br-guest or eth2 to AUTO_PROTECTED_PORTS ($AUTO_PROTECTED_PORTS)" >&2
		exit 1
		;;
esac
PROBE_RT_OUT="$(sh "$PROBE" --local)"
if printf '%s\n' "$PROBE_RT_OUT" | grep -E '^(default_route|wan_ports)=' | grep -qE 'br-guest|eth2'; then
	echo "FAIL: probe_router must filter BusyBox ip route output to \$1 == default only" >&2
	exit 1
fi
rm -rf "$MOCK_SYS/net/br-guest"

# 3f-5: Dumb AP default route on br-lan must NOT sweep LAN ports (eth1/lan1)
rm -f "$TMP/network_dump.json"
cat > "$TMP/uci_network.txt" <<'EOF'
network.lan=interface
network.lan.device='br-lan'
EOF
echo "default via 192.168.1.1 dev br-lan" > "$TMP/ip_route_default.txt"
load_config
if is_port_protected "lan1" || is_port_protected "eth1"; then
	echo "FAIL: Dumb AP br-lan default route must NOT block LAN ports" >&2
	exit 1
fi

# 3f-5b: Dumb AP WITH bridge fdb entry for gateway 192.168.1.1 on lan1 -> protects ONLY lan1 (not eth2), and ignores other bridges (br-guest)
echo "192.168.1.1 dev br-lan lladdr aa:bb:cc:00:00:01 REACHABLE" > "$TMP/neigh_192.168.1.1"
printf 'aa:bb:cc:00:00:01 dev eth2 master br-guest\naa:bb:cc:00:00:01 dev lan1 master br-lan\n' > "$TMP/bridge_fdb.txt"
load_config
is_port_protected "lan1" || { echo "FAIL: Dumb AP gateway physical uplink port lan1 must be auto-protected via bridge fdb" >&2; exit 1; }
if is_port_protected "eth2"; then
	echo "FAIL: Dumb AP non-gateway / different-bridge port eth2 must remain eligible" >&2
	exit 1
fi
rm -f "$TMP/neigh_192.168.1.1" "$TMP/bridge_fdb.txt"

# 3f-6: Check --status and probe_router.sh output for reassigned WAN visibility
cat > "$TMP/uci_network.txt" <<'EOF'
network.lan=interface
network.lan.device='br-lan'
network.wan=interface
network.wan.device='lan4.100'
EOF
echo "default via 10.0.0.1 dev lan4.100" > "$TMP/ip_route_default.txt"
sh "$DAEMON" --status | grep -qE "auto_protected_ports=.*lan4" || { echo "FAIL: --status must report auto_protected_ports including lan4" >&2; exit 1; }
sh "$PROBE" --local | grep -qE "wan_ports=.*lan4" || { echo "FAIL: probe_router must report wan_ports including lan4" >&2; exit 1; }

# 3f-7: DSA CPU/conduit master port (eth9 feeding lan1 via DEVTYPE=dsa + iflink) & SFP fiber port (eth8 2500baseX without 1000baseT) must NEVER downshift
mkdir -p "$MOCK_SYS/net/eth9" "$MOCK_SYS/net/eth8"
touch "$MOCK_SYS/net/eth9/device" "$MOCK_SYS/net/eth8/device" "$TMP/ethtool_fiber_eth8"
echo "99" > "$MOCK_SYS/net/eth9/ifindex"
echo "1" > "$MOCK_SYS/net/eth9/carrier"; echo "2500" > "$MOCK_SYS/net/eth9/speed"
echo "1" > "$MOCK_SYS/net/eth8/carrier"; echo "2500" > "$MOCK_SYS/net/eth8/speed"
printf 'DEVTYPE=dsa\n' > "$MOCK_SYS/net/lan1/uevent"
echo "5" > "$MOCK_SYS/net/lan1/ifindex"
echo "99" > "$MOCK_SYS/net/lan1/iflink"
load_config
is_port_protected "eth9" || { echo "FAIL: DSA CPU conduit port eth9 must be auto-protected via DEVTYPE=dsa + iflink" >&2; exit 1; }
: > "$TMP/ethtool_calls.log"
rm -f "$MOCK_STATE/ports.bak"
ports_downshift
if grep -qE "(eth9|eth8) speed" "$TMP/ethtool_calls.log"; then
	echo "FAIL: DSA conduit eth9 and fiber-only SFP eth8 must NEVER be downshifted" >&2
	exit 1
fi
rm -rf "$MOCK_SYS/net/eth9" "$MOCK_SYS/net/eth8" "$TMP/ethtool_fiber_eth8" "$MOCK_STATE/ports.bak"
: > "$TMP/ethtool_calls.log"

# Form-parameter injection guard, cold-boot grid=unknown / warmup grid=offline, and FORCE_NORMAL override_grid=OFFLINE reporting in owl-notify.sh heartbeat
cat > "$TMP/notify_inj.conf" <<'EOF'
NOTIFY_MODE='cloudflare'
CF_WORKER_URL='https://owl-notify.example.workers.dev'
ROUTER_SECRET='0123456789abcdef0123456789abcdef'
EOF
rm -f "$MOCK_STATE/grid" "$MOCK_STATE/override" "$MOCK_STATE/override_grid"
printf 'OWL_STAGE1&reason=outage\n' > "$MOCK_STATE/state"
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_inj.conf" sh "$NOTIFY_SCR" heartbeat
grep -q "grid=unknown&state=NORMAL&override=AUTO&" "$TMP/notify_http.log" || { echo "FAIL: owl-notify.sh must sanitize poisoned state file and report grid=unknown when live grid is absent" >&2; exit 1; }
printf 'NORMAL\n' > "$MOCK_STATE/state"
printf 'OFFLINE\n' > "$MOCK_STATE/grid"
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_inj.conf" sh "$NOTIFY_SCR" heartbeat
grep -q "grid=offline&state=NORMAL&override=AUTO&" "$TMP/notify_http.log" || { echo "FAIL: heartbeat during 90s post-reboot warmup with live grid=OFFLINE must report grid=offline (not false online)" >&2; exit 1; }
rm -f "$MOCK_STATE/grid"
printf 'NORMAL\n' > "$MOCK_STATE/state"
printf 'FORCE_NORMAL\n' > "$MOCK_STATE/override"
printf 'OFFLINE\n' > "$MOCK_STATE/override_grid"
: > "$TMP/notify_http.log"
PATH="$TMP/uf_bin:$PATH" OWL_NOTIFY_SYNC=1 OWL_STATE_DIR="$MOCK_STATE" OWL_NOTIFY_CONF="$TMP/notify_inj.conf" sh "$NOTIFY_SCR" heartbeat
grep -q "grid=offline&state=NORMAL&override=FORCE_NORMAL&" "$TMP/notify_http.log" || { echo "FAIL: heartbeat must report grid=offline when FORCE_NORMAL is active during real blackout" >&2; exit 1; }
rm -f "$TMP/notify_inj.conf" "$TMP/notify_http.log" "$MOCK_STATE/state" "$MOCK_STATE/override" "$MOCK_STATE/override_grid" "$MOCK_STATE/grid"

# Clean up Test 3f extras before Section 4
rm -rf "$MOCK_SYS/net/lan1" "$MOCK_SYS/net/lan4" "$MOCK_SYS/net/lan4.100" "$MOCK_SYS/net/br-lan" "$MOCK_SYS/net/br-lan.2" "$MOCK_SYS/net/eth2" "$MOCK_SYS/net/eth3" \
	"$TMP/uci_network.txt" "$TMP/uci_firewall.txt" "$TMP/network_dump.json" "$TMP/ip_route_default.txt"
load_config
echo "  [OK] Unit tests passed"

echo "=== 4. Full CLI integration: --check-config, --test-owl, --restore ==="
sh "$DAEMON" --check-config >/dev/null
sh "$DAEMON" --test-owl >/dev/null
assert_eq "$(cat "$MOCK_STATE/state")" "OWL_STAGE2" "test-owl enters OWL_STAGE2"
assert_eq "$(cat "$MOCK_STATE/radios_down")" "radio0" "radio0 recorded down"
assert_eq "$(cat "$MOCK_SYS/cpufreq/policy0/scaling_governor")" "schedutil" "ARM cpufreq switched to schedutil"
assert_eq "$(cat "$MOCK_SYS/leds/amber:wan/brightness")" "0" "amber LED turned off"
grep -q "timer" "$MOCK_SYS/leds/green:power/trigger" || { echo "FAIL: power heartbeat trigger" >&2; exit 1; }
grep -q "eth1 speed 1000" "$TMP/ethtool_calls.log" || { echo "FAIL: 2.5G downshift not called" >&2; exit 1; }
if grep -q "eth0 speed" "$TMP/ethtool_calls.log"; then
	echo "FAIL: eth0 (CPU switch port) must never be downshifted!" >&2
	exit 1
fi

sh "$DAEMON" --restore >/dev/null
assert_eq "$(cat "$MOCK_STATE/state")" "NORMAL" "restore returns NORMAL"
assert_eq "$(cat "$MOCK_SYS/cpufreq/policy0/scaling_governor")" "performance" "cpufreq restored"
assert_eq "$(cat "$MOCK_SYS/leds/green:wlan5g/device_name")" "phy0-ap0" "netdev LED device_name restored"
assert_eq "$(cat "$MOCK_SYS/leds/green:wlan5g/trigger")" "netdev" "netdev LED trigger restored"
grep -q "\[switch0\]" "$MOCK_SYS/leds/green:lan/trigger" || { echo "FAIL: switch0 LED trigger not active" >&2; exit 1; }
assert_eq "$(cat "$MOCK_SYS/leds/green:lan/port_mask")" "0x3c" "switch0 LED port_mask restored"
assert_eq "$(cat "$MOCK_SYS/leds/green:lan/mode")" "link tx rx" "switch0 LED mode restored"
grep -q "restart" "$TMP/led_init_calls.log" || { echo "FAIL: /etc/init.d/led restart not called" >&2; exit 1; }
grep -q -- "-s eth1 advertise 0x800000000028 autoneg on" "$TMP/ethtool_calls.log" || { echo "FAIL: ports_restore did not restore full 2.5G advertise bitmask" >&2; exit 1; }
[ ! -f "$MOCK_STATE/leds.bak" ] || { echo "FAIL: leds.bak still present" >&2; exit 1; }

# Verify profile='comfort' never disables 5/6 GHz during --test-owl
sed "s/option profile 'smart'/option profile 'comfort'/" "$MOCK_ETC/config/owl" > "$MOCK_ETC/config/owl.comfort"
mv -f "$MOCK_ETC/config/owl.comfort" "$MOCK_ETC/config/owl"
sh "$DAEMON" --test-owl >/dev/null
assert_eq "$(cat "$MOCK_STATE/state")" "OWL_STAGE1" "comfort --test-owl must stop at OWL_STAGE1"
[ ! -f "$MOCK_STATE/radios_down" ] || { echo "FAIL: comfort --test-owl must never bring down 5/6 GHz radios" >&2; exit 1; }
sh "$DAEMON" --restore >/dev/null
sed "s/option profile 'comfort'/option profile 'smart'/" "$MOCK_ETC/config/owl" > "$MOCK_ETC/config/owl.smart"
mv -f "$MOCK_ETC/config/owl.smart" "$MOCK_ETC/config/owl"
echo "  [OK] --test-owl (smart + comfort) & --restore passed"

echo "=== 5. Installer & Probe tests ==="
STAGE_ROOT="$TMP/stage_root"
mkdir -p "$STAGE_ROOT/etc/rc.button" "$STAGE_ROOT/overlay"
printf '#!/bin/sh\necho orig\n' > "$STAGE_ROOT/etc/rc.button/rfkill"
chmod +x "$STAGE_ROOT/etc/rc.button/rfkill"
sh "$INSTALLER" --root "$STAGE_ROOT" >/dev/null
[ -x "$STAGE_ROOT/usr/sbin/owld" ] || { echo "FAIL: installer missed daemon" >&2; exit 1; }
[ ! -e "$STAGE_ROOT/etc/owl.d/owl-notify.sh" ] || { echo "FAIL: default install must skip owl-notify.sh to save flash" >&2; exit 1; }
[ ! -e "$STAGE_ROOT/etc/rc.button/rfkill.orig" ] || { echo "FAIL: default install must keep button untouched (none)" >&2; exit 1; }
grep -q "orig" "$STAGE_ROOT/etc/rc.button/rfkill" || { echo "FAIL: default install modified rfkill button" >&2; exit 1; }
sh "$INSTALLER" --root "$STAGE_ROOT" --button auto --with-notify >/dev/null
[ -x "$STAGE_ROOT/etc/owl.d/owl-notify.sh" ] || { echo "FAIL: --with-notify must install /etc/owl.d/owl-notify.sh" >&2; exit 1; }
[ -f "$STAGE_ROOT/etc/rc.button/rfkill.orig" ] || { echo "FAIL: rfkill.orig backup missing" >&2; exit 1; }
grep -qxF "/usr/sbin/owld" "$STAGE_ROOT/etc/sysupgrade.conf" || { echo "FAIL: sysupgrade.conf missing daemon" >&2; exit 1; }
# In-place upgrade WITHOUT flags must preserve existing button handler AND refresh existing owl-notify.sh
printf '#!/bin/sh\necho old_stale_notify\n' > "$STAGE_ROOT/etc/owl.d/owl-notify.sh"
sh "$INSTALLER" --root "$STAGE_ROOT" >/dev/null
grep -q "openwrt-owl" "$STAGE_ROOT/etc/rc.button/rfkill" || { echo "FAIL: plain in-place install.sh upgrade must NOT wipe existing button handler" >&2; exit 1; }
grep -q "NOTIFY_MODE" "$STAGE_ROOT/etc/owl.d/owl-notify.sh" || { echo "FAIL: plain in-place install.sh upgrade must refresh existing owl-notify.sh" >&2; exit 1; }
# Explicit --button none re-install must restore previously overridden rfkill button
sh "$INSTALLER" --root "$STAGE_ROOT" --button none >/dev/null
[ ! -e "$STAGE_ROOT/etc/rc.button/rfkill.orig" ] || { echo "FAIL: --button none re-install must restore and remove rfkill.orig" >&2; exit 1; }
grep -q "orig" "$STAGE_ROOT/etc/rc.button/rfkill" || { echo "FAIL: --button none re-install did not restore original rfkill handler" >&2; exit 1; }
sh "$INSTALLER" --root "$STAGE_ROOT" --button auto >/dev/null
mkdir -p "$STAGE_ROOT/etc/crontabs"
printf 'NOTIFY_MODE=telegram\nTG_BOT_TOKEN=secret\n' > "$STAGE_ROOT/etc/owl.d/notify.conf"
printf '#!/bin/sh\n# managed-by: openwrt-owl-notify\n[ -x /etc/owl.d/owl-notify.sh ] && /etc/owl.d/owl-notify.sh event\nexit 0\n' > "$STAGE_ROOT/etc/owl.d/owl-on.sh"
printf '#!/bin/sh\necho custom_user_hook\n[ -x /etc/owl.d/owl-notify.sh ] && /etc/owl.d/owl-notify.sh event\nexit 0\n' > "$STAGE_ROOT/etc/owl.d/owl-off.sh"
chmod 755 "$STAGE_ROOT/etc/owl.d/owl-on.sh"
chmod 750 "$STAGE_ROOT/etc/owl.d/owl-off.sh"
OFF_MODE_PRE="$(ls -ln "$STAGE_ROOT/etc/owl.d/owl-off.sh" 2>/dev/null | awk 'NR==1 { print substr($1, 2, 9) }')"
printf '0 4 * * * /sbin/other-job\n*/5 * * * * /etc/owl.d/owl-notify.sh heartbeat\n' > "$STAGE_ROOT/etc/crontabs/root"
sh "$INSTALLER" --root "$STAGE_ROOT" --uninstall >/dev/null
[ ! -e "$STAGE_ROOT/usr/sbin/owld" ] || { echo "FAIL: uninstall left daemon" >&2; exit 1; }
[ ! -e "$STAGE_ROOT/etc/owl.d/owl-notify.sh" ] || { echo "FAIL: uninstall left owl-notify.sh" >&2; exit 1; }
[ ! -e "$STAGE_ROOT/etc/owl.d/notify.conf" ] || { echo "FAIL: uninstall left notify.conf secrets on flash" >&2; exit 1; }
[ ! -e "$STAGE_ROOT/etc/owl.d/owl-on.sh" ] || { echo "FAIL: uninstall must remove pure auto-generated owl-notify.sh wrapper" >&2; exit 1; }
[ -f "$STAGE_ROOT/etc/owl.d/owl-off.sh" ] || { echo "FAIL: uninstall must preserve custom user hook owl-off.sh" >&2; exit 1; }
if [ "$OFF_MODE_PRE" = "rwxr-x---" ]; then
	OFF_MODE_POST="$(ls -ln "$STAGE_ROOT/etc/owl.d/owl-off.sh" 2>/dev/null | awk 'NR==1 { print substr($1, 2, 9) }')"
	assert_eq "$OFF_MODE_POST" "rwxr-x---" "cleanup_notify_hook_wrapper must preserve custom 750 mode on user hooks"
fi
grep -q "custom_user_hook" "$STAGE_ROOT/etc/owl.d/owl-off.sh" || { echo "FAIL: uninstall corrupted custom command in owl-off.sh" >&2; exit 1; }
if grep -q "owl-notify.sh" "$STAGE_ROOT/etc/owl.d/owl-off.sh"; then
	echo "FAIL: uninstall must strip owl-notify.sh line from hybrid owl-off.sh" >&2
	exit 1
fi
sh -n "$STAGE_ROOT/etc/owl.d/owl-off.sh"
grep -qxF "/etc/owl.d" "$STAGE_ROOT/etc/sysupgrade.conf" || { echo "FAIL: uninstall must keep /etc/owl.d in sysupgrade.conf while custom hooks remain" >&2; exit 1; }
if grep -q "owl-notify.sh heartbeat" "$STAGE_ROOT/etc/crontabs/root"; then
	echo "FAIL: uninstall left stale owl-notify.sh heartbeat in crontab" >&2
	exit 1
fi
grep -q "/sbin/other-job" "$STAGE_ROOT/etc/crontabs/root" || { echo "FAIL: uninstall must preserve unrelated cron jobs" >&2; exit 1; }
grep -q "orig" "$STAGE_ROOT/etc/rc.button/rfkill" || { echo "FAIL: uninstall did not restore rfkill.orig" >&2; exit 1; }
rm -f "$STAGE_ROOT/etc/owl.d/owl-off.sh"

# Verify empty /etc/owl.d is removed on uninstall AND --remove-dhcp deletes ONLY owl_managed='1' hosts (handling @host[N] index shifting!)
sh "$INSTALLER" --root "$STAGE_ROOT" --with-notify >/dev/null
printf '#!/bin/sh\n[ -x /etc/owl.d/owl-notify.sh ] && /etc/owl.d/owl-notify.sh event\nexit 0\n' > "$STAGE_ROOT/etc/owl.d/owl-on.sh"
chmod 755 "$STAGE_ROOT/etc/owl.d/owl-on.sh"
mkdir -p "$TMP/uci_dhcp_bin"
cat > "$TMP/mock_dhcp.json" <<'EOF'
{
  "non_hosts": [{"sec": "lan", "type": "dhcp", "owl_managed": "1"}],
  "hosts": [
    {"name": "user-nas", "ip": "192.168.1.10", "owl_managed": "0"},
    {"name": "owl-plug1", "ip": "192.168.1.50", "owl_managed": "1"},
    {"name": "user-printer", "ip": "192.168.1.20", "owl_managed": ""},
    {"name": "owl-plug2", "ip": "192.168.1.51", "owl_managed": "1"}
  ]
}
EOF
cat > "$TMP/uci_dhcp_bin/uci" <<EOF
#!/bin/sh
"$PY" - "$TMP/mock_dhcp.json" "\$@" <<'PYEOF'
import json, re, sys
path = sys.argv[1]
args = sys.argv[2:]
data = json.load(open(path, encoding="utf-8"))
if args == ["show", "dhcp"]:
    for nh in data["non_hosts"]:
        print(f"dhcp.{nh['sec']}={nh['type']}")
        if nh.get("owl_managed"):
            print(f"dhcp.{nh['sec']}.owl_managed='{nh['owl_managed']}'")
    for i, h in enumerate(data["hosts"]):
        print(f"dhcp.@host[{i}]=host")
        print(f"dhcp.@host[{i}].name='{h['name']}'")
        print(f"dhcp.@host[{i}].ip='{h['ip']}'")
        if h.get("owl_managed"):
            print(f"dhcp.@host[{i}].owl_managed='{h['owl_managed']}'")
elif len(args) == 2 and args[0] == "delete":
    m = re.fullmatch(r"dhcp\.@host\[(\d+)\]", args[1])
    if m:
        idx = int(m.group(1))
        if 0 <= idx < len(data["hosts"]):
            data["hosts"].pop(idx)
            json.dump(data, open(path, "w", encoding="utf-8"))
    else:
        sys.exit(1)
elif args == ["commit", "dhcp"]:
    pass
PYEOF
EOF
chmod +x "$TMP/uci_dhcp_bin/uci"
OWL_TEST_UCI=1 PATH="$TMP/uci_dhcp_bin:$PATH" sh "$INSTALLER" --root "$STAGE_ROOT" --uninstall --remove-dhcp >/dev/null
[ ! -d "$STAGE_ROOT/etc/owl.d" ] || { echo "FAIL: empty /etc/owl.d should be removed on clean uninstall" >&2; exit 1; }
if grep -qxF "/etc/owl.d" "$STAGE_ROOT/etc/sysupgrade.conf" 2>/dev/null; then
	echo "FAIL: /etc/owl.d must be removed from sysupgrade.conf when directory is removed" >&2
	exit 1
fi
REMAINING_DHCP="$(PATH="$TMP/uci_dhcp_bin:$PATH" uci show dhcp)"
printf '%s\n' "$REMAINING_DHCP" | grep -q "user-nas" || { echo "FAIL: --remove-dhcp must NEVER delete user-nas host" >&2; exit 1; }
printf '%s\n' "$REMAINING_DHCP" | grep -q "user-printer" || { echo "FAIL: --remove-dhcp must NEVER delete user-printer host" >&2; exit 1; }
printf '%s\n' "$REMAINING_DHCP" | grep -q "dhcp.lan=dhcp" || { echo "FAIL: --remove-dhcp must NEVER delete non-host dhcp.lan section" >&2; exit 1; }
if printf '%s\n' "$REMAINING_DHCP" | grep -q "owl-plug"; then
	echo "FAIL: --remove-dhcp did not delete all owl_managed='1' hosts across index shift" >&2
	exit 1
fi

mkdir -p "$TMP/df0_bin"
cat > "$TMP/df0_bin/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1K-blocks Used Available Use% Mounted on"
echo "/dev/mtdblock6 832 832 0 100% /overlay"
EOF
chmod +x "$TMP/df0_bin/df"
if PATH="$TMP/df0_bin:$PATH" sh "$INSTALLER" --root "$STAGE_ROOT" --dry-run >/dev/null 2>&1; then
	echo "FAIL: installer must fail when /overlay has 0 KiB free" >&2
	exit 1
fi

# 96 KiB free: must fail fresh install (< 128 KiB JFFS2 GC reserve), but pass upgrade (>= 64 KiB when owld exists)
mkdir -p "$TMP/df96_bin"
cat > "$TMP/df96_bin/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1K-blocks Used Available Use% Mounted on"
echo "/dev/mtdblock6 832 736 96 88% /overlay"
EOF
chmod +x "$TMP/df96_bin/df"
if PATH="$TMP/df96_bin:$PATH" sh "$INSTALLER" --root "$STAGE_ROOT" >/dev/null 2>&1; then
	echo "FAIL: fresh install must fail when /overlay has < 128 KiB free" >&2
	exit 1
fi
sh "$INSTALLER" --root "$STAGE_ROOT" >/dev/null
PATH="$TMP/df96_bin:$PATH" sh "$INSTALLER" --root "$STAGE_ROOT" >/dev/null || { echo "FAIL: in-place upgrade with 96 KiB free should succeed" >&2; exit 1; }
sh "$INSTALLER" --root "$STAGE_ROOT" --uninstall >/dev/null

# Stock /rom/etc/rc.button/wps must NOT create wps.orig or pollute sysupgrade.conf, long-press (>3s) must delegate to /rom, and uninstall must restore /rom
mkdir -p "$STAGE_ROOT/rom/etc/rc.button"
printf '#!/bin/sh\necho rom_stock_wps\n' > "$STAGE_ROOT/rom/etc/rc.button/wps"
cp "$STAGE_ROOT/rom/etc/rc.button/wps" "$STAGE_ROOT/etc/rc.button/wps"
chmod 755 "$STAGE_ROOT/rom/etc/rc.button/wps" "$STAGE_ROOT/etc/rc.button/wps"
printf '/etc/custom_no_newline' > "$STAGE_ROOT/etc/sysupgrade.conf"
sh "$INSTALLER" --root "$STAGE_ROOT" --button wps >/dev/null
[ ! -e "$STAGE_ROOT/etc/rc.button/wps.orig" ] || { echo "FAIL: unmodified /rom button must not create wps.orig" >&2; exit 1; }
grep -qxF "/etc/custom_no_newline" "$STAGE_ROOT/etc/sysupgrade.conf" || { echo "FAIL: sysupgrade.conf without trailing newline corrupted previous entry" >&2; exit 1; }
grep -qxF "/usr/sbin/owld" "$STAGE_ROOT/etc/sysupgrade.conf" || { echo "FAIL: sysupgrade.conf missing /usr/sbin/owld after no-newline entry" >&2; exit 1; }
ROM_LP_OUT="$(ACTION=released SEEN=5 OWL_ROM_DIR="$STAGE_ROOT/rom" OWL_ETC_DIR="$STAGE_ROOT/etc" OWL_STATE_DIR="$STAGE_ROOT/tmp/owl" sh "$STAGE_ROOT/etc/rc.button/wps")"
assert_eq "$ROM_LP_OUT" "rom_stock_wps" "long-press (>3s) without .orig must fall back to /rom/etc/rc.button/wps"
ROM_PR_OUT="$(ACTION=pressed SEEN=0 OWL_ROM_DIR="$STAGE_ROOT/rom" OWL_ETC_DIR="$STAGE_ROOT/etc" OWL_STATE_DIR="$STAGE_ROOT/tmp/owl" sh "$STAGE_ROOT/etc/rc.button/wps")"
assert_eq "$ROM_PR_OUT" "rom_stock_wps" "ACTION=pressed when owld is stopped must pass through to /rom stock handler"

# Stock hostapd-common /rom/etc/rc.button/wps expects ACTION=pressed & BUTTON=wps; long-press (>3s) while owld runs must synthesize ACTION=pressed
printf '#!/bin/sh\nif [ "$ACTION" = "pressed" ] && [ "$BUTTON" = "wps" ]; then echo wps_started; fi\n' > "$STAGE_ROOT/rom/etc/rc.button/wps"
chmod 755 "$STAGE_ROOT/rom/etc/rc.button/wps"
mkdir -p "$TMP/wps_live_state"
printf '#!/bin/sh\nsleep 10\n' > "$TMP/fake_owld"
chmod +x "$TMP/fake_owld"
sh "$TMP/fake_owld" &
_owld_fake_pid=$!
printf '%s\n' "$_owld_fake_pid" > "$TMP/wps_live_state/daemon.pid"
WPS_LP_OUT="$(ACTION=released SEEN=5 OWL_ROM_DIR="$STAGE_ROOT/rom" OWL_ETC_DIR="$STAGE_ROOT/etc" OWL_STATE_DIR="$TMP/wps_live_state" sh "$STAGE_ROOT/etc/rc.button/wps")"
kill "$_owld_fake_pid" 2>/dev/null || true
wait "$_owld_fake_pid" 2>/dev/null || true
rm -rf "$TMP/wps_live_state" "$TMP/fake_owld"
assert_eq "$WPS_LP_OUT" "wps_started" "long-press (>3s) on running owld must pass ACTION=pressed to pressed-only stock wps handler"
printf '#!/bin/sh\necho rom_stock_wps\n' > "$STAGE_ROOT/rom/etc/rc.button/wps"
chmod 755 "$STAGE_ROOT/rom/etc/rc.button/wps"

# install.sh --button auto must ignore output Wi-Fi LEDs in /sys/kernel/debug/gpio and detect input rfkill pin
cat > "$TMP/mock_gpio_debug" <<'EOF'
 gpio-503 (                    |blue:wifi2g         ) out lo
 gpio-504 (                    |green:wps           ) out hi ACTIVE LOW
 gpio-505 (                    |rfkill              ) in  hi IRQ ACTIVE LOW
EOF
AUTO_GPIO_OUT="$(OWL_GPIO_DEBUG="$TMP/mock_gpio_debug" sh "$INSTALLER" --root "$STAGE_ROOT" --button auto --dry-run)"
printf '%s\n' "$AUTO_GPIO_OUT" | grep -q "button=rfkill" || { echo "FAIL: --button auto must ignore out wifi/wps LEDs and pick in rfkill" >&2; exit 1; }
rm -f "$TMP/mock_gpio_debug"

sh "$INSTALLER" --root "$STAGE_ROOT" --uninstall >/dev/null
grep -q "rom_stock_wps" "$STAGE_ROOT/etc/rc.button/wps" || { echo "FAIL: uninstall did not restore stock /rom wps button" >&2; exit 1; }

# Uninstall when sysupgrade.conf & root crontab contain ONLY openwrt-owl entries (0 remaining lines, no stale .tmp.* files)
rm -f "$STAGE_ROOT/etc/sysupgrade.conf"
sh "$INSTALLER" --root "$STAGE_ROOT" --with-notify >/dev/null
mkdir -p "$STAGE_ROOT/etc/crontabs"
printf '*/5 * * * * /etc/owl.d/owl-notify.sh heartbeat\n' > "$STAGE_ROOT/etc/crontabs/root"
sh "$INSTALLER" --root "$STAGE_ROOT" --uninstall >/dev/null
[ ! -s "$STAGE_ROOT/etc/sysupgrade.conf" ] || { echo "FAIL: single-owner sysupgrade.conf should be empty after uninstall" >&2; exit 1; }
[ ! -s "$STAGE_ROOT/etc/crontabs/root" ] || { echo "FAIL: single-entry root crontab should be empty after uninstall" >&2; exit 1; }
echo "  [OK] Installer --install, --uninstall, 128/64 KiB JFFS2 guard, and /rom button fallback/restore passed"

mkdir -p "$TMP/ssh_bin"
cat > "$TMP/ssh_bin/ssh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$TMP/ssh_calls.log"
cat >/dev/null
echo "probe_mock_ok"
EOF
chmod +x "$TMP/ssh_bin/ssh"
PATH="$TMP/ssh_bin:$PATH" sh "$PROBE" root@192.168.1.1 >/dev/null
grep -q "BatchMode=yes" "$TMP/ssh_calls.log" || { echo "FAIL: default probe_router must use BatchMode=yes" >&2; exit 1; }
: > "$TMP/ssh_calls.log"
SSH_ASKPASS=/bin/true PATH="$TMP/ssh_bin:$PATH" sh "$PROBE" --askpass root@192.168.1.1 >/dev/null
if grep -q "BatchMode=yes" "$TMP/ssh_calls.log"; then
	echo "FAIL: probe_router --askpass must omit BatchMode=yes" >&2
	exit 1
fi
if ! ( : < /dev/tty ) 2>/dev/null; then
	if SSH_ASKPASS="" PATH="$TMP/ssh_bin:$PATH" sh "$PROBE" --askpass root@192.168.1.1 </dev/null >/dev/null 2>&1; then
		echo "FAIL: probe_router --askpass without TTY or SSH_ASKPASS must fail fast" >&2
		exit 1
	fi
fi
: > "$TMP/ssh_calls.log"
if PATH="$TMP/ssh_bin:$PATH" sh "$PROBE" "-oProxyCommand=evil" >/dev/null 2>&1; then
	echo "FAIL: probe_router must reject leading-dash SSH option injection target" >&2
	exit 1
fi
[ ! -s "$TMP/ssh_calls.log" ] || { echo "FAIL: rejected SSH target must never invoke ssh" >&2; exit 1; }

# Probe local test with 2.4G candidate discovery, DHCP static check, offline OUI enrichment, and 5 GHz canary deadlock detection
printf 'Station 11:22:33:44:55:66 (on phy1-ap0)\nStation 22:33:44:55:66:77 (on phy1-ap0)\nStation 44:55:66:77:88:99 (on phy1-ap0)\nStation dc:4f:22:01:02:03 (on phy1-ap0)\nStation 34:29:8f:10:aa:bb (on phy1-ap0)\nStation 20:57:9e:01:02:03 (on phy1-ap0)\n' > "$TMP/iw_phy1-ap0.txt"
touch "$TMP/ping_ok_192.168.1.50" "$TMP/ping_ok_192.168.1.99"
echo "192.168.1.99 dev br-lan lladdr aa:bb:cc:dd:ee:01 REACHABLE" > "$TMP/neigh_192.168.1.99"
echo "192.168.1.50 dev br-lan lladdr 11:22:33:44:55:66 REACHABLE" > "$TMP/neigh_192.168.1.50"
echo "none [default-on] timer" > "$MOCK_SYS/leds/green:power/trigger"
PROBE_OUT="$(sh "$PROBE" --local 192.168.1.50 22:33:44:55:66:77 66:77:88:99:aa:bb 192.168.1.99 fe80::1)"
printf '%s\n' "$PROBE_OUT" | grep -q "canary=fe80::1 status=REJECT_LINK_LOCAL_IPV6" || { echo "FAIL: probe must reject bare link-local fe80::1 canary" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "candidate source=wifi_2g mac=11:22:33:44:55:66 ip=192.168.1.50 hostname=boiler-plug static_dhcp=yes vendor=unknown mac_type=universal" || { echo "FAIL: probe 2.4G static candidate listing" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "candidate source=wifi_2g mac=22:33:44:55:66:77 ip=192.168.1.51 hostname=hall-relay-noip static_dhcp=no vendor=unknown mac_type=laa_random" || { echo "FAIL: probe 2.4G name-only host must be static_dhcp=no and laa_random" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "candidate source=wifi_2g mac=44:55:66:77:88:99 ip=192.168.1.53 hostname=smart-lamp static_dhcp=no" || { echo "FAIL: probe 2.4G pure dynamic candidate listing" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "candidate source=wifi_2g mac=dc:4f:22:01:02:03 .*vendor=Espressif_WiFi_module mac_type=universal" || { echo "FAIL: probe offline OUI /24 lookup (Espressif)" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "candidate source=wifi_2g mac=34:29:8f:10:aa:bb .*vendor=Meross mac_type=universal" || { echo "FAIL: probe offline OUI /28 lookup (Meross)" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "candidate source=wifi_2g mac=20:57:9e:01:02:03 .*vendor=Fn-Link_WiFi_module mac_type=universal" || { echo "FAIL: probe offline OUI lookup (Fn-Link)" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "canary=192.168.1.50 .*static_dhcp=yes .*verdict=OK_SAFE_CANARY" || { echo "FAIL: probe 2.4G IP canary check" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "canary=22:33:44:55:66:77 ip=192.168.1.51 .*static_dhcp=no .*verdict=UNREACHABLE_ICMP" || { echo "FAIL: probe MAC canary check" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "canary=66:77:88:99:aa:bb ip=192.168.1.54 " || { echo "FAIL: probe MAC lookup must prefer IPv4 over fe80::" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "canary=192.168.1.99 .*verdict=REJECT_ON_5G_OR_6G" || { echo "FAIL: probe 5G deadlock rejection" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "ethtool_modes\[eth1\]=.*2500baseT/Full" || { echo "FAIL: probe ethtool_modes" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "compat_check=ok wifi_cli=iw ubus_wireless=1 tar_present=1 ping_w=1 missing=none" || { echo "FAIL: probe compat_check ok" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "https_client=.* https_tls=[01] uclient_header=[01]" || { echo "FAIL: probe https capability check missing" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "owl_installed=1 owl_running=0 legacy_eco_blackout=0" || { echo "FAIL: probe owl_installed check" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -q "power_led_timer=1" || { echo "FAIL: probe power_led_timer check" >&2; exit 1; }
printf '%s\n' "$PROBE_OUT" | grep -qE "iface=.*ssid_hash=[0-9a-f]+" || { echo "FAIL: probe wireless iface line must include ssid_hash" >&2; exit 1; }
# Verify wired dhcp_lan client with '*' in dhcp.leases inherits name from Static DHCP
cp "$TMP/uci_dhcp.txt" "$TMP/uci_dhcp.wired.bak"
cp "$TMP/dhcp.leases" "$TMP/dhcp.leases.wired.bak"
cat >> "$TMP/uci_dhcp.txt" <<'EOF'
dhcp.@host[9]=host
dhcp.@host[9].name='wired-nas'
dhcp.@host[9].mac='aa:11:22:33:44:55'
dhcp.@host[9].ip='192.168.1.90'
EOF
printf '1700000000 aa:11:22:33:44:55 192.168.1.90 * *\n' >> "$TMP/dhcp.leases"
WIRED_OUT="$(sh "$PROBE" --local)"
printf '%s\n' "$WIRED_OUT" | grep -q "candidate source=dhcp_lan mac=aa:11:22:33:44:55 ip=192.168.1.90 hostname=wired-nas static_dhcp=yes" || { echo "FAIL: dhcp_lan candidate must fall back to Static DHCP option name when lease hostname is '*'" >&2; exit 1; }
mv -f "$TMP/uci_dhcp.wired.bak" "$TMP/uci_dhcp.txt"
mv -f "$TMP/dhcp.leases.wired.bak" "$TMP/dhcp.leases"
OWL_FUNCTIONS_SH="$TMP/missing_functions.sh" sh "$PROBE" --local | grep -q "compat_check=warn .*missing=functions.sh" || { echo "FAIL: probe compat_check missing functions.sh warn" >&2; exit 1; }
printf '1700000000 88:99:aa:bb:cc:dd 192.168.1.77 evil\047;$(reboot) *\n' >> "$TMP/dhcp.leases"
INJ_OUT="$(sh "$PROBE" --local)"
printf '%s\n' "$INJ_OUT" | grep -q "mac=88:99:aa:bb:cc:dd ip=192.168.1.77 hostname=evilreboot " || { echo "FAIL: probe must sanitize untrusted DHCP hostname characters" >&2; exit 1; }
# Verify usb_mount sanitization strips quotes/semicolons/command-sub characters
mkdir -p "$TMP/mnt_bin"
cat > "$TMP/mnt_bin/mount" <<'EOF'
#!/bin/sh
printf '/dev/sda1 on /mnt/usb\047;$(rm -rf /) type ext4 (rw)\n'
EOF
chmod +x "$TMP/mnt_bin/mount"
MNT_OUT="$(PATH="$TMP/mnt_bin:$PATH" sh "$PROBE" --local)"
printf '%s\n' "$MNT_OUT" | grep "^usb_mount=" | grep -q "/mnt/usb" || { echo "FAIL: probe missing sanitized usb_mount line" >&2; exit 1; }
if printf '%s\n' "$MNT_OUT" | grep "^usb_mount=" | grep -q "[;'\$]"; then
	echo "FAIL: probe must sanitize untrusted characters in usb_mount lines" >&2
	exit 1
fi
# Verify init.d/owl pid_is_daemon rejects unrelated PID (PID-reuse safety)
sleep 5 &
_spid=$!
if sh -c "$(awk '/^pid_is_daemon\(\)/,/^}/' "$INIT_SCR"); pid_is_daemon \"\$1\"" _ "$_spid"; then
	kill "$_spid" 2>/dev/null || true
	wait "$_spid" 2>/dev/null || true
	echo "FAIL: init.d/owl pid_is_daemon must reject non-owld PID" >&2
	exit 1
fi
kill "$_spid" 2>/dev/null || true
wait "$_spid" 2>/dev/null || true

# Verify probe_router.sh fallback to iwinfo when iw is absent
mv "$MOCK_BIN/iw" "$TMP/iw.saved"
cat > "$MOCK_BIN/iwinfo" <<'EOF'
#!/bin/sh
if [ "$1" = "phy1-ap0" ] && [ "$2" = "assoclist" ]; then
	echo "11:22:33:44:55:66  -52 dBm / -95 dBm (SNR 43)"
elif [ "$1" = "phy0-ap0" ] && [ "$2" = "assoclist" ]; then
	echo "AA:BB:CC:DD:EE:01  -48 dBm / -95 dBm (SNR 47)"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/iwinfo"
# Ensure host PATH cannot provide /usr/sbin/iw
IWINFO_OUT="$(PATH="$MOCK_BIN:/usr/bin:/bin" sh "$PROBE" --local 192.168.1.99)"
mv "$TMP/iw.saved" "$MOCK_BIN/iw"
rm -f "$MOCK_BIN/iwinfo"
printf '%s\n' "$IWINFO_OUT" | grep -q "wifi_cli=iwinfo" || { echo "FAIL: probe iwinfo fallback did not detect wifi_cli=iwinfo" >&2; exit 1; }
printf '%s\n' "$IWINFO_OUT" | grep -q "candidate source=wifi_2g mac=11:22:33:44:55:66 ip=192.168.1.50" || { echo "FAIL: probe iwinfo fallback missed 2.4G client" >&2; exit 1; }
printf '%s\n' "$IWINFO_OUT" | grep -q "canary=192.168.1.99 .*verdict=REJECT_ON_5G_OR_6G" || { echo "FAIL: probe iwinfo fallback missed 5G deadlock rejection" >&2; exit 1; }
echo "  [OK] probe_router.sh --local (iw + iwinfo fallback) passed"

echo "=== 6. Stale Eco auto-recovery, SIGUSR1 override & clean SIGTERM exit ==="
cat > "$MOCK_ETC/owl.d/owl-on.sh" <<EOF
#!/bin/sh
echo "on:\${OWL_REASON}" >> "$TMP/sec6_hooks.log"
EOF
cat > "$MOCK_ETC/owl.d/owl-off.sh" <<EOF
#!/bin/sh
echo "off:\${OWL_REASON}" >> "$TMP/sec6_hooks.log"
EOF
chmod 755 "$MOCK_ETC/owl.d/owl-on.sh" "$MOCK_ETC/owl.d/owl-off.sh"
sh "$DAEMON" --test-owl >/dev/null
: > "$TMP/sec6_hooks.log"
assert_eq "$(cat "$MOCK_STATE/state")" "OWL_STAGE2" "pre-daemon stale state seeded"
[ -f "$MOCK_STATE/leds.bak" ] && [ -f "$MOCK_STATE/radios_down" ] || { echo "FAIL: stale eco artifacts missing" >&2; exit 1; }

sh "$DAEMON" --daemon &
DPID=$!
i=0
while [ ! -f "$MOCK_STATE/daemon.pid" ] && [ "$i" -lt 20 ]; do
	sleep 1
	i=$((i + 1))
done
[ -f "$MOCK_STATE/daemon.pid" ] || { echo "FAIL: daemon.pid not created" >&2; exit 1; }

k=0
while { [ "$(cat "$MOCK_STATE/state" 2>/dev/null)" != "NORMAL" ] || [ -f "$MOCK_STATE/leds.bak" ] || [ -f "$MOCK_STATE/radios_down" ]; } && [ "$k" -lt 25 ]; do
	sleep 1
	k=$((k + 1))
done
assert_eq "$(cat "$MOCK_STATE/state")" "NORMAL" "daemon recovers stale Eco state when grid is online"
[ ! -f "$MOCK_STATE/leds.bak" ] && [ ! -f "$MOCK_STATE/radios_down" ] || { echo "FAIL: stale eco files not cleaned on recovery" >&2; exit 1; }

# 6a-1: Grid ONLINE & NORMAL -> short press switches straight to FORCE_OWL and latches override_grid=ONLINE
ACTION=released SEEN=1 sh "$BTN_SCR"
assert_eq "$(cat "$MOCK_STATE/override")" "FORCE_OWL" "button 1 from NORMAL -> FORCE_OWL"
j=0
while { [ "$(cat "$MOCK_STATE/state" 2>/dev/null)" != "OWL_STAGE2" ] || [ ! -f "$MOCK_STATE/override_grid" ]; } && [ "$j" -lt 20 ]; do
	sleep 1
	j=$((j + 1))
done
assert_eq "$(cat "$MOCK_STATE/state")" "OWL_STAGE2" "daemon reacted to SIGUSR1 FORCE_OWL"
assert_eq "$(cat "$MOCK_STATE/override_grid")" "ONLINE" "daemon recorded ONLINE baseline for FORCE_OWL"

# 6a-2: Grid flips ONLINE -> OFFLINE -> after outage_cycles=2, daemon releases FORCE_OWL -> AUTO while staying OWL_STAGE2
rm -f "$TMP/ping_ok_192.168.1.50"
j=0
while [ "$(cat "$MOCK_STATE/override" 2>/dev/null)" != "AUTO" ] && [ "$j" -lt 20 ]; do
	sleep 1
	j=$((j + 1))
done
assert_eq "$(cat "$MOCK_STATE/override")" "AUTO" "ONLINE -> OFFLINE releases manual override back to AUTO"
assert_eq "$(cat "$MOCK_STATE/state")" "OWL_STAGE2" "state stays OWL_STAGE2 after grid goes OFFLINE"
[ ! -f "$MOCK_STATE/override_grid" ] || { echo "FAIL: override_grid must be cleaned when released to AUTO" >&2; exit 1; }
grep -qx "on:outage" "$TMP/sec6_hooks.log" || { echo "FAIL: FORCE_OWL -> AUTO on real blackout must still fire on:outage hook" >&2; exit 1; }

# 6a-3: Grid OFFLINE & OWL_STAGE2 -> short press switches to FORCE_NORMAL and latches override_grid=OFFLINE
ACTION=released SEEN=1 sh "$BTN_SCR"
assert_eq "$(cat "$MOCK_STATE/override")" "FORCE_NORMAL" "button during OFFLINE OWL_STAGE2 -> FORCE_NORMAL"
j=0
while { [ "$(cat "$MOCK_STATE/state" 2>/dev/null)" != "NORMAL" ] || [ ! -f "$MOCK_STATE/override_grid" ]; } && [ "$j" -lt 25 ]; do
	sleep 1
	j=$((j + 1))
done
assert_eq "$(cat "$MOCK_STATE/state")" "NORMAL" "daemon restored NORMAL during FORCE_NORMAL"
assert_eq "$(cat "$MOCK_STATE/override_grid")" "OFFLINE" "daemon recorded OFFLINE baseline for FORCE_NORMAL"

# 6a-4: Grid returns OFFLINE -> ONLINE -> daemon releases FORCE_NORMAL -> AUTO so future blackouts still work
touch "$TMP/ping_ok_192.168.1.50"
j=0
while [ "$(cat "$MOCK_STATE/override" 2>/dev/null)" != "AUTO" ] && [ "$j" -lt 15 ]; do
	sleep 1
	j=$((j + 1))
done
assert_eq "$(cat "$MOCK_STATE/override")" "AUTO" "OFFLINE -> ONLINE releases FORCE_NORMAL back to AUTO"
assert_eq "$(cat "$MOCK_STATE/state")" "NORMAL" "state stays NORMAL when grid returns ONLINE"
[ "$(grep -cx "off:recovery" "$TMP/sec6_hooks.log")" -ge 2 ] || { echo "FAIL: FORCE_NORMAL -> AUTO on real power return must still fire off:recovery hook" >&2; exit 1; }

# 6a-5: Force OWL once more before SIGTERM and verify SIGTERM cleans both state and override_grid
ACTION=released SEEN=1 sh "$BTN_SCR"
j=0
while [ "$(cat "$MOCK_STATE/state" 2>/dev/null)" != "OWL_STAGE2" ] && [ "$j" -lt 25 ]; do
	sleep 1
	j=$((j + 1))
done
assert_eq "$(cat "$MOCK_STATE/state")" "OWL_STAGE2" "button toggles NORMAL -> FORCE_OWL cleanly"

# Send SIGTERM and verify clean restore + exit
kill -TERM "$DPID"
wait "$DPID" || true
assert_eq "$(cat "$MOCK_STATE/state")" "NORMAL" "daemon restored NORMAL on SIGTERM"
assert_eq "$(cat "$MOCK_STATE/override")" "AUTO" "override reset to AUTO on SIGTERM"
[ ! -f "$MOCK_STATE/override_grid" ] || { echo "FAIL: override_grid not removed on SIGTERM" >&2; exit 1; }
[ ! -f "$MOCK_STATE/daemon.pid" ] || { echo "FAIL: daemon.pid not removed" >&2; exit 1; }

# 6b: Exiting daemon must NOT delete a newer respawned daemon.pid
sh "$DAEMON" --daemon &
DPID2=$!
i=0
while [ ! -f "$MOCK_STATE/daemon.pid" ] && [ "$i" -lt 20 ]; do
	sleep 1
	i=$((i + 1))
done
[ -f "$MOCK_STATE/daemon.pid" ] || { echo "FAIL: daemon.pid not created for 6b" >&2; exit 1; }
echo "999999" > "$MOCK_STATE/daemon.pid"
kill -TERM "$DPID2"
wait "$DPID2" || true
assert_eq "$(cat "$MOCK_STATE/daemon.pid" 2>/dev/null || true)" "999999" "exiting daemon must preserve newer PID in daemon.pid"
rm -f "$MOCK_STATE/daemon.pid"

# 6c: Init script service_stopped() must restore when only hooks_stopped_svcs exists
cat > "$TMP/mock_prog.sh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$TMP/init_restore_call.txt"
EOF
chmod +x "$TMP/mock_prog.sh"
: > "$MOCK_STATE/hooks_stopped_svcs"
sed '1d' "$INIT_SCR" > "$TMP/init_lib.sh"
OWL_PROG="$TMP/mock_prog.sh" OWL_STATE_DIR="$MOCK_STATE" sh -c '. "$1"; service_stopped' _ "$TMP/init_lib.sh"
assert_eq "$(cat "$TMP/init_restore_call.txt" 2>/dev/null || true)" "--restore" "service_stopped must run --restore for hooks_stopped_svcs"
rm -f "$MOCK_STATE/hooks_stopped_svcs" "$TMP/init_restore_call.txt"

# 6d: SIGTERM arriving during slow _ping_ip_list() in active blackout must NEVER send false off:recovery
rm -f "$TMP/ping_ok_192.168.1.50" "$TMP/ping_slow_marker" "$TMP/ping_in_flight"
: > "$TMP/sec6_hooks.log"
sh "$DAEMON" --daemon &
DPID3=$!
j=0
while [ "$(cat "$MOCK_STATE/state" 2>/dev/null)" != "OWL_STAGE1" ] && [ "$(cat "$MOCK_STATE/state" 2>/dev/null)" != "OWL_STAGE2" ] && [ "$j" -lt 25 ]; do
	sleep 1
	j=$((j + 1))
done
case "$(cat "$MOCK_STATE/state" 2>/dev/null)" in
	OWL_STAGE1|OWL_STAGE2) ;;
	*)
		kill -TERM "$DPID3" 2>/dev/null || true
		wait "$DPID3" || true
		echo "FAIL: 6d daemon did not enter OWL_STAGE* during blackout (got '$(cat "$MOCK_STATE/state" 2>/dev/null)')" >&2
		exit 1
		;;
esac
assert_eq "$(cat "$MOCK_STATE/grid" 2>/dev/null || true)" "OFFLINE" "6d grid marker must be OFFLINE"
grep -qx "on:outage" "$TMP/sec6_hooks.log" || { kill -TERM "$DPID3" 2>/dev/null || true; wait "$DPID3" || true; echo "FAIL: 6d daemon did not fire on:outage hook" >&2; exit 1; }
: > "$TMP/ping_slow_marker"
j=0
while [ ! -f "$TMP/ping_in_flight" ] && [ "$j" -lt 20 ]; do
	sleep 1
	j=$((j + 1))
done
[ -f "$TMP/ping_in_flight" ] || { echo "FAIL: 6d ping did not enter in-flight state" >&2; kill -TERM "$DPID3" 2>/dev/null || true; wait "$DPID3" || true; exit 1; }
kill -TERM "$DPID3"
wait "$DPID3" || true
rm -f "$TMP/ping_slow_marker" "$TMP/ping_in_flight"
grep -qx "off:shutdown" "$TMP/sec6_hooks.log" || { echo "FAIL: 6d SIGTERM during blackout ping must fire off:shutdown" >&2; exit 1; }
if grep -qx "off:recovery" "$TMP/sec6_hooks.log"; then
	echo "FAIL: 6d SIGTERM during blackout ping must NEVER fire false off:recovery" >&2
	exit 1
fi
[ ! -f "$MOCK_STATE/grid" ] || { echo "FAIL: 6d grid marker must be removed on SIGTERM" >&2; exit 1; }

# 6e: Same SIGTERM-during-ping guard under FORCE_NORMAL + override_grid=OFFLINE
echo "FORCE_NORMAL" > "$MOCK_STATE/override"
echo "OFFLINE" > "$MOCK_STATE/override_grid"
: > "$TMP/sec6_hooks.log"
: > "$TMP/ping_slow_marker"
sh "$DAEMON" --daemon &
DPID4=$!
j=0
while [ ! -f "$TMP/ping_in_flight" ] && [ "$j" -lt 20 ]; do
	sleep 1
	j=$((j + 1))
done
[ -f "$TMP/ping_in_flight" ] || { echo "FAIL: 6e FORCE_NORMAL ping did not enter in-flight state" >&2; kill -TERM "$DPID4" 2>/dev/null || true; wait "$DPID4" || true; exit 1; }
kill -TERM "$DPID4"
wait "$DPID4" || true
rm -f "$TMP/ping_slow_marker" "$TMP/ping_in_flight"
if grep -qx "off:recovery" "$TMP/sec6_hooks.log"; then
	echo "FAIL: 6e SIGTERM during FORCE_NORMAL ping must NEVER fire false off:recovery" >&2
	exit 1
fi
touch "$TMP/ping_ok_192.168.1.50"

echo "  [OK] Daemon SIGUSR1 + SIGTERM + PID_FILE + service_stopped lifecycle passed"

echo "=== 7. Notifier (owl-notify.sh) & example owl-off.sh tests ==="
NOTIFY_SCR="$REPO_ROOT/openwrt/examples/owl-notify.sh"
NOTIFY_BIN="$TMP/notify_bin"
NOTIFY_STATE="$TMP/notify_state"
NOTIFY_LOG="$TMP/notify_posts.log"
mkdir -p "$NOTIFY_BIN" "$NOTIFY_STATE"
cat > "$NOTIFY_BIN/uclient-fetch" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--help" ]; then
	echo "  --header=HEADER"
	exit 0
fi
hdr=""
body=""
url=""
for a in "\$@"; do
	case "\$a" in
		--header=*) hdr="\${a#--header=}" ;;
		--post-file=*) body="\$(cat "\${a#--post-file=}")" ;;
		https://*) url="\$a" ;;
	esac
done
printf 'URL=%s|HDR=%s|BODY=%s\n' "\$url" "\$hdr" "\$body" >> "$NOTIFY_LOG"
exit 0
EOF
chmod +x "$NOTIFY_BIN/uclient-fetch"

# 7a: Config parser handles CRLF, spaces around '=', trailing spaces, inline '# ...' comments, '#' in quotes, and comma-separated TG_CHAT_IDS
NOTIFY_CONF="$TMP/notify.conf"
printf "  NOTIFY_MODE = 'telegram'   \r\nNOTIFY_LANG='uk' # or 'uk'\r\nROUTER_NAME=\"Home #1\" # comment\nTG_BOT_TOKEN='123456789:AABBccddEEFFgghhIIJJkkLLmmNNooPP'\nTG_CHAT_IDS='111111, 222222,-100333333'  \nTG_THREAD_ID='' # optional\nTG_NOTIFY_MANUAL=0 # ignore\n" > "$NOTIFY_CONF"
chmod 600 "$NOTIFY_CONF"
: > "$NOTIFY_LOG"
PATH="$NOTIFY_BIN:$PATH" OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$NOTIFY_STATE" OWL_NOTIFY_SYNC=1 OWL_PROFILE=aggressive sh "$NOTIFY_SCR" test
assert_eq "$(wc -l < "$NOTIFY_LOG" | tr -d '[:space:]')" "3" "comma-separated TG_CHAT_IDS must deliver to all 3 chats"
grep -q "chat_id=111111&" "$NOTIFY_LOG" || { echo "FAIL: missing first comma-separated chat_id" >&2; exit 1; }
grep -q "chat_id=222222&" "$NOTIFY_LOG" || { echo "FAIL: missing second comma-separated chat_id" >&2; exit 1; }
grep -q "chat_id=-100333333&" "$NOTIFY_LOG" || { echo "FAIL: missing negative supergroup chat_id" >&2; exit 1; }
grep -q "Тестове" "$NOTIFY_LOG" || { echo "FAIL: NOTIFY_LANG='uk' with inline comment must render Ukrainian alert" >&2; exit 1; }
grep -q "Home%201" "$NOTIFY_LOG" || { echo "FAIL: '#' inside quoted ROUTER_NAME must not truncate value" >&2; exit 1; }

# 7b: Strict permission guard rejects group/world-readable notify.conf on real POSIX filesystems (even under umask 077)
chmod 644 "$NOTIFY_CONF"
if ( umask 077; ls -ln "$NOTIFY_CONF" 2>/dev/null ) | awk 'NR==1 && substr($1,5,6)!="------" { exit 0 } { exit 1 }'; then
	: > "$NOTIFY_LOG"
	if PATH="$NOTIFY_BIN:$PATH" OWL_STRICT_PERMS=1 OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$NOTIFY_STATE" OWL_NOTIFY_SYNC=1 sh "$NOTIFY_SCR" test 2>/dev/null; then
		echo "FAIL: owl-notify.sh SYNC_MODE=1 must exit non-zero on chmod 644 notify.conf" >&2
		exit 1
	fi
	[ ! -s "$NOTIFY_LOG" ] || { echo "FAIL: owl-notify.sh must refuse chmod 644 notify.conf under strict perms" >&2; exit 1; }
fi
chmod 600 "$NOTIFY_CONF"

# 7c: Cloudflare mode heartbeat reports offline when FORCE_NORMAL + override_grid=OFFLINE and sends Bearer header
cat > "$NOTIFY_CONF" <<'EOF'
NOTIFY_MODE='cloudflare'
NOTIFY_LANG='uk'
ROUTER_NAME='TestRouter'
CF_WORKER_URL='https://owl.example.workers.dev/'
ROUTER_SECRET='0123456789abcdef0123456789abcdef'
EOF
chmod 600 "$NOTIFY_CONF"
echo "NORMAL" > "$NOTIFY_STATE/state"
echo "FORCE_NORMAL" > "$NOTIFY_STATE/override"
echo "OFFLINE" > "$NOTIFY_STATE/override_grid"
: > "$NOTIFY_LOG"
PATH="$NOTIFY_BIN:$PATH" OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$NOTIFY_STATE" OWL_NOTIFY_SYNC=1 sh "$NOTIFY_SCR" heartbeat
grep -q "URL=https://owl.example.workers.dev/heartbeat|" "$NOTIFY_LOG" || { echo "FAIL: cloudflare heartbeat URL trailing slash normalization" >&2; exit 1; }
grep -q "HDR=Authorization: Bearer 0123456789abcdef0123456789abcdef|" "$NOTIFY_LOG" || { echo "FAIL: cloudflare Bearer header missing" >&2; exit 1; }
grep -q "BODY=grid=offline&state=NORMAL&override=FORCE_NORMAL&router=TestRouter" "$NOTIFY_LOG" || { echo "FAIL: cloudflare heartbeat must report grid=offline under FORCE_NORMAL + override_grid=OFFLINE" >&2; exit 1; }

# 7d: examples/owl-off.sh must NOT exit early when hooks_stopped_svcs is missing (so appended commands still run)
OFF_COPY="$TMP/owl-off-test.sh"
sed '$d' "$REPO_ROOT/openwrt/examples/owl-off.sh" > "$OFF_COPY"
printf 'echo appended_after_hook\nexit 0\n' >> "$OFF_COPY"
OFF_OUT="$(OWL_STATE_DIR="$TMP/empty_hook_state" sh "$OFF_COPY")"
assert_eq "$OFF_OUT" "appended_after_hook" "examples/owl-off.sh must not skip trailing commands when hooks_stopped_svcs is absent"

# 7e: owl-notify.sh ensure_state_dir TOCTOU guard must replace pre-planted symlink without chmodding target
mkdir -p "$TMP/notify_sym_target"
chmod 755 "$TMP/notify_sym_target"
NSYM_PRE="$(ls -ldn "$TMP/notify_sym_target" 2>/dev/null | awk 'NR==1 { print substr($1, 2, 9) }')"
rm -rf "$TMP/notify_sym_state"
ln -s "$TMP/notify_sym_target" "$TMP/notify_sym_state"
: > "$NOTIFY_LOG"
PATH="$NOTIFY_BIN:$PATH" OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$TMP/notify_sym_state" OWL_NOTIFY_SYNC=1 sh "$NOTIFY_SCR" test
[ -d "$TMP/notify_sym_state" ] && [ ! -L "$TMP/notify_sym_state" ] || { echo "FAIL: owl-notify.sh must replace pre-planted symlink state dir" >&2; exit 1; }
if [ "$NSYM_PRE" = "rwxr-xr-x" ]; then
	NSYM_POST="$(ls -ldn "$TMP/notify_sym_target" 2>/dev/null | awk 'NR==1 { print substr($1, 2, 9) }')"
	assert_eq "$NSYM_POST" "rwxr-xr-x" "owl-notify.sh must NEVER chmod 700 a symlink target directory"
fi
rm -rf "$TMP/notify_sym_target" "$TMP/notify_sym_state"

# 7f: When uclient-fetch lacks TLS (OWL_UCLIENT_TLS=0), owl-notify.sh must fall back cleanly to curl -K -
mkdir -p "$TMP/notls_bin"
cat > "$TMP/notls_bin/uclient-fetch" <<'EOF'
#!/bin/sh
echo "FAIL_UCLIENT_NO_TLS" >&2
exit 42
EOF
cat > "$TMP/notls_bin/curl" <<EOF
#!/bin/sh
cat > "$TMP/notls_curl_stdin.txt"
exit 0
EOF
chmod +x "$TMP/notls_bin/uclient-fetch" "$TMP/notls_bin/curl"
rm -f "$TMP/notls_curl_stdin.txt"
PATH="$TMP/notls_bin:$PATH" OWL_UCLIENT_TLS=0 OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$NOTIFY_STATE" OWL_NOTIFY_SYNC=1 sh "$NOTIFY_SCR" test
grep -q '^header = "Authorization: Bearer 0123456789abcdef0123456789abcdef"$' "$TMP/notls_curl_stdin.txt" || { echo "FAIL: OWL_UCLIENT_TLS=0 must fall back from uclient-fetch to curl -K -" >&2; exit 1; }
rm -rf "$TMP/notls_bin" "$TMP/notls_curl_stdin.txt"

# 7g: SYNC_MODE=1 must exit non-zero and print safe diagnostic stderr (without leaking secrets) on delivery failure
mkdir -p "$TMP/fail_http_bin"
cat > "$TMP/fail_http_bin/uclient-fetch" <<'EOF'
#!/bin/sh
[ "${1:-}" = "--help" ] && { echo "  --header=HEADER"; exit 0; }
exit 1
EOF
chmod +x "$TMP/fail_http_bin/uclient-fetch"
FAIL_RC=0
FAIL_ERR="$(PATH="$TMP/fail_http_bin:/usr/bin:/bin" OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$NOTIFY_STATE" OWL_NOTIFY_SYNC=1 sh "$NOTIFY_SCR" test 2>&1)" || FAIL_RC=$?
[ "$FAIL_RC" -ne 0 ] || { echo "FAIL: OWL_NOTIFY_SYNC=1 test must exit non-zero when HTTP POST fails" >&2; exit 1; }
printf '%s\n' "$FAIL_ERR" | grep -q "delivery failed" || { echo "FAIL: OWL_NOTIFY_SYNC=1 failure must print diagnostic message to stderr" >&2; exit 1; }
if printf '%s\n' "$FAIL_ERR" | grep -q "0123456789abcdef"; then
	echo "FAIL: error diagnostic must NEVER leak ROUTER_SECRET to stderr" >&2
	exit 1
fi
HB_FAIL_RC=0
PATH="$TMP/fail_http_bin:/usr/bin:/bin" OWL_NOTIFY_CONF="$NOTIFY_CONF" OWL_STATE_DIR="$NOTIFY_STATE" OWL_NOTIFY_SYNC=1 sh "$NOTIFY_SCR" heartbeat 2>/dev/null || HB_FAIL_RC=$?
[ "$HB_FAIL_RC" -ne 0 ] || { echo "FAIL: OWL_NOTIFY_SYNC=1 heartbeat must exit non-zero when HTTP POST fails" >&2; exit 1; }
rm -rf "$TMP/fail_http_bin"
echo "  [OK] owl-notify.sh config/comma/strict-perms/cloudflare/symlink/curl-fallback/sync-rc & examples/owl-off.sh tests passed"

echo "ALL TESTS PASSED."
