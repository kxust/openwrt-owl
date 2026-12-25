# openwrt-owl — OpenWrt Low-Power Daemon for Blackouts

**English** | [Українська](README.uk.md)

A lightweight BusyBox `ash` daemon (`owld` under `procd`) and AI agent skill for OpenWrt routers (`22.03`–`25.12+`, both `opkg` and `apk`). **openwrt-owl** (*OpenWrt Low-power*) cuts router idle power draw by **30–40%** during grid outages on UPS power without killing active Wi-Fi or writing runtime changes to flash.

The base runtime installed on the router is `~60 KiB` uncompressed (`~20 KiB` on compressed JFFS2 flash; `owld` itself is `~56 KiB`), has zero external dependencies (`jq` and `python` are not needed), uses under `1 MB` of RAM, and keeps all temporary runtime files under `/tmp/owl/` (`0700`). Optional free Telegram power alerts (`owl-notify.sh`: direct router → Telegram Bot API, or Cloudflare Workers Free Tier with an interactive Telegram menu, automatic daily/weekly/monthly reports, and a private HMAC-signed SVG Web Dashboard) add `~5 KiB` on JFFS2 only if enabled.

## Real-World Power Draw

Here is an example on a dual-band AC router running on a USB Mini-UPS (`USB-A1` output):

| Normal (`3.8 W`) | `aggressive` mode (`2.5 W`, −34%) |
| :---: | :---: |
| ![Normal power consumption: 3.8 W](docs/images/power-normal.jpg) | ![Power consumption in aggressive mode: 2.5 W](docs/images/power-eco.jpg) |

In `aggressive` (or idle `smart`), draw dropped from `3.8 W` to `2.5 W`. Depending on your hardware (Wi-Fi 5 vs Wi-Fi 6/6E, `cpufreq`, `2.5GbE`, USB/PoE hooks), savings are typically around **30–40%** (up to ~`1.5–3.0 W` on larger multi-band ARM boxes).

## How It Works & Power Profiles

