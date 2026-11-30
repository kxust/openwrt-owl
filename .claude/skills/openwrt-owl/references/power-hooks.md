# Custom Power Hooks (`/etc/owl.d/`)

For ARM/x86 routers running heavy services, `owld` executes two optional hooks in `/etc/owl.d/`:
- `/etc/owl.d/owl-on.sh` — runs once when entering Owl Stage 1.
- `/etc/owl.d/owl-off.sh` — runs once during `restore_normal`.

## Safe Services to Pause (with user approval)
- Torrent clients (`transmission`, `qbittorrent`), media/file sharing (`minidlna`, `ksmbd`, `samba4`).
- **NEVER stop:** `dnsmasq`, `odhcpd` (if active IPv6 is required), `AdGuardHome`, `firewall`, `network`, or `dropbear`.

## USB Storage Spin-Down (Hard Exclusions)
If user has an attached USB HDD/SSD (not flash-only overlay/extroot):
1. Verify mount is NOT `/` or `/overlay` (extroot).
2. Verify device is NOT a USB LTE/5G modem (`cdc_ncm`, `qmi_wwan`, `rndis_host`) or USB-UPS (`usbhid-ups`).
3. Only then sync & unmount (`sync && umount /mnt/usbshare`) and optionally power down via `hdparm -y` or `uhubctl`.

## PoE-Out Ports (Cameras / Non-Critical APs)
On supported OpenWrt switches/routers exposing `ubus call poe info`:
- Turn off only explicitly approved non-critical PoE ports in `owl-on.sh` (`ubus call poe manage '{"port":"lan4","enable":false}'`) and re-enable in `owl-off.sh`.
- NEVER disable PoE on the port powering an upstream GPON/radio bridge or canary device.
