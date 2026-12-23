// openwrt-owl Cloudflare Worker (Free Tier) — Power Alerts + Dead-Man's Switch + Allowlisted Telegram Bot
// Zero external dependencies. Free-tier safe: 5-min router heartbeat = ~288 KV writes/day (< 1,000/day limit).
//
// Required Secrets (set via `wrangler secret put`, NEVER commit to git):
//   TG_BOT_TOKEN       - Telegram Bot API token from @BotFather
//   TG_WEBHOOK_SECRET  - Random secret registered via Telegram setWebhook (X-Telegram-Bot-Api-Secret-Token)
//   ROUTER_SECRET      - Random secret (>= 16 chars) shared with router /etc/owl.d/notify.conf
//   TARGET_CHAT_IDS    - Comma-separated numeric chat/group/channel IDs receiving automatic alerts
//
// Optional Secrets / Vars:
//   ALLOWED_CHAT_IDS   - Comma-separated chat IDs allowed to query /status (defaults to TARGET_CHAT_IDS; set "none" for push-only)
//   ALLOWED_USER_IDS   - Optional comma-separated numeric user IDs allowed to query /status inside allowed chats/groups
//   TARGET_THREAD_ID   - Optional positive integer message_thread_id for Telegram forum topics
//   NOTIFY_LANG        - "en" (default) or "uk"
//   HEARTBEAT_TIMEOUT_SEC - Seconds without router heartbeat before UPS/WAN-down alert (default: 660 = 11 min)

const STATE_KEY = "router_state";
const MAX_BODY_BYTES = 8192;
const CMD_COOLDOWN_MS = 5000;
const MIN_VALID_EPOCH = 1700000000;
const lastReplyByChat = new Map();

async function timingSafeEqualStr(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || !a || !b) {
    return false;
  }
  const enc = new TextEncoder();
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(a)),
    crypto.subtle.digest("SHA-256", enc.encode(b)),
  ]);
  return crypto.subtle.timingSafeEqual(ha, hb);
}

function parseIdSet(raw) {
  const out = new Set();
  if (!raw || typeof raw !== "string") return out;
  const trimmed = raw.trim().toLowerCase();
  if (trimmed === "none" || trimmed === "off") return out;
  for (const part of raw.split(/[\s,]+/)) {
    const p = part.trim();
    if (/^-?[0-9]+$/.test(p)) out.add(p);
  }
  return out;
}

function cleanText(raw, maxLen = 40) {
  return String(raw || "")
    .replace(/[^A-Za-z0-9 ._-]/g, "")
    .trim()
    .slice(0, maxLen);
}

function formatDuration(sec, lang) {
  const s = Math.max(0, Math.floor(Number(sec) || 0));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (lang === "uk") {
    if (h > 0) return `${h} год ${m} хв`;
    if (m > 0) return `${m} хв`;
    return `${s} с`;
  }
  if (h > 0) return `${h}h ${m}m`;
  if (m > 0) return `${m}m`;
  return `${s}s`;
}

async function readBodyLimited(request) {
  const clHeader = request.headers.get("content-length");
  if (clHeader !== null) {
    const cl = Number(clHeader);
    if (!Number.isFinite(cl) || cl < 0 || cl > MAX_BODY_BYTES) return null;
  }
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        total += value.byteLength;
        if (total > MAX_BODY_BYTES) {
          await reader.cancel().catch(() => {});
          return null;
        }
        chunks.push(value);
      }
    }
  } catch {
    return null;
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    merged.set(c, offset);
    offset += c.byteLength;
  }
  return new TextDecoder().decode(merged);
}

async function verifyRouterAuth(request, params, env) {
  const secret = env.ROUTER_SECRET || "";
  if (secret.length < 16) return false;
  const auth = request.headers.get("authorization") || "";
  if (auth.startsWith("Bearer ")) {
    const token = auth.slice(7).trim();
    return timingSafeEqualStr(token, secret);
  }
  // Fallback for older OpenWrt 22.03 uclient-fetch without --header (inside TLS POST body only, never query string)
  const bodyToken = params ? params.get("token") || "" : "";
  if (bodyToken) {
    return timingSafeEqualStr(bodyToken, secret);
  }
  return false;
}

async function sendTelegramMessage(env, chatId, text, threadId) {
  const botToken = env.TG_BOT_TOKEN || "";
  if (!botToken || !chatId || !text) return false;
  const payload = {
    chat_id: chatId,
    text,
    disable_web_page_preview: true,
  };
  if (threadId && /^[0-9]+$/.test(String(threadId)) && String(chatId).startsWith("-100")) {
    payload.message_thread_id = Number(threadId);
  }
  const opts = {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  };
  if (typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function") {
    opts.signal = AbortSignal.timeout(8000);
  }
  try {
    const resp = await fetch(`https://api.telegram.org/bot${botToken}/sendMessage`, opts);
    return resp.ok;
  } catch {
    return false;
  }
}

