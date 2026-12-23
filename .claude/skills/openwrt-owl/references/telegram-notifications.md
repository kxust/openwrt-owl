# Telegram Power Notifications Reference (`openwrt-owl`)

Read this guide only when the user opts into Telegram alerts in **Question 5** of Guided Setup.

Two free options are supported:
1. **Option 1 — Direct Router -> Telegram Bot API (`0` third-party services, free):**
   - Router pushes blackout (`OWL_REASON=outage`) and recovery (`OWL_REASON=recovery`, with outage duration tracked in RAM `/tmp/owl/outage_since`) straight to `https://api.telegram.org`.
   - **Outbound push-only:** NEVER run `getUpdates` long-polling on the router (drains UPS battery and expands `root` attack surface). Works whenever WAN/PON stays powered on UPS.
2. **Option 2 — Cloudflare Workers (Free Tier) + your Telegram Bot (free):**
   - Router pushes instant events (`POST /event`) and sends a lightweight heartbeat every `5 min` (`POST /heartbeat`, `~288` KV writes/day — safely under Cloudflare's `1,000` writes/day free quota).
   - Worker Cron (`*/5 * * * *`) alerts Telegram even if WAN drops or the router's UPS battery dies (`> 11 min` without heartbeat), AND provides an authenticated, allowlisted interactive `/status` bot without touching the router.

---

## 1. Pre-Flight Requirements & Security Guardrails
- **Check Discovery output (`https_client`, `https_tls`, `uclient_header`):**
  - OpenWrt `23.05–25.12+` normally ships `uclient-fetch` + `libustream-mbedtls` + `ca-bundle` in ROM (`https_tls=1`), needing `0` extra `opkg`/`apk` packages (`owl-notify.sh` + `notify.conf` use only `~5 KiB`).
  - If `https_tls=0`: install `libustream-mbedtls ca-bundle` ONLY if `/overlay >= 600 KiB`. On 8 MiB routers (`< 600 KiB`), NEVER run `opkg`/`apk` installs — advise Firmware Selector or skip Telegram.
- **Strict TLS ONLY:** NEVER pass `--no-check-certificate` or `-k` (MITM exposes bot token / router secret). `owl-notify.sh` waits up to `30 s` in the background after cold boot for NTP clock sync (`year >= 2025`) so TLS verification succeeds cleanly.
- **Secret Hygiene:**
  - Store secrets ONLY in `/etc/owl.d/notify.conf` (`chmod 600`, `root`-owned; `owl-notify.sh` parses it strictly without `source`/`eval` and refuses world/group-readable files) or Cloudflare `wrangler secret put`.
  - **NEVER pass `TG_BOT_TOKEN` or `ROUTER_SECRET` in SSH command-line arguments** (e.g. `ssh ... "echo TG_BOT_TOKEN=... > ..."` exposes secrets in process lists/logs). Always stream `/etc/owl.d/notify.conf` over SSH `stdin` (`ssh root@<ip> 'umask 077 && cat > /etc/owl.d/notify.conf && chmod 600 /etc/owl.d/notify.conf'`).
  - NEVER commit `TG_BOT_TOKEN`, `ROUTER_SECRET`, or `TG_WEBHOOK_SECRET` to git or `wrangler.toml`.
  - Prefer guiding the user to enter tokens locally rather than pasting them into chat; if pasted in chat, remind them they can rotate via `@BotFather` (`/revoke`) anytime.
- **No False Alarms on `WPS` / Shutdown:** `owld` exports `OWL_REASON` (`outage`, `recovery`, `manual`, `test`, `shutdown`, `restore`). By default `TG_NOTIFY_MANUAL='0'` suppresses manual button presses and daemon restarts while delivering `outage`, `recovery`, and Phase 5 `test` alerts.

---

## 2. Telegram Bot Setup & Access Control Design

### BotFather Lockdown
1. Create a bot in Telegram via `@BotFather` (`/newbot`) and note `TG_BOT_TOKEN`.
2. **Lock down group membership:**
   - **Private user(s) only:** run `/setjoingroups` -> `Disable` in `@BotFather` so strangers cannot add the bot to other groups.
   - **Specific group only:** add the bot to your one target group first, THEN run `/setjoingroups` -> `Disable` (keeps membership in your group, blocks all future joins). Keep **Group Privacy Mode ON** (default) so the bot only sees explicit `/status` commands, never ordinary chat messages.
3. **Find numeric `chat.id` safely (once, BEFORE setting webhook):**
   - Send `/start` to the bot in DM (or `/start@YourBot` in your group), then open `https://api.telegram.org/bot<TOKEN>/getUpdates` once locally in your browser/terminal.
   - Inside the returned JSON, look for `"chat":{"id":...}` (`123456789` for a private DM, or a negative number like `-1001234567890` for a supergroup/channel) and, if using per-user `/status` restrictions, `"from":{"id":...}`.
   - **Security note:** NEVER paste `TG_BOT_TOKEN` into third-party websites or "get chat ID" bots — using Telegram's own `getUpdates` URL locally keeps your bot token strictly between you and Telegram.

### Recipient & Reply Access Patterns
| Desired Scope | Option 1 (`notify.conf`) | Option 2 (Cloudflare Worker Secrets) |
| :--- | :--- | :--- |
| **1 private user** | `TG_CHAT_IDS='111111'` | `TARGET_CHAT_IDS='111111'` (defaults `ALLOWED_CHAT_IDS` to same) |
| **Several specific users** | `TG_CHAT_IDS='111111 222222'` | `TARGET_CHAT_IDS='111111,222222'` |
| **1 specific group only** | `TG_CHAT_IDS='-1001234567890'` | `TARGET_CHAT_IDS='-1001234567890'` (DMs silently ignored!) |
| **Group alerts + only admins/selected users may run `/status`** | N/A (push-only) | `TARGET_CHAT_IDS='-1001234567890'`, `ALLOWED_USER_IDS='111111,222222'` |
| **Broadcast channel + owner DM `/status`** | `TG_CHAT_IDS='-1001234567890'` | `TARGET_CHAT_IDS='-1001234567890'`, `ALLOWED_CHAT_IDS='111111'` |
| **Push-only (no bot replies)** | Default in Option 1 | `ALLOWED_CHAT_IDS='none'` |

*(For Telegram forum supergroups, also set optional `TG_THREAD_ID` / `TARGET_THREAD_ID`; non-supergroup DMs automatically omit `message_thread_id`.)*

In Option 2, unauthorized chats/users receive **no reply** (silent `200 OK`) so strangers cannot probe bot existence or abuse outbound Telegram limits. Commands are strictly read-only (`/status`, `/help`).

---

## 3. Option 1 Deploy (Direct Router -> Telegram)
1. Install `/etc/owl.d/owl-notify.sh` (`chmod 700`) in one pass during Phase 4 via `install.sh --with-notify` (or copy `assets/owl-notify.sh` manually and `chmod 700`).
2. Create `/etc/owl.d/notify.conf` over SSH `stdin` (`umask 077`, `chmod 600` — never pass secrets on the SSH command line):
   ```sh
   NOTIFY_MODE='telegram'
   NOTIFY_LANG='en' # or 'uk'
   ROUTER_NAME='MyRouter'
   TG_BOT_TOKEN='<bot-token>'
   TG_CHAT_IDS='<chat-id-1> <chat-id-2>'
   TG_THREAD_ID=''
   TG_NOTIFY_MANUAL='0'
   ```
3. Ensure `/etc/owl.d/owl-on.sh` and `/etc/owl.d/owl-off.sh` (`chmod 755`, root-owned) invoke the notifier (preserving any existing service/PoE hook commands; the `# managed-by: openwrt-owl-notify` marker lets `install.sh --uninstall` cleanly remove auto-generated wrappers while leaving any custom user commands untouched):
   ```sh
   #!/bin/sh
   # managed-by: openwrt-owl-notify
   [ -x /etc/owl.d/owl-notify.sh ] && /etc/owl.d/owl-notify.sh event
   exit 0
   ```
4. Verify delivery: `OWL_NOTIFY_SYNC=1 /etc/owl.d/owl-notify.sh test` (and confirm the live test alert arrives during Phase 5 `--test-owl`).

---

## 4. Option 2 Deploy (Cloudflare Workers Free Tier + Telegram Bot)
1. Copy `<skill-dir>/templates/cloudflare-worker/` (`worker.js`, `wrangler.toml`) to a local working folder outside the router.
2. Generate two independent 32-byte random hex secrets locally (`openssl rand -hex 32` or `python3 -c "import secrets; print(secrets.token_hex(32))"`):
   - `ROUTER_SECRET` (shared between router and Worker)
   - `TG_WEBHOOK_SECRET` (shared between Telegram webhook and Worker)
3. Provision KV and deploy Worker:
   ```sh
   wrangler kv namespace create OWL_STATE
   # Put the returned namespace ID into wrangler.toml, set NOTIFY_LANG ('en' or 'uk'), then:
   wrangler deploy
   wrangler secret put TG_BOT_TOKEN
   wrangler secret put TG_WEBHOOK_SECRET
   wrangler secret put ROUTER_SECRET
   wrangler secret put TARGET_CHAT_IDS
   # Optional access controls:
   # wrangler secret put ALLOWED_CHAT_IDS
   # wrangler secret put ALLOWED_USER_IDS
   # wrangler secret put TARGET_THREAD_ID
   ```
4. Register the authenticated Telegram Webhook (replace placeholders locally; `secret_token` is verified in constant time via `X-Telegram-Bot-Api-Secret-Token`):
   ```sh
   curl -fsS -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/setWebhook" \
     -H "Content-Type: application/json" \
     -d "{\"url\":\"https://<your-worker>.workers.dev/telegram\",\"secret_token\":\"${TG_WEBHOOK_SECRET}\",\"allowed_updates\":[\"message\"]}"
   ```
5. On the router, install `/etc/owl.d/owl-notify.sh` (`chmod 700`, via `install.sh --with-notify` in Phase 4), wire `owl-on.sh` and `owl-off.sh` (`chmod 755`), and stream `/etc/owl.d/notify.conf` over SSH `stdin` (`umask 077`, `chmod 600` — never via SSH command arguments):
   ```sh
   NOTIFY_MODE='cloudflare'
   NOTIFY_LANG='en' # or 'uk'
   ROUTER_NAME='MyRouter'
   CF_WORKER_URL='https://<your-worker>.workers.dev'
   ROUTER_SECRET='<32-byte-hex-secret>'
   TG_NOTIFY_MANUAL='0'
   ```
6. Add the 5-minute heartbeat cron job (`~288` KV writes/day < `1,000`/day free limit) and enable `cron`:
   ```sh
   (crontab -l 2>/dev/null | grep -v 'owl-notify.sh heartbeat'; echo '*/5 * * * * /etc/owl.d/owl-notify.sh heartbeat') | crontab -
   /etc/init.d/cron enable && /etc/init.d/cron restart
   ```
7. Verify end-to-end: run `OWL_NOTIFY_SYNC=1 /etc/owl.d/owl-notify.sh heartbeat` and `OWL_NOTIFY_SYNC=1 /etc/owl.d/owl-notify.sh test`, then send `/status` to the bot from an allowed chat (and confirm it replies with live status) while verifying unauthorized chats get silence.

### Cleaning Up Option 2 on Uninstall
On the router, `install.sh --uninstall` automatically removes `/etc/owl.d/owl-notify.sh`, `/etc/owl.d/notify.conf`, the `owl-notify.sh heartbeat` cron entry, and auto-generated hook wrapper lines (without touching custom user commands). On your PC, optionally remove the Worker and webhook:
```sh
wrangler delete
curl -fsS -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/deleteWebhook"
```
