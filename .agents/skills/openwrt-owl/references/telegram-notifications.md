# Telegram Power Notifications Reference (`openwrt-owl`)

Read this guide only when the user opts into Telegram alerts in **Question 5** of Guided Setup.

Two free options are supported:
1. **Option 1 — Direct Router -> Telegram Bot API (`0` third-party services, free):**
   - Router pushes blackout (`OWL_REASON=outage`) and recovery (`OWL_REASON=recovery`, with outage duration tracked in RAM `/tmp/owl/outage_since`) straight to `https://api.telegram.org`.
   - **Outbound push-only:** NEVER run `getUpdates` long-polling on the router (drains UPS battery and expands `root` attack surface). Works whenever WAN/PON stays powered on UPS.
2. **Option 2 — Cloudflare Workers (Free Tier) + your Telegram Bot (free):**
   - Router stays **100% zero-flash**: it pushes instant events (`POST /event`) and sends a lightweight heartbeat every `5 min` (`POST /heartbeat`, `~288` KV writes/day — safely under Cloudflare's `1,000` writes/day free quota).
   - Worker Cron (`*/5 * * * *`) alerts Telegram if WAN drops or the router's UPS battery dies (`> 11 min` without heartbeat) and reports clearly whether mains 230V is back when the router returns, logs monthly outage history in KV (`hist_YYYY-MM`, 13-month TTL), estimates remaining UPS battery autonomy during active blackouts once at least one depletion is recorded, sends per-chat toggleable daily/weekly/monthly reports (respecting `TIMEZONE` and per-chat quiet hours), serves an authenticated **interactive inline menu** (`/menu`, `/today`, `/week`, `/month`, compact `/log` combining recent outages + 30-day UPS autonomy, plus per-chat alert mute, auto-report cadence `[Daily/Weekly/Monthly]`, and quiet-hours settings via `/notify`, `/reports`, and `/quiet`), and hosts a self-contained **live-updating interactive SVG Web Dashboard** (`dashboard.js`, 60 s visible-tab auto-refresh, link expiry indicator, PNG/CSV export) protected by short-lived HMAC-SHA256 signed links.

---

## 1. Pre-Flight Requirements & Security Guardrails
- **Check Discovery output (`https_client`, `https_tls`, `uclient_header`):**
  - OpenWrt `23.05–25.12+` normally ships `uclient-fetch` + `libustream-mbedtls` + `ca-bundle` in ROM (`https_tls=1`), needing `0` extra `opkg`/`apk` packages (`owl-notify.sh` + `notify.conf` use `~15 KiB` uncompressed / `~5 KiB` on compressed JFFS2).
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

In Option 2, unauthorized chats/users receive **no reply** (silent `200 OK`) for both messages and inline button taps (`callback_query`) so strangers cannot probe bot existence or abuse outbound Telegram limits. Commands are strictly read-only except per-chat notification preferences stored in `router_state` (`/notify` mute toggle, `/reports` per-chat Daily/Weekly/Monthly auto-report toggles overriding default `AUTO_*_REPORT`, and `/quiet HH:MM-HH:MM` or `/quiet off` overriding default `QUIET_HOURS`): `/menu`, `/status`, `/today`, `/week`, `/month`, `/log`, `/notify`, `/reports`, `/quiet`, `/chart`, `/help`.

### Signed Web Dashboard Security (Option 2)
- Every `/dashboard?exp=...&sig=...` link is signed with **HMAC-SHA256** derived from `SHA-256("owl-dash-key-v1:" + TG_WEBHOOK_SECRET + ":" + ROUTER_SECRET)` (fails closed if either secret is `< 16` chars).
- Links expire after `DASHBOARD_TTL_SEC` (default `86400` s = 24 h, clamped `300..604800`). Expired or tampered links return HTTP `403` with **0 KV reads** and no data leak.
- Responses set strict `Content-Security-Policy`, `Referrer-Policy: no-referrer`, `Cache-Control: no-store`, `X-Robots-Tag: noindex, nofollow`, `X-Content-Type-Options: nosniff`, and `X-Frame-Options: DENY`. Client JS uses zero external CDNs and zero `innerHTML`.
- **Group Privacy Guard:** when `ALLOWED_USER_IDS` is configured, broadcast alerts and scheduled reports attach a `callback_query` menu button instead of a pre-signed URL so unauthorized group members cannot open the dashboard.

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
3. Ensure `/etc/owl.d/owl-on.sh` and `/etc/owl.d/owl-off.sh` (`chmod 755`, root-owned) invoke the notifier **at the very top of the script** (right after `#!/bin/sh`, **before** any early `exit 0` checks in existing service/PoE hooks so alerts never get skipped when no services were paused; the `# managed-by: openwrt-owl-notify` marker lets `install.sh --uninstall` cleanly remove auto-generated wrappers while leaving any custom user commands untouched):
   ```sh
   #!/bin/sh
   # managed-by: openwrt-owl-notify
   [ -x /etc/owl.d/owl-notify.sh ] && /etc/owl.d/owl-notify.sh event
   exit 0
   ```
4. Verify delivery: `OWL_NOTIFY_SYNC=1 /etc/owl.d/owl-notify.sh test` (and confirm the live test alert arrives during Phase 5 `--test-owl`).

---

## 4. Option 2 Deploy (Cloudflare Workers Free Tier + Telegram Bot)
*(Complete **Section 2** first to find all numeric `chat.id` / `from.id` values via `getUpdates` **before** calling `setWebhook`, because registering a webhook disables `getUpdates`.)*

1. Generate two independent 32-byte random hex secrets locally (`openssl rand -hex 32` or `python3 -c "import secrets; print(secrets.token_hex(32))"`):
   - `ROUTER_SECRET` (shared between router and Worker)
   - `TG_WEBHOOK_SECRET` (shared between Telegram webhook and Worker)
2. Deploy the Worker (`worker.js` + `dashboard.js`), `OWL_STATE` KV namespace, `*/5 * * * *` Cron trigger, and secrets using **one of three paths** (prefer Path A for zero-Node.js AI-assisted deployment, or Path C if the user prefers manual Web Dashboard setup):
   - **Path A — Automatic Cloudflare REST API Deploy (Recommended — Python 3 stdlib only, zero Node.js required):**
     1. Ask the user to create a temporary **Scoped API Token** in Cloudflare Dashboard (**My Profile → API Tokens → Create Token → Use template: `Edit Cloudflare Workers`**) and delete that token right after setup completes (neither the router nor the Worker needs it at runtime).
     2. Pass secrets strictly via in-memory environment variables (NEVER as CLI flags, and NEVER commit them) and run `<skill-dir>/scripts/deploy_cf_worker.py`:
        - **POSIX shell (`sh`/`bash`/`zsh`):**
          ```sh
          CF_API_TOKEN='...' TG_BOT_TOKEN='...' TARGET_CHAT_IDS='111111,222222' \
          ROUTER_SECRET='...' TG_WEBHOOK_SECRET='...' \
          python3 "<skill-dir>/scripts/deploy_cf_worker.py" \
            --worker-name owl-notify --lang uk --timezone Europe/Kyiv \
            --quiet-hours 23:00-07:00 --daily 0 --weekly 1 --monthly 0
          ```
        - **Windows PowerShell:**
          ```powershell
          $env:CF_API_TOKEN='...'; $env:TG_BOT_TOKEN='...'; $env:TARGET_CHAT_IDS='111111,222222'; $env:ROUTER_SECRET='...'; $env:TG_WEBHOOK_SECRET='...'
          python "<skill-dir>/scripts/deploy_cf_worker.py" --worker-name owl-notify --lang uk --timezone Europe/Kyiv --quiet-hours 23:00-07:00 --daily 0 --weekly 1 --monthly 0
          ```
        - Optional flags: `--subdomain <neutral-name>` (registers an initial `*.workers.dev` subdomain on brand-new accounts that have none yet; existing subdomains can only be renamed manually in Cloudflare Dashboard under **Workers & Pages → Account details → Subdomain → Change** because the public API returns HTTP 409 / 10036), `--account-id <32-hex>` (if the user has multiple CF accounts), `--update-code-only` (refreshes `worker.js` + `dashboard.js` later without touching existing KV/secrets/vars), and `--wait-tls 120` (automatically waits for Edge SSL provisioning and verifies HTTP `403` on `/dashboard?exp=1&sig=deadbeef`).
     3. Remind the user to **revoke/delete the temporary `CF_API_TOKEN`** in Cloudflare once `WORKER_URL=...` and `TLS_403_OK=1` succeed.
   - **Path B — Wrangler CLI (Node.js 18+):**
     ```sh
     # Copy <skill-dir>/templates/cloudflare-worker/ outside the router first
     wrangler login
     wrangler kv namespace create OWL_STATE
     # Put the returned namespace ID into wrangler.toml and adjust NOTIFY_LANG / TIMEZONE / QUIET_HOURS / AUTO_*_REPORT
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
   - **Path C — Manual Cloudflare Web Dashboard (no Node.js and no API token required):**
     1. *(Optional privacy step — neutral subdomain):* Before or after deploy, go to **Compute (Workers) → Workers & Pages** → right sidebar **Account details → Subdomain → Change** to replace a default email-based `*.workers.dev` subdomain with a neutral name (e.g. `power-owl-home`). **Important:** after renaming or creating a `*.workers.dev` subdomain, Cloudflare needs **1–3 minutes** to issue the new wildcard Edge SSL certificate — temporary `handshake failure` TLS errors during those first minutes are normal; simply wait ~60 s and retry.
     2. In **Storage & Databases → KV**, create a namespace named `OWL_STATE`.
     3. In **Workers & Pages → Create → Create Worker** (*Hello World* template), name it `owl-notify` and click **Deploy**, then click **Edit code**:
        - Replace `worker.js` with `<skill-dir>/templates/cloudflare-worker/worker.js`.
        - Click `+` (**Add file**) in the left file tree, name it exactly `dashboard.js`, paste `<skill-dir>/templates/cloudflare-worker/dashboard.js`, and click **Deploy**.
     4. Under **Settings → Bindings → Add → KV namespace**, bind Variable name `OWL_STATE` to namespace `OWL_STATE` and deploy.
     5. Under **Settings → Trigger Events → Cron Triggers → Add Cron Trigger**, add `*/5 * * * *`.
     6. Under **Settings → Variables and Secrets → Add** (Cloudflare's unified **Add environment variable** modal — keep `Production ☑` checked):
        - **Critical UI pitfalls to warn the user about upfront:**
          - **NEVER include angle brackets `<` or `>`** around values (e.g. enter `111111111,222222222` — NOT `<111111111,222222222>`, and enter the raw `123456:AAF...` token without `<...>`). Angle brackets fail strict ID/token validation and silently break alerts.
          - Bulk `.env` paste works **ONLY when pasted into the top `Key` (`MY_VARIABLE`) input box** (NEVER into `Value`) and requires real newlines; otherwise add rows one-by-one with `+ Add`.
          - Toggle the **`Secret ☑`** checkbox ON for the 4 secrets (`TG_BOT_TOKEN`, `TARGET_CHAT_IDS`, `ROUTER_SECRET`, `TG_WEBHOOK_SECRET`, plus optional `ALLOWED_CHAT_IDS` / `ALLOWED_USER_IDS` / `TARGET_THREAD_ID`) and OFF for plaintext settings (`NOTIFY_LANG`, `TIMEZONE`, `QUIET_HOURS`, plus optional `AUTO_DAILY_REPORT`, `AUTO_WEEKLY_REPORT`, `AUTO_MONTHLY_REPORT`). Note: `HEARTBEAT_TIMEOUT_SEC` (`660`), `DASHBOARD_TTL_SEC` (`86400`), and defaults for `AUTO_*_REPORT` (`1`) are already built into `worker.js`, and every user can toggle Daily/Weekly/Monthly reports per chat inside Telegram via `/reports` or `🔔` anytime!
        - Click **Add N variables and deploy**.
3. Register the authenticated Telegram Webhook (verify `https://<worker>.workers.dev/dashboard?exp=1&sig=deadbeef` returns HTTP `403` first so TLS is ready; include `"callback_query"` so inline menu buttons, `/reports`, `/quiet`, and `🔔/🔕` reach the Worker). *(Adapt `curl` on Linux/macOS vs `curl.exe` on Windows PowerShell automatically; if upgrading from Option 1 on an existing router, you may also register `setWebhook`/`setMyCommands` directly from the router using the existing `TG_BOT_TOKEN` in `/etc/owl.d/notify.conf` BEFORE overwriting `notify.conf` so the token never leaves the router->Telegram TLS link.)*
   ```sh
   curl -fsS -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/setWebhook" \
     -H "Content-Type: application/json" \
     -d "{\"url\":\"https://<your-worker>.workers.dev/telegram\",\"secret_token\":\"${TG_WEBHOOK_SECRET}\",\"allowed_updates\":[\"message\",\"callback_query\"]}"
   ```
   *(Optional)* Populate Telegram's native `[≡ Menu]` button matching `NOTIFY_LANG`:
   - **English (`NOTIFY_LANG='en'`):**
     ```sh
     curl -fsS -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/setMyCommands" \
       -H "Content-Type: application/json" \
       -d "{\"commands\":[{\"command\":\"menu\",\"description\":\"Interactive power menu\"},{\"command\":\"status\",\"description\":\"Current power status\"},{\"command\":\"today\",\"description\":\"Today 24h breakdown\"},{\"command\":\"week\",\"description\":\"7-day summary\"},{\"command\":\"month\",\"description\":\"Monthly summary\"},{\"command\":\"log\",\"description\":\"Outage log & UPS stats\"},{\"command\":\"notify\",\"description\":\"Toggle alerts on/off\"},{\"command\":\"reports\",\"description\":\"Daily/weekly/monthly auto-reports\"},{\"command\":\"quiet\",\"description\":\"Quiet hours (silent alerts)\"},{\"command\":\"chart\",\"description\":\"Interactive SVG dashboard\"},{\"command\":\"help\",\"description\":\"Command list\"}]}"
     ```
   - **Ukrainian (`NOTIFY_LANG='uk'`):**
     ```sh
     curl -fsS -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/setMyCommands" \
       -H "Content-Type: application/json" \
       -d "{\"commands\":[{\"command\":\"menu\",\"description\":\"Головне меню живлення\"},{\"command\":\"status\",\"description\":\"Поточний стан світла і роутера\"},{\"command\":\"today\",\"description\":\"Погодинна статистика за сьогодні\"},{\"command\":\"week\",\"description\":\"Підсумок за 7 днів\"},{\"command\":\"month\",\"description\":\"Статистика за місяць\"},{\"command\":\"log\",\"description\":\"Журнал відключень та ДБЖ\"},{\"command\":\"notify\",\"description\":\"Увімкнути або вимкнути сповіщення\"},{\"command\":\"reports\",\"description\":\"Автозвіти: день, тиждень, місяць\"},{\"command\":\"quiet\",\"description\":\"Тихі години без звуку\"},{\"command\":\"chart\",\"description\":\"Інтерактивний SVG-графік\"},{\"command\":\"help\",\"description\":\"Список команд\"}]}"
     ```
4. On the router, install `/etc/owl.d/owl-notify.sh` (`chmod 700`, via `install.sh --with-notify` in Phase 4), wire `owl-on.sh` and `owl-off.sh` (`chmod 755`, placing the `owl-notify.sh event` line at the top before any early `exit 0`), and stream `/etc/owl.d/notify.conf` over SSH `stdin` (`umask 077`, `chmod 600` — never via SSH command arguments). Match `NOTIFY_LANG` with the Worker, and omit any trailing slash on `CF_WORKER_URL`:
   ```sh
   NOTIFY_MODE='cloudflare'
   NOTIFY_LANG='en' # or 'uk'
   ROUTER_NAME='MyRouter'
   CF_WORKER_URL='https://<your-worker>.workers.dev'
   ROUTER_SECRET='<32-byte-hex-secret>'
   TG_NOTIFY_MANUAL='0'
   ```
5. Add the 5-minute heartbeat cron job (`~288` KV writes/day < `1,000`/day free limit) and enable `cron`:
   ```sh
   (crontab -l 2>/dev/null | grep -v 'owl-notify.sh heartbeat'; echo '*/5 * * * * /etc/owl.d/owl-notify.sh heartbeat') | crontab -
   /etc/init.d/cron enable && /etc/init.d/cron restart
   ```
6. Verify end-to-end *(the first `/heartbeat`, `/event`, or `/menu` automatically records the Worker's `https://` origin for signed dashboard links)*:
   - Run `OWL_NOTIFY_SYNC=1 /etc/owl.d/owl-notify.sh heartbeat` and `OWL_NOTIFY_SYNC=1 /etc/owl.d/owl-notify.sh test`.
   - Send `/menu` from an allowed chat and test `Today`, `Week`, `Month`, `Log · UPS`, `/reports` (Daily/Weekly/Monthly toggles + quiet hours + `🔔/🔕` mute toggle), and `Interactive Chart` (confirming mobile/desktop `/dashboard` loads cleanly).
   - Confirm `https://<your-worker>.workers.dev/dashboard?exp=1&sig=deadbeef` returns HTTP `403`, and unauthorized chats receive complete silence.

### Cleaning Up Option 2 on Uninstall
On the router, `install.sh --uninstall` automatically removes `/etc/owl.d/owl-notify.sh`, `/etc/owl.d/notify.conf`, the `owl-notify.sh heartbeat` cron entry, and auto-generated hook wrapper lines (without touching custom user commands). On your PC, optionally remove the Worker, KV namespace, and webhook:
```sh
wrangler delete
wrangler kv namespace delete --namespace-id <OWL_STATE_NAMESPACE_ID>
curl -fsS -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/deleteWebhook"
```