async function broadcastAlerts(env, text) {
  const targets = parseIdSet(env.TARGET_CHAT_IDS);
  const threadId = env.TARGET_THREAD_ID || "";
  const jobs = [];
  for (const cid of targets) {
    jobs.push(sendTelegramMessage(env, cid, text, threadId));
  }
  await Promise.allSettled(jobs);
}

function defaultState() {
  return {
    grid: "unknown",
    last_alert_grid: "",
    state: "NORMAL",
    override: "AUTO",
    profile: "unknown",
    router: "OpenWrt",
    last_seen: 0,
    last_event_ts: 0,
    outage_since: 0,
    ups_offline: false,
    ups_down_since: 0,
  };
}

async function loadState(env) {
  const raw = await env.OWL_STATE.get(STATE_KEY);
  if (!raw) return defaultState();
  try {
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return defaultState();
    }
    return { ...defaultState(), ...parsed };
  } catch {
    return defaultState();
  }
}

async function saveState(env, st) {
  await env.OWL_STATE.put(STATE_KEY, JSON.stringify(st));
}

function buildStatusReply(st, nowSec, lang) {
  const r = st.router || "OpenWrt";
  const ago = st.last_seen > 0 ? formatDuration(nowSec - st.last_seen, lang) : null;
  if (lang === "uk") {
    const linkLine = st.ups_offline
      ? `🔋 Зв'язок із роутером: ОФЛАЙН (немає сигналу ${ago || "—"})`
      : st.last_seen > 0
      ? `🌐 Зв'язок із роутером: ОНЛАЙН (останній сигнал ${ago} тому)`
      : `🌐 Зв'язок із роутером: ще не було сигналу`;
    let gridLine = "⚡ Світло (220 В): невідомо";
    if (st.grid === "online") {
      gridLine = "✅ Світло (220 В): Є";
    } else if (st.grid === "offline") {
      const dur = st.outage_since > 0 ? ` (${formatDuration(nowSec - st.outage_since, lang)})` : "";
      gridLine = `⚡ Світло (220 В): НЕМАЄ${dur}`;
    }
    const modeLine = `🦉 Режим: ${st.state || "NORMAL"} / ${st.override || "AUTO"} (профіль: ${st.profile || "—"})`;
    return `${r}\n${gridLine}\n${linkLine}\n${modeLine}`;
  }
  const linkLine = st.ups_offline
    ? `🔋 Router link: OFFLINE (no heartbeat for ${ago || "—"})`
    : st.last_seen > 0
    ? `🌐 Router link: ONLINE (last heartbeat ${ago} ago)`
    : `🌐 Router link: awaiting first heartbeat`;
  let gridLine = "⚡ Mains power (230V): unknown";
  if (st.grid === "online") {
    gridLine = "✅ Mains power (230V): ONLINE";
  } else if (st.grid === "offline") {
    const dur = st.outage_since > 0 ? ` (${formatDuration(nowSec - st.outage_since, lang)})` : "";
    gridLine = `⚡ Mains power (230V): OFFLINE${dur}`;
  }
  const modeLine = `🦉 Mode: ${st.state || "NORMAL"} / ${st.override || "AUTO"} (profile: ${st.profile || "—"})`;
  return `${r}\n${gridLine}\n${linkLine}\n${modeLine}`;
}