Every `30s` (configurable), `owld` pings 2–3 always-on **230 V non-UPS devices** in your LAN (smart plugs, relays, wired appliances via `canary_ip`/`canary_mac`). You can also use a wired non-UPS port (`canary_sw_port`/`canary_net_iface`), a NUT USB UPS (`nut_ups`), or a `hwmon` voltage sensor (`hwmon_volt_file`). If nothing responds for `3` consecutive checks (`90s` by default, so brief Wi-Fi naps don't trigger false positives), it enters low-power mode. As soon as mains power returns (`1` successful check), everything goes back to normal. If no detectors are configured, it stays in `NORMAL` mode and does nothing.

When a blackout is confirmed:
- **Stage 1** kicks in right away: turns LEDs off (or keeps only the power LED blinking once every `5s`), switches ARM `cpufreq` to `schedutil`/`ondemand` where supported, optionally steps down `>= 2500 Mbps` ports via `ethtool` (off by default; WAN and custom/reassigned WAN ports are auto-protected), and runs any custom scripts you put in `/etc/owl.d/owl-on.sh` (pausing Samba/torrents, unmounting USB drives, etc.).
- **Stage 2** handles 5 GHz and 6 GHz radios via `ubus` according to your chosen profile, while keeping **2.4 GHz on at all times**:

| Profile | LEDs, CPU & hooks | 5 GHz / 6 GHz Wi-Fi | 2.4 GHz Wi-Fi | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `smart` *(default)* | On blackout confirm (~90s) | Off after `4` min idle (`0` clients or `< 500 kbps`) | Always on | Saves 30–40% once idle without dropping active calls or downloads |
| `comfort` | On blackout confirm (~90s) | Never touched | Always on | Good if you need full 5/6 GHz speed or use different SSIDs on 2.4 and 5 GHz |
| `aggressive` | On blackout confirm (~90s) | Off right away (~90s) | Always on | Maximum battery time from minute one |

Physical button overrides (`--button`) are **off by default (`none`)**. If you want to toggle modes manually with `wps` or `rfkill`, short press (`<= 3s`) switches between Normal (`FORCE_NORMAL`) and Low-Power (`FORCE_OWL`) in RAM and holds your choice until canary grid status changes (`ONLINE <-> OFFLINE`), then automatically returns control to `AUTO`; holding it (`> 3s`) runs your original stock button script (`.orig` or `/rom/etc/rc.button/<btn>`).

Optional free Telegram notifications ([`telegram-notifications.md`](.agents/skills/openwrt-owl/references/telegram-notifications.md)) support two zero-flash modes: **Direct Router → Telegram** (no third-party accounts) or **Cloudflare Workers Free Tier** (deployable automatically via Cloudflare REST API with Python 3, via Wrangler, or via the Cloudflare Dashboard) with dead-man's switch UPS-depletion alerts (`> 11 min`), live UPS autonomy estimates during blackouts, per-chat mute (`/notify`), per-chat daily/weekly/monthly auto-report toggles (`/reports`), per-chat quiet hours (`/quiet`), an interactive mobile Telegram menu, and a live auto-refreshing HMAC-signed SVG Web Dashboard with PNG/CSV export.

## Before You Set It Up

If you want `smart` or `aggressive` to turn off 5/6 GHz cleanly:
1. Keep the same SSID, password, and VLANs on both 2.4 GHz and 5/6 GHz (`allow_vlan_mismatch=0` skips radios that don't share a network with 2.4 GHz).
2. Avoid DFS channels (`52–144`) on 5 GHz and stick to `36–48` — otherwise recovery triggers a 60s+ radar wait.
3. Pick 2–3 outage detectors that are plugged straight into 230 V wall power (not behind a UPS), live on **2.4 GHz or wired LAN** (never 5/6 GHz), reply to ICMP `ping`, and don't randomize MAC addresses. Static DHCP leases are recommended.

## Installation

### Option 1: Using the `openwrt-owl` AI Skill (Recommended)

The repo includes a ready-to-use skill under [`.agents/skills/openwrt-owl/`](.agents/skills/openwrt-owl/SKILL.md) (also mirrored in [`.claude/skills/openwrt-owl/`](.claude/skills/openwrt-owl/SKILL.md)) for Antigravity, Claude Code, Codex, Cursor, Copilot, and Gemini CLI.

Open the folder in your editor/CLI and send something like:
> `Set up openwrt-owl on my OpenWrt router at root@192.168.1.1`

The agent runs [`probe_router.sh`](.agents/skills/openwrt-owl/scripts/probe_router.sh) in read-only mode, enriches local 2.4 GHz / LAN device vendors offline on your PC via [`iot-oui.tsv`](.agents/skills/openwrt-owl/scripts/iot-oui.tsv) (nothing is sent to external APIs), walks you through choosing canaries (with Static DHCP added to the plan by default), profile, LEDs, button, optional free Telegram alerts (direct or Cloudflare Worker + interactive menu & Web SVG charts), and optional port/USB/PoE hooks, shows the exact file/config plan for approval, deploys over SSH without needing SFTP, runs a 60-second rollback test, and only then enables the service.

### Option 2: Manual Install over SSH

*(Clone or download this repository first. Omit `-o BatchMode=yes` below if you sign in with a `root` password instead of SSH keys.)*

1. Copy and install files on the router (`install.sh` defaults to `--button none`; pass `--button wps|rfkill|both|auto` if you want button control, and `--with-notify` if setting up optional Telegram alerts per [`telegram-notifications.md`](.agents/skills/openwrt-owl/references/telegram-notifications.md)):
   ```sh
   tar -C openwrt -cf - . | ssh -o BatchMode=yes root@<ROUTER_IP> 'umask 077 && rm -rf /tmp/owl-pkg && mkdir -m 700 /tmp/owl-pkg && tar -C /tmp/owl-pkg -xf - && sh /tmp/owl-pkg/install.sh; rc=$?; rm -rf /tmp/owl-pkg; exit $rc'
   ```
   On Windows PowerShell, use legacy SCP (`scp -O`) instead of piped `tar` (pass `openwrt` without trailing `/.` so Dropbear does not reject `.`):
   ```powershell
   ssh root@<ROUTER_IP> 'umask 077 && rm -rf /tmp/owl-pkg && mkdir -m 700 /tmp/owl-pkg'
   scp -O -r openwrt root@<ROUTER_IP>:/tmp/owl-pkg/
   ssh root@<ROUTER_IP> 'chmod -R go-rwx /tmp/owl-pkg && sh /tmp/owl-pkg/openwrt/install.sh; rc=$?; rm -rf /tmp/owl-pkg; exit $rc'
   ```

2. Add your 230 V detectors and preferences in UCI (if you use `canary_ip`, give those devices static DHCP leases in `/etc/config/dhcp` first):
   ```sh
   uci add_list owl.main.canary_ip='192.168.1.50'
   uci add_list owl.main.canary_mac='dc:4f:22:xx:xx:xx'
   uci add_list owl.main.canary_ip='192.168.1.51'
   uci set owl.main.profile='smart'
   uci set owl.main.manage_leds='1'
   uci set owl.main.power_led_heartbeat='0'
   uci commit owl
   ```

3. Validate the config and run a 60-second test with automatic rollback:
   ```sh
   /usr/sbin/owld --check-config
   umask 077 && ([ -d /tmp/owl ] && [ ! -L /tmp/owl ] || { rm -rf /tmp/owl && mkdir -m 700 /tmp/owl; }) && touch /tmp/owl/deadman.armed || exit 1
   (trap '' HUP; sleep 60; [ -f /tmp/owl/deadman.armed ] && /usr/sbin/owld --restore; rm -f /tmp/owl/deadman.armed) </dev/null >/dev/null 2>&1 &
   /usr/sbin/owld --test-owl

   # Once you confirm 2.4 GHz and LEDs behave as expected, disarm and restore:
   rm -f /tmp/owl/deadman.armed
   /usr/sbin/owld --restore
   ```

4. Enable and start the daemon:
   ```sh
   uci set owl.main.enabled='1'
   uci commit owl
   /etc/init.d/owl enable
   /etc/init.d/owl start
   ```

Useful checks: `/usr/sbin/owld --status` and `logread -e owl`.

## Rolling Back & Uninstalling

### Temporarily restore normal settings (keep installed)

Since Wi-Fi, LEDs, CPU governor, and ports are only modified in RAM:
```sh
/usr/sbin/owld --restore
```
To pause the service without removing files:
```sh
/etc/init.d/owl stop
/etc/init.d/owl disable
uci set owl.main.enabled='0' && uci commit owl
```
A simple router reboot also drops `/tmp/owl` and returns everything to its previous state.

### Completely uninstall from the router

#### Option 1: Via the AI Skill (Recommended)
Open this repository in your editor/CLI and ask:
> `Uninstall openwrt-owl cleanly from my OpenWrt router at root@192.168.1.1`

The agent inspects only `openwrt-owl` files first, shows an exact removal vs preserved-files plan for approval, asks separately whether to keep or remove any `owl_managed='1'` Static DHCP leases, runs `--uninstall`, and verifies Wi-Fi and `dnsmasq` afterwards.

#### Option 2: Manually over SSH
*(Omit `-o BatchMode=yes` if signing in with a `root` password; append `--remove-dhcp` to also remove Static DHCP leases tagged `owl_managed='1'` by the skill.)*

- **Linux / macOS / Git Bash:**
  ```sh
  ssh -o BatchMode=yes root@<ROUTER_IP> 'sh -s -- --uninstall' < openwrt/install.sh
  ```
- **Windows PowerShell:**
  ```powershell
  Get-Content -Raw openwrt/install.sh | ssh root@<ROUTER_IP> "tr -d '\r' | sh -s -- --uninstall"
  ```

This stops and disables the service, runs `--restore`, restores any backed-up or stock `/rom` button script (only if it still belongs to `openwrt-owl`), removes `/usr/sbin/owld`, `/etc/init.d/owl`, `/etc/config/owl`, `/etc/owl.d/owl-notify.sh`, `/etc/owl.d/notify.conf`, auto-generated `owl-notify.sh` wrapper lines in `/etc/owl.d/owl-{on,off}.sh`, and any `owl-notify.sh heartbeat` cron entry, cleans `/etc/sysupgrade.conf`, and deletes `/tmp/owl`.

Two user-owned things are preserved unless you explicitly ask to remove them:
- Any custom commands/scripts you placed in `/etc/owl.d/` (kept along with `/etc/owl.d` in `/etc/sysupgrade.conf`).
- Static DHCP leases in `/etc/config/dhcp` (pre-existing user leases are never touched; skill-created leases tagged `owl_managed='1'` are removed only with `--remove-dhcp`).

### Remove the AI agent skill

Delete the cloned repository, or delete `.agents/skills/openwrt-owl/` and `.claude/skills/openwrt-owl/`. If you copied the skill into your user home directory, remove `~/.agents/skills/openwrt-owl` and/or `~/.claude/skills/openwrt-owl` (`%USERPROFILE%\.agents\...` and `%USERPROFILE%\.claude\...` on Windows).

## Compatibility & Reference

Works on **OpenWrt 22.03, 23.05, 24.10, 25.12, and newer snapshots** (`opkg` and `apk`) across `MIPS`, `ARM`, `x86`, `swconfig`, `DSA`, Wi-Fi 5/6/6E/7 (skipping MLO `*-mld*`), and wired-only setups. OpenWrt `< 22.03` and vendor forks without `netifd` are not supported. On MediaTek Filogic with `WED` + HW flow offloading enabled, offloaded traffic can bypass kernel byte counters — test `smart` with `--test-owl` or rely on `0` clients / `aggressive`.

<details>
<summary>UCI config options and repository structure</summary>

| Option (`/etc/config/owl`) | Default | Description |
| :--- | :--- | :--- |
| `enabled` | `0` | Master switch (`1` enables the `procd` daemon). |
| `profile` | `smart` | `smart`, `comfort`, or `aggressive`. |
| `poll_interval` / `outage_cycles` / `recovery_cycles` | `30` / `3` / `1` | Poll period (s), missed checks to confirm blackout (`90s`), passes to restore (`30s`). |
| `traffic_threshold_kbps` / `idle_minutes` | `500` / `4` | Idle threshold for `smart` (`0` clients or `< 500 kbps` for `4` min). |
| `allow_vlan_mismatch` | `0` | `0` skips 5/6 GHz radios whose network is missing on 2.4 GHz. |
| `canary_ip` / `canary_mac` | *(list)* | 230 V non-UPS devices to `ping`; MACs resolve via DHCP leases / `ip neigh`. |
| `canary_sw_port` / `canary_net_iface` | *(list)* | Wired non-UPS LAN port (`swconfig` port index or `DSA` netdev). |
| `nut_ups` / `hwmon_volt_file` / `hwmon_min_mv` | `''` / `''` / `0` | Optional NUT `upsc` UPS (`ups@localhost`) or `hwmon` millivolt threshold. |
| `manage_leds` / `power_led_heartbeat` | `1` / `0` | Turn LEDs off (`1`); optionally keep power LED blinking every 5s. |
| `downshift_2500m` / `downshift_speed` / `protected_port` | `0` / `1000` / *(list)* | Optional `ethtool` speed step-down for `>= 2500 Mbps` ports (WAN & custom WAN ports auto-protected). |
| `manage_cpufreq` | `1` | Switches ARM/SoCs to `schedutil`/`ondemand` (skips `intel_pstate`). |

Files:
- [`openwrt/`](openwrt/) — daemon ([`owld`](openwrt/usr/sbin/owld)), init script ([`owl`](openwrt/etc/init.d/owl)), default UCI ([`owl`](openwrt/etc/config/owl)), button wrapper ([`wps`](openwrt/etc/rc.button/wps)), [`install.sh`](openwrt/install.sh), [`examples/`](openwrt/examples/).
- [`docs/images/`](docs/images/) — USB power-meter photos.
- [`.agents/skills/openwrt-owl/`](.agents/skills/openwrt-owl/SKILL.md) & [`.claude/skills/openwrt-owl/`](.claude/skills/openwrt-owl/SKILL.md) — Agent Skill and mirror (including [`templates/cloudflare-worker/`](.agents/skills/openwrt-owl/templates/cloudflare-worker/worker.js)).
- [`tests/`](tests/) — automated test suites ([`run_tests.sh`](tests/run_tests.sh) for `owld`/installer/probe/notifier, [`test_worker.mjs`](tests/test_worker.mjs) for Cloudflare Worker & dashboard, [`check_repo.py`](tests/check_repo.py) for static/LF/parity checks).
- [`.github/workflows/check-skills.yml`](.github/workflows/check-skills.yml) — CI pipeline running parity checks, `sh -n`, `shellcheck -s dash`, `node --check`, `tests/check_repo.py`, `tests/run_tests.sh`, and `tests/test_worker.mjs`.

</details>

---

*Note: Everything runs in `/tmp` RAM without touching critical flash partitions like the bootloader, `ART`, or kernel drivers, so a reboot always restores your previous runtime state. Even so, this project is provided as-is on your own responsibility — I take no liability for misconfiguration, downtime, or damaged/bricked hardware.*

Licensed under the [MIT License](LICENSE).
