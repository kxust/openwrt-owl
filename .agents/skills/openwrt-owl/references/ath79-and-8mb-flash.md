# Hardware Reference: ath79 / swconfig & 8 MiB Flash Routers

Use this guide when `probe_router.sh` reports `target=ath79`, `swconfig`, `tplink,archer-c6-v2` (including **Archer A6 v2 EU/RU**), or `/overlay` <= 1 MiB.

## 1. TP-Link Archer C6 v2 / Archer A6 v2 Mapping
- **Board ID (`ubus call system board`):**
  - EU/RU/JP **Archer C6 v2** & **Archer A6 v2 (EU/RU)**: `tplink,archer-c6-v2` (**8 MiB** SPI NOR `GD25Q64C`, 64 KiB erase blocks).
  - US/TW variant: `tplink,archer-c6-v2-us` (**16 MiB** SPI NOR).
- **SoC:** Qualcomm Atheros `QCA9563` (single-core MIPS 24Kc, 775 MHz) — **no `cpufreq` subsystem**.
- **2.4 GHz Radio:** Integrated `QCA9563` (`ath9k`), stays active as baseline network + 2.4 GHz IoT canary channel.
- **5 GHz Radio:** PCIe `QCA9886` (`ath10k` / `ath10k-firmware-qca9888`). Saving ~0.90 W (`3.50 W -> 2.60 W` per TPCDB #4454).

## 2. Firmware & Driver Traps
- **Avoid OpenWrt 24.10.0:** Had a critical 5 GHz calibration bug on Archer C6 v2 (`#14541`/`#17175`). Fixed in **24.10.2+** (including **24.10.3** and **24.10.8**).
- **`ath10k` non-ct vs `-ct`:** Standard `kmod-ath10k` + `ath10k-firmware-qca9888` outperforms default `-ct` on QCA9886 stability/throughput; do not replace packages on an 8 MiB flash unless `/overlay` has space and user explicitly requests ImageBuilder/Firmware Selector.
- **NEVER `rmmod ath10k_pci`:** Causes PCIe re-init failures or kernel panics on embedded MIPS boards. Always use `ubus call network.wireless down/up`.
- **NEVER set `option bss_transition '1'` on `wpad-basic-mbedtls`:** Lacks `CONFIG_WNM`, causing `HOSTAPD_START_FAILED` (`#24625`).

## 3. Switch `AR8337` (`ar8216` / `ar8327` `swconfig`)
- Supported per-port attributes in OpenWrt `ar8327.c`: `reset_mib`, `mib`, `enable_eee`, `flush_arl_table`, `igmp_snooping` (+ `pvid`, `vlan_prio`, `link` read-only).
- **NO `disable`, NO `led`, NO `set link`:** `set_port_link` is not implemented (`-EOPNOTSUPP`). Never suggest `swconfig dev switch0 port N set disable 1` or `set link`.
- **EEE (`enable_eee`):** `swconfig ... set apply` briefly drops Ethernet links (1–2s), so never toggle EEE inside the blackout loop. Test statically once if desired (`AR8327` has known quirks with some old NICs, OpenWrt ticket 14597).

## 4. Flash & Performance Hygiene
- **Zero-Flash Runtime:** Keep `/overlay` free of repeated writes. All daemon state lives in `/tmp/owl`.
- **Software Flow Offloading:** On `24.10.x` without SQM/mwan3, `option flow_offloading '1'` in `/etc/config/firewall` accelerates NAT on single-core QCA9563; avoid `flow_offloading_hw` on C6/A6 v2.
- **Button Quirk (`wps` vs `rfkill`):** C6 v2 / A6 v2 rear Wi-Fi/WPS button may dispatch `wps` or `rfkill` depending on DTS/build. Check `/etc/rc.button/` in discovery output; `install.sh --button auto` backs up customized scripts to `rfkill.orig` while delegating/restoring unmodified stock handlers directly from `/rom` without polluting `sysupgrade.conf`.
- **2.4 GHz Comfort:** Keep identical SSID/PSK on 2.4 and 5 GHz, 20 MHz channel width (`HT20`) on channel `1`, `6`, or `11`, and non-DFS 5 GHz channel (`36–48`) to avoid 60s CAC delay on restore.