async function handleRouterEvent(request, env) {
  const raw = await readBodyLimited(request);
  if (raw === null) return new Response("Payload too large", { status: 413 });
  const params = new URLSearchParams(raw);
  if (!(await verifyRouterAuth(request, params, env))) {
    return new Response("Forbidden", { status: 403 });
  }

  const ev = params.get("event") || "";
  const reason = params.get("reason") || "";
  const allowedReasons = new Set(["outage", "recovery", "manual", "test"]);
  if (!allowedReasons.has(reason)) {
    return new Response("Bad request", { status: 400 });
  }

  const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
  const nowSec = Math.floor(Date.now() / 1000);
  const st = await loadState(env);
  const router = cleanText(params.get("router") || st.router || "OpenWrt", 40) || "OpenWrt";
  const profile = cleanText(params.get("profile") || st.profile || "unknown", 20);
  const durSec = Math.max(0, parseInt(params.get("duration_sec") || "0", 10) || 0);
  const evTs = Math.max(0, parseInt(params.get("ts") || "0", 10) || 0);

  // Drop stale out-of-order outage/recovery retries arriving after a newer router event
  if (
    (reason === "outage" || reason === "recovery") &&
    evTs >= MIN_VALID_EPOCH &&
    st.last_event_ts >= MIN_VALID_EPOCH &&
    evTs < st.last_event_ts
  ) {
    return new Response("OK", { status: 200 });
  }

  st.router = router;
  st.profile = profile;
  st.last_seen = nowSec;
  st.ups_offline = false;
  st.ups_down_since = 0;

  let msg = "";
  if (reason === "outage" && ev === "on") {
    const duplicate = st.last_alert_grid === "offline";
    st.grid = "offline";
    st.last_alert_grid = "offline";
    st.state = "OWL_STAGE1";
    if (!st.outage_since) st.outage_since = nowSec;
    if (evTs >= MIN_VALID_EPOCH) st.last_event_ts = evTs;
    if (!duplicate) {
      msg =
        lang === "uk"
          ? `⚡ ${router}: Світло зникло (220 В). Режим економії (${profile}) активовано.`
          : `⚡ ${router}: Mains power lost (230V). Low-power mode (${profile}) active.`;
    }
  } else if (reason === "recovery" && ev === "off") {
    const duplicate = st.last_alert_grid === "online";
    const calcDur = durSec > 0 ? durSec : st.outage_since > 0 ? nowSec - st.outage_since : 0;
    const durTxt = calcDur > 0 ? formatDuration(calcDur, lang) : "";
    st.grid = "online";
    st.last_alert_grid = "online";
    st.state = "NORMAL";
    st.outage_since = 0;
    if (evTs >= MIN_VALID_EPOCH) st.last_event_ts = evTs;
    if (!duplicate) {
      msg =
        lang === "uk"
          ? `✅ ${router}: Світло повернулося (220 В). Звичайний режим відновлено.${durTxt ? `\nНе було світла: ${durTxt}.` : ""}`
          : `✅ ${router}: Mains power restored (230V). Normal mode restored.${durTxt ? `\nOutage duration: ${durTxt}.` : ""}`;
    }
  } else if (reason === "manual") {
    st.state = ev === "on" ? "OWL_STAGE1" : "NORMAL";
    st.override = ev === "on" ? "FORCE_OWL" : "FORCE_NORMAL";
    msg =
      lang === "uk"
        ? ev === "on"
          ? `🔘 ${router}: Увімкнено ручний режим економії (${profile}).`
          : `🔘 ${router}: Ручний режим економії вимкнено.`
        : ev === "on"
        ? `🔘 ${router}: Manual low-power mode enabled (${profile}).`
        : `🔘 ${router}: Manual low-power mode disabled.`;
  } else if (reason === "test") {
    msg =
      lang === "uk"
        ? `🧪 ${router}: Тестове сповіщення openwrt-owl через Cloudflare Worker (профіль: ${profile}).`
        : `🧪 ${router}: openwrt-owl test alert via Cloudflare Worker (profile: ${profile}).`;
  }

  await saveState(env, st);
  if (msg) await broadcastAlerts(env, msg);
  return new Response("OK", { status: 200 });
}

async function handleRouterHeartbeat(request, env) {
  const raw = await readBodyLimited(request);
  if (raw === null) return new Response("Payload too large", { status: 413 });
  const params = new URLSearchParams(raw);
  if (!(await verifyRouterAuth(request, params, env))) {
    return new Response("Forbidden", { status: 403 });
  }

  const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
  const nowSec = Math.floor(Date.now() / 1000);
  const st = await loadState(env);
  const wasDown = Boolean(st.ups_offline);
  const downSince = st.ups_down_since || 0;

  const grid = params.get("grid");
  if (grid === "online" || grid === "offline") {
    if (grid === "offline" && st.grid !== "offline" && !st.outage_since) {
      st.outage_since = nowSec;
    } else if (grid === "online") {
      st.outage_since = 0;
    }
    st.grid = grid;
  }
  const stateVal = params.get("state");
  if (stateVal === "NORMAL" || stateVal === "OWL_STAGE1" || stateVal === "OWL_STAGE2") {
    st.state = stateVal;
  }
  const ovrVal = params.get("override");
  if (ovrVal === "AUTO" || ovrVal === "FORCE_OWL" || ovrVal === "FORCE_NORMAL") {
    st.override = ovrVal;
  }
  const router = cleanText(params.get("router") || st.router || "OpenWrt", 40);
  if (router) st.router = router;

  st.last_seen = nowSec;
  st.ups_offline = false;
  st.ups_down_since = 0;
  await saveState(env, st);

  if (wasDown) {
    const durTxt = downSince > 0 ? formatDuration(nowSec - downSince, lang) : "";
    const msg =
      lang === "uk"
        ? `🌐 ${st.router}: Роутер знову онлайн (зв'язок/ДБЖ відновлено).${durTxt ? `\nНе було зв'язку: ${durTxt}.` : ""}`
        : `🌐 ${st.router}: Router is back online (WAN/UPS restored).${durTxt ? `\nOffline duration: ${durTxt}.` : ""}`;
    await broadcastAlerts(env, msg);
  }

  return new Response("OK", { status: 200 });
}

