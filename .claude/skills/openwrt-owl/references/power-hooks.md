# Custom Power Hooks (`/etc/owl.d/`)

For ARM/x86 routers running heavy services, `owld` executes two optional hooks in `/etc/owl.d/` (must be regular files owned by `root`, mode `0755` or `0700`, never symlinks or world-writable; `owld` enforces a `15 s` timeout so hung I/O cannot freeze Wi-Fi recovery):
- `/etc/owl.d/owl-on.sh` — runs once when entering Owl Stage 1.
- `/etc/owl.d/owl-off.sh` — runs once during `restore_normal` (validate every service name read from `/tmp/owl/hooks_stopped_svcs` against `^[A-Za-z0-9_-]+$`).
- *Combining with Telegram alerts:* if `/etc/owl.d/owl-notify.sh` is enabled, place `[ -x /etc/owl.d/owl-notify.sh ] && /etc/owl.d/owl-notify.sh event` at the **top** of both `owl-on.sh` and `owl-off.sh` (right after `#!/bin/sh`, before any conditional `exit 0`).

## Safe Services to Pause (with user approval)
- Torrent clients (`transmission`, `qbittorrent`), media/file sharing (`minidlna`, `ksmbd`, `samba4`).
- **NEVER stop:** `dnsmasq`, `odhcpd` (if active IPv6 is required), `AdGuardHome`, `firewall`, `network`, or `dropbear`.

## USB Storage Spin-Down (Hard Exclusions)
If user has an attached USB HDD/SSD (not flash-only overlay/extroot):
1. Verify mount is NOT `/` or `/overlay` (extroot).
2. Verify device is NOT a USB LTE/5G modem (`cdc_ncm`, `qmi_wwan`, `rndis_host`) or USB-UPS (`usbhid-ups`).
3. Only then unmount idle shares (`umount /mnt/usbshare` — avoid global `sync`, which can block indefinitely if a USB disk has already lost power) and optionally spin down via `hdparm -y` or `uhubctl`, keeping total hook runtime well under `15 s`.

## PoE-Out Ports (Cameras / Non-Critical APs)
On supported OpenWrt switches/routers exposing `ubus call poe info`:
- Turn off only explicitly approved non-critical PoE ports in `owl-on.sh` (`ubus call poe manage '{"port":"lan4","enable":false}'`) and re-enable in `owl-off.sh`.
- NEVER disable PoE on the port powering an upstream GPON/radio bridge or canary device.
