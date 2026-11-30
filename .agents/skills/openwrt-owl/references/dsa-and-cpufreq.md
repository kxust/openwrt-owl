# Hardware Reference: DSA, 2.5GbE/10GbE, cpufreq, WED & USB-UPS

Use this guide when `probe_router.sh` reports DSA (`lan*` netdevs, no `swconfig`), ARM/MediaTek Filogic/IPQ/x86, `cpufreq`, `2500`/`10000` Mbps interfaces, or USB UPS (`nut`).

## 1. DSA & Multi-NIC 2.5GbE / 10GbE Downshift
- Unlike `swconfig`, DSA ports appear as standard netdevs (`lan1`..`lan4`, `wan`, `eth*`).
- Ethernet PHYs only negotiate discrete link speeds (`100` / `1000` / `2500` / `5000` / `10000` Mbps) — you cannot set arbitrary caps like `300` Mbps on a port. Software shaping (SQM) does not save power.
- On `2.5GbE`/`5GbE`/`10GbE` ports (`speed >= 2500`), downshifting to `1000baseT` (or `100baseT` ONLY if ISP plan <= 100 Mbps) via `ethtool` can save **~0.5–1.5 W per active high-speed port**.
- Only enable `option downshift_2500m '1'` if `ethtool_present=1`, `ethtool_modes` in `probe_router.sh` confirms the target rate, and the user explicitly confirms their ISP/LAN speed budget (causes a ~2s link renegotiation).
- **Hard Blacklist:** Never downshift or disable WAN ports (standard or reassigned), `protected_port`, `canary_net_iface`, `eth0` on `swconfig`, or the port carrying `$SSH_CONNECTION`. `owld` auto-protects upstream WAN ports across `uci` (`firewall` `wan*` zone, `network`, `bridge-vlan`, `8021q`), `ubus`, and default routes; explicitly list SSH ingress or non-WAN uplinks in `list protected_port`.

## 2. CPU Frequency Scaling (`cpufreq`)
- Check `cpufreq_driver` from `probe_router.sh`:
  - **`intel_pstate` (x86):** Default `powersave` is already hardware-managed dynamic P-state scaling; `owld` intentionally skips changing governor on `intel_pstate`.
  - **ARM (`cpufreq-dt`, `qcom`, `mediatek`):** NEVER force `powersave` (locks minimum clock and can choke WireGuard/OpenVPN or SQM). `owld` selects `schedutil` (or `ondemand` fallback) and restores the exact previous governor on exit.

## 3. MediaTek Filogic WED + SQM / mwan3 Compatibility
- **SQM / mwan3:** If `sqm_enabled=1` or `mwan3_present=1`, **DO NOT** recommend enabling `flow_offloading` (breaks HTB/CAKE shaping and policy routing).
- **WED (Wireless Ethernet Dispatch):** If `mt7915e_wed=Y` or `mt7996e_wed=Y` AND `flow_offloading_hw='1'`, offloaded wireless frames can bypass `/sys/class/net/<if>/statistics/{rx,tx}_bytes`. Advise the user to verify byte counters increment during a 10s traffic test; otherwise rely on `clients == 0` (Stage 2) or `comfort`/`aggressive` profiles.

## 4. Direct Outage Sensors (USB-UPS & MikroTik/SBC hwmon)
- **NUT (`nut-upsmon` / `upsc`):** If `nut_ups` is configured (e.g. `ups@localhost`), `owld` queries `upsc <name> ups.status` (`*OL*` = online, `*OB*` = on battery) ahead of network canaries.
- **Input Voltage (`hwmon`):** On boards exposing input DC voltage in `/sys/class/hwmon/hwmon*/in*_input` (millivolts), set `hwmon_volt_file` and `hwmon_min_mv` (e.g. `22000` on 24V PSU backed by lower-voltage UPS, or mains-side sensor) for instant hardware outage detection.