async function handleTelegramWebhook(request, env) {
  const expectedSecret = env.TG_WEBHOOK_SECRET || "";
  const gotSecret = request.headers.get("x-telegram-bot-api-secret-token") || "";
  if (expectedSecret.length < 16 || !(await timingSafeEqualStr(gotSecret, expectedSecret))) {
    return new Response("Forbidden", { status: 403 });
  }

  const raw = await readBodyLimited(request);
  if (raw === null) return new Response("OK", { status: 200 });

  let update;
  try {
    update = JSON.parse(raw);
  } catch {
    return new Response("OK", { status: 200 });
  }

  const msg = update && update.message;
  if (!msg || !msg.chat || typeof msg.text !== "string") {
    return new Response("OK", { status: 200 });
  }
  if (msg.from && msg.from.is_bot) {
    return new Response("OK", { status: 200 });
  }

  // Strict allowlist: ALLOWED_CHAT_IDS (defaults to TARGET_CHAT_IDS) + optional ALLOWED_USER_IDS
  const allowedChats =
    env.ALLOWED_CHAT_IDS !== undefined ? parseIdSet(env.ALLOWED_CHAT_IDS) : parseIdSet(env.TARGET_CHAT_IDS);
  const chatId = String(msg.chat.id);
  if (!allowedChats.has(chatId)) {
    // Silent drop: never confirm bot existence or leak status to unknown chats/strangers
    return new Response("OK", { status: 200 });
  }

  const allowedUsers = parseIdSet(env.ALLOWED_USER_IDS);
  if (allowedUsers.size > 0) {
    const fromId = msg.from && msg.from.id !== undefined ? String(msg.from.id) : "";
    if (!allowedUsers.has(fromId)) {
      return new Response("OK", { status: 200 });
    }
  }

  const cmd = msg.text.trim().split(/\s+/)[0].split("@")[0].toLowerCase();
  const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
  const threadId = msg.message_thread_id ? String(msg.message_thread_id) : "";

  if (cmd === "/status" || cmd === "/start" || cmd === "/help") {
    const nowMs = Date.now();
    const prevMs = lastReplyByChat.get(chatId) || 0;
    if (nowMs - prevMs < CMD_COOLDOWN_MS) {
      return new Response("OK", { status: 200 });
    }
    lastReplyByChat.set(chatId, nowMs);

    if (cmd === "/status" || cmd === "/start") {
      const st = await loadState(env);
      const nowSec = Math.floor(nowMs / 1000);
      await sendTelegramMessage(env, chatId, buildStatusReply(st, nowSec, lang), threadId);
    } else {
      const helpTxt =
        lang === "uk"
          ? "Команди openwrt-owl:\n/status — перевірити наявність світла, зв'язок із роутером і поточний режим"
          : "openwrt-owl commands:\n/status — check mains power state, router link, and current low-power mode";
      await sendTelegramMessage(env, chatId, helpTxt, threadId);
    }
  }

  return new Response("OK", { status: 200 });
}

export default {
  async fetch(request, env) {
    if (request.method !== "POST") {
      return new Response("Not Found", { status: 404 });
    }
    const url = new URL(request.url);
    if (url.pathname === "/event") {
      return handleRouterEvent(request, env);
    }
    if (url.pathname === "/heartbeat") {
      return handleRouterHeartbeat(request, env);
    }
    if (url.pathname === "/telegram") {
      return handleTelegramWebhook(request, env);
    }
    return new Response("Not Found", { status: 404 });
  },

  async scheduled(_controller, env) {
    const st = await loadState(env);
    if (!st.last_seen || st.ups_offline) return;
    const timeoutSec = Math.max(180, parseInt(env.HEARTBEAT_TIMEOUT_SEC || "660", 10) || 660);
    const nowSec = Math.floor(Date.now() / 1000);
    if (nowSec - st.last_seen >= timeoutSec) {
      st.ups_offline = true;
      st.ups_down_since = st.last_seen;
      await saveState(env, st);
      const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
      const mins = Math.round((nowSec - st.last_seen) / 60);
      const text =
        lang === "uk"
          ? `🔋 ${st.router || "OpenWrt"}: Роутер недоступний (> ${mins} хв немає сигналу) — ймовірно сів ДБЖ або зник інтернет.`
          : `🔋 ${st.router || "OpenWrt"}: Router unreachable (> ${mins}m without heartbeat) — UPS battery may be depleted or WAN is down.`;
      await broadcastAlerts(env, text);
    }
  },
};
