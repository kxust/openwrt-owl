// openwrt-owl Cloudflare Worker (Free Tier)
// Power Alerts + Dead-Man's Switch + Monthly Power History + Interactive Telegram Menu + Signed SVG Dashboard
// Zero external dependencies. Free-tier safe: 5-min router heartbeat = ~288 KV writes/day (< 1,000/day limit).
//
// Required Secrets (set via `wrangler secret put`, NEVER commit to git):
//   TG_BOT_TOKEN          - Telegram Bot API token from @BotFather
//   TG_WEBHOOK_SECRET     - Random secret (>= 16 chars) registered via Telegram setWebhook
//   ROUTER_SECRET         - Random secret (>= 16 chars) shared with router /etc/owl.d/notify.conf
//   TARGET_CHAT_IDS       - Comma-separated numeric chat/group/channel IDs receiving automatic alerts
//
// Optional Secrets / Vars:
//   ALLOWED_CHAT_IDS      - Chat IDs allowed to query the bot (defaults to TARGET_CHAT_IDS; "none" = push-only)
//   ALLOWED_USER_IDS      - Optional user IDs allowed to query inside allowed chats/groups (enables group link guard)
//   TARGET_THREAD_ID      - Optional positive integer message_thread_id for Telegram forum topics
//   NOTIFY_LANG           - "en" (default) or "uk"
//   HEARTBEAT_TIMEOUT_SEC - Seconds without heartbeat before UPS/WAN-down alert (default: 660 = 11 min)
//   TIMEZONE              - IANA timezone for local days/reports (default: "UTC", e.g. "Europe/Kyiv")
//   QUIET_HOURS           - Optional silent window in local time (e.g. "23:00-07:00") using disable_notification
//   AUTO_DAILY_REPORT     - "1" (default) sends daily summary ~23:55 local time; "0" disables
//   AUTO_WEEKLY_REPORT    - "1" (default) sends Mon 09:00 summary for prior Mon-Sun week; "0" disables
//   AUTO_MONTHLY_REPORT   - "1" (default) sends 1st-of-month 09:05 summary for prior month; "0" disables
//   DASHBOARD_TTL_SEC     - Signed dashboard link lifetime in seconds (default: 86400, clamped 300..604800)

import { renderDashboardHtml, renderExpiredHtml } from "./dashboard.js";

const STATE_KEY = "router_state";
const HIST_PREFIX = "hist_";
const HIST_TTL_SEC = 400 * 86400;
const MAX_HIST_EVENTS_PER_MONTH = 2000;
const MAX_BODY_BYTES = 8192;
const CMD_COOLDOWN_MS = 5000;
const CB_COOLDOWN_MS = 1500;
const MIN_VALID_EPOCH = 1700000000;
const LOGICAL_MERGE_GAP_SEC = 60;
const LOG_PAGE_SIZE = 6;

const MONTH_RE = /^(20[2-9][0-9])-(0[1-9]|1[0-2])$/;
const EXP_RE = /^[0-9]{10,12}$/;
const SIG_RE = /^[0-9a-f]{64}$/;

const lastReplyByChat = new Map();
const lastCbByChat = new Map();
const dtfCache = new Map();
let cachedBotUsername = "";

const SECURITY_HEADERS_HTML = {
  "Content-Type": "text/html; charset=utf-8",
  "Cache-Control": "no-store, max-age=0",
  "Referrer-Policy": "no-referrer",
  "X-Robots-Tag": "noindex, nofollow, noarchive",
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
  "Content-Security-Policy":
    "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
};

const SECURITY_HEADERS_JSON = {
  "Content-Type": "application/json; charset=utf-8",
  "Cache-Control": "no-store, max-age=0",
  "Referrer-Policy": "no-referrer",
  "X-Robots-Tag": "noindex, nofollow, noarchive",
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
};

// ---------------------------------------------------------------------------
// Security & basic helpers
// ---------------------------------------------------------------------------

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

function bytesToHex(buf) {
  const arr = new Uint8Array(buf);
  let out = "";
  for (let i = 0; i < arr.length; i++) {
    out += arr[i].toString(16).padStart(2, "0");
  }
  return out;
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

function pad2(n) {
  return n < 10 ? `0${n}` : String(n);
}

function checkCooldown(map, key, cooldownMs, nowMs) {
  if (map.size > 500) {
    for (const [k, v] of map) {
      if (nowMs - v > 60000) map.delete(k);
    }
  }
  const prev = map.get(key) || 0;
  if (nowMs - prev < cooldownMs) return false;
  map.set(key, nowMs);
  return true;
}

function escapeTgHtml(str) {
  return String(str == null ? "" : str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function formatDuration(sec, lang) {
  const s = Math.max(0, Math.floor(Number(sec) || 0));
  const d = Math.floor(s / 86400);
  const h = Math.floor((s % 86400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (lang === "uk") {
    if (d > 0) return `${d} д ${h} год`;
    if (h > 0 && m > 0) return `${h} год ${m} хв`;
    if (h > 0) return `${h} год`;
    if (m > 0) return `${m} хв`;
    return `${s} с`;
  }
  if (d > 0) return `${d}d ${h}h`;
  if (h > 0 && m > 0) return `${h}h ${m}m`;
  if (h > 0) return `${h}h`;
  if (m > 0) return `${m}m`;
  return `${s}s`;
}

function formatHumanDuration(sec, lang) {
  const s = Math.max(0, Math.floor(Number(sec) || 0));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (lang === "uk") {
    if (h > 0 && m > 0) return `${h} год ${m} хв`;
    if (h > 0) return `${h} год`;
    return `${m} хв`;
  }
  if (h > 0 && m > 0) return `${h}h ${m}m`;
  if (h > 0) return `${h}h`;
  return `${m}m`;
}

function getWeekdayShort(dateStr, lang) {
  if (!dateStr || dateStr.length < 10) return "";
  const [y, m, d] = dateStr.split("-").map(Number);
  const wd = new Date(Date.UTC(y, m - 1, d)).getUTCDay();
  const list = lang === "uk" ? ["Нд", "Пн", "Вт", "Ср", "Чт", "Пт", "Сб"] : ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  return list[wd] || "";
}

function formatMonthTitle(ym, lang) {
  if (!ym || ym.length < 7) return ym || "";
  const [y, m] = ym.split("-").map(Number);
  const names =
    lang === "uk"
      ? ["Січень", "Лютий", "Березень", "Квітень", "Травень", "Червень", "Липень", "Серпень", "Вересень", "Жовтень", "Листопад", "Грудень"]
      : ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
  return `${names[m - 1] || ym} ${y}`;
}

function deplWord(n, lang) {
  if (lang !== "uk") return n === 1 ? "depletion" : "depletions";
  const a = Math.abs(n) % 100;
  const b = a % 10;
  if (a > 10 && a < 20) return "розрядів";
  if (b === 1) return "розряд";
  if (b >= 2 && b <= 4) return "розряди";
  return "розрядів";
}

function shortDate(dateStr) {
  if (!dateStr || dateStr.length < 10) return dateStr || "";
  return `${dateStr.slice(8, 10)}.${dateStr.slice(5, 7)}`;
}

function pctDot(pct) {
  const p = Number(pct) || 0;
  if (p >= 85) return "🟢";
  if (p >= 65) return "🟡";
  return "🔴";
}

function resolveAlertScopeIds(env, chatId) {
  const cid = String(chatId || "");
  if (!cid) return [];
  const targets = parseIdSet(env.TARGET_CHAT_IDS);
  if (!targets.size || targets.has(cid)) return [cid];
  // Admin DM controlling broadcast channel(s) when DM itself is not in TARGET_CHAT_IDS
  return [...targets];
}

function isChatMuted(env, st, chatId) {
  const scope = resolveAlertScopeIds(env, chatId);
  if (!scope.length || !Array.isArray(st.muted_chats)) return false;
  return scope.every((id) => st.muted_chats.includes(id));
}

function toggleChatMuted(env, st, chatId) {
  const scope = resolveAlertScopeIds(env, chatId);
  if (!scope.length) return false;
  const set = new Set(Array.isArray(st.muted_chats) ? st.muted_chats.map(String) : []);
  const shouldMute = !scope.every((id) => set.has(id));
  for (const id of scope) {
    if (shouldMute) set.add(id);
    else set.delete(id);
  }
  st.muted_chats = [...set].slice(-64);
  return shouldMute;
}

function getDefaultReportPref(env, kind) {
  if (kind === "d") return String(env.AUTO_DAILY_REPORT || "1") !== "0";
  if (kind === "w") return String(env.AUTO_WEEKLY_REPORT || "1") !== "0";
  if (kind === "m") return String(env.AUTO_MONTHLY_REPORT || "1") !== "0";
  return false;
}

function isReportEnabledForTarget(env, st, chatId, kind) {
  const cid = String(chatId || "");
  if (
    cid &&
    st &&
    st.report_prefs &&
    Object.prototype.hasOwnProperty.call(st.report_prefs, cid) &&
    st.report_prefs[cid] &&
    typeof st.report_prefs[cid][kind] === "boolean"
  ) {
    return st.report_prefs[cid][kind];
  }
  return getDefaultReportPref(env, kind);
}

function getEffectiveReportPrefs(env, st, chatId) {
  const scope = resolveAlertScopeIds(env, chatId);
  if (!scope.length) {
    return {
      d: getDefaultReportPref(env, "d"),
      w: getDefaultReportPref(env, "w"),
      m: getDefaultReportPref(env, "m"),
    };
  }
  return {
    d: scope.some((id) => isReportEnabledForTarget(env, st, id, "d")),
    w: scope.some((id) => isReportEnabledForTarget(env, st, id, "w")),
    m: scope.some((id) => isReportEnabledForTarget(env, st, id, "m")),
  };
}

function toggleChatReportPref(env, st, chatId, kind) {
  if (kind !== "d" && kind !== "w" && kind !== "m") return false;
  const scope = resolveAlertScopeIds(env, chatId);
  if (!scope.length) return false;
  if (!st.report_prefs || typeof st.report_prefs !== "object" || Array.isArray(st.report_prefs)) {
    st.report_prefs = {};
  }
  const next = !scope.every((id) => isReportEnabledForTarget(env, st, id, kind));
  for (const id of scope) {
    const cur =
      st.report_prefs[id] && typeof st.report_prefs[id] === "object" && !Array.isArray(st.report_prefs[id])
        ? { ...st.report_prefs[id] }
        : {};
    cur[kind] = next;
    st.report_prefs[id] = cur;
  }
  const keys = Object.keys(st.report_prefs);
  if (keys.length > 64) {
    for (const k of keys.slice(0, keys.length - 64)) delete st.report_prefs[k];
  }
  return next;
}

function getReportTargetIds(env, st, kind) {
  const targets = parseIdSet(env.TARGET_CHAT_IDS);
  const mutedSet = new Set(Array.isArray(st.muted_chats) ? st.muted_chats.map(String) : []);
  const out = [];
  for (const cid of targets) {
    const sid = String(cid);
    if (mutedSet.has(sid)) continue;
    if (isReportEnabledForTarget(env, st, sid, kind)) out.push(sid);
  }
  return out;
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
  // Fallback for older OpenWrt 22.03 uclient-fetch without --header (inside TLS POST body only)
  const bodyToken = params ? params.get("token") || "" : "";
  if (bodyToken) {
    return timingSafeEqualStr(bodyToken, secret);
  }
  return false;
}

// ---------------------------------------------------------------------------
// Timezone, DST & Quiet Hours helpers (native V8 Intl.DateTimeFormat)
// ---------------------------------------------------------------------------

function getValidTimeZone(env) {
  const candidate = String(env.TIMEZONE || "UTC").trim();
  if (!candidate) return "UTC";
  if (dtfCache.has(candidate)) return candidate;
  try {
    const fmt = new Intl.DateTimeFormat("en-GB", {
      timeZone: candidate,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hourCycle: "h23",
    });
    dtfCache.set(candidate, fmt);
    return candidate;
  } catch {
    return "UTC";
  }
}

function getDtf(tz) {
  let fmt = dtfCache.get(tz);
  if (!fmt) {
    fmt = new Intl.DateTimeFormat("en-GB", {
      timeZone: tz,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hourCycle: "h23",
    });
    dtfCache.set(tz, fmt);
  }
  return fmt;
}

function getTzParts(epochSec, tz) {
  const dtf = getDtf(tz);
  const parts = dtf.formatToParts(new Date(Math.floor(epochSec) * 1000));
  const out = { year: 1970, month: 1, day: 1, hour: 0, minute: 0, second: 0 };
  for (const p of parts) {
    if (p.type === "year") out.year = Number(p.value);
    else if (p.type === "month") out.month = Number(p.value);
    else if (p.type === "day") out.day = Number(p.value);
    else if (p.type === "hour") out.hour = Number(p.value) % 24;
    else if (p.type === "minute") out.minute = Number(p.value);
    else if (p.type === "second") out.second = Number(p.value);
  }
  out.monthStr = `${out.year}-${pad2(out.month)}`;
  out.dateStr = `${out.monthStr}-${pad2(out.day)}`;
  out.hm = `${pad2(out.hour)}:${pad2(out.minute)}`;
  // 0 = Sun, 1 = Mon ... 6 = Sat
  out.weekday = new Date(Date.UTC(out.year, out.month - 1, out.day)).getUTCDay();
  return out;
}

function tzOffsetSec(epochSec, tz) {
  const p = getTzParts(epochSec, tz);
  const asUtcMs = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second);
  return Math.round(asUtcMs / 1000) - Math.floor(epochSec);
}

function localMidnightUtcSec(dateStr, tz) {
  const [y, m, d] = dateStr.split("-").map(Number);
  const naiveUtc = Math.floor(Date.UTC(y, m - 1, d, 0, 0, 0) / 1000);
  // 2-step iterative convergence handles DST spring-forward/fall-back exact midnight
  const off1 = tzOffsetSec(naiveUtc, tz);
  let candidate = naiveUtc - off1;
  const off2 = tzOffsetSec(candidate, tz);
  candidate = naiveUtc - off2;
  return candidate;
}

function shiftDateStr(dateStr, deltaDays) {
  const [y, m, d] = dateStr.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d + deltaDays));
  return `${dt.getUTCFullYear()}-${pad2(dt.getUTCMonth() + 1)}-${pad2(dt.getUTCDate())}`;
}

function daysInMonth(year, month) {
  return new Date(Date.UTC(year, month, 0)).getUTCDate();
}

function shiftMonthStr(monthStr, deltaMonths) {
  const [y, m] = monthStr.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1 + deltaMonths, 1));
  return `${dt.getUTCFullYear()}-${pad2(dt.getUTCMonth() + 1)}`;
}

function monthsBetween(startDateStr, endDateStr) {
  const out = [];
  let cur = startDateStr.slice(0, 7);
  const endYm = endDateStr.slice(0, 7);
  let guard = 0;
  while (cur <= endYm && guard < 12) {
    out.push(cur);
    cur = shiftMonthStr(cur, 1);
    guard++;
  }
  return out;
}

function normalizeQuietWindow(raw) {
  const s = String(raw || "").trim();
  if (!s) return "";
  const m = /^([01]?[0-9]|2[0-3]):([0-5][0-9])\s*[-–—]\s*([01]?[0-9]|2[0-3]):([0-5][0-9])$/.exec(s);
  if (!m) return "";
  const startMin = Number(m[1]) * 60 + Number(m[2]);
  const endMin = Number(m[3]) * 60 + Number(m[4]);
  if (startMin === endMin) return "";
  return `${pad2(Number(m[1]))}:${m[2]}-${pad2(Number(m[3]))}:${m[4]}`;
}

function formatQuietDisplay(win) {
  const norm = normalizeQuietWindow(win);
  return norm ? norm.replace("-", "–") : "";
}

function isQuietTimeForWindow(nowSec, win, tz) {
  const norm = normalizeQuietWindow(win);
  if (!norm) return false;
  const startMin = Number(norm.slice(0, 2)) * 60 + Number(norm.slice(3, 5));
  const endMin = Number(norm.slice(6, 8)) * 60 + Number(norm.slice(9, 11));
  const p = getTzParts(nowSec, tz);
  const curMin = p.hour * 60 + p.minute;
  if (startMin < endMin) {
    return curMin >= startMin && curMin < endMin;
  }
  // Overnight quiet window, e.g. 23:00-07:00
  return curMin >= startMin || curMin < endMin;
}

function getEffectiveQuietWindow(env, st, chatId) {
  const scope = resolveAlertScopeIds(env, chatId);
  const cid = scope.length ? scope[0] : String(chatId || "");
  if (cid && st && st.quiet_chats && Object.prototype.hasOwnProperty.call(st.quiet_chats, cid)) {
    return st.quiet_chats[cid];
  }
  return normalizeQuietWindow(env.QUIET_HOURS || "");
}

function setChatQuietWindow(env, st, chatId, value) {
  const scope = resolveAlertScopeIds(env, chatId).filter((id) => /^-?[0-9]+$/.test(id));
  if (!scope.length) return "";
  const norm = value === "" ? "" : normalizeQuietWindow(value);
  const next = {};
  const existing = st.quiet_chats && typeof st.quiet_chats === "object" ? st.quiet_chats : {};
  for (const [k, v] of Object.entries(existing)) {
    if (!scope.includes(k) && /^-?[0-9]+$/.test(k)) next[k] = v;
  }
  for (const id of scope) {
    next[id] = norm;
  }
  const keys = Object.keys(next);
  if (keys.length > 64) {
    for (const oldK of keys.slice(0, keys.length - 64)) delete next[oldK];
  }
  st.quiet_chats = next;
  return norm;
}

// ---------------------------------------------------------------------------
// HMAC-SHA256 Dashboard Token Auth
// ---------------------------------------------------------------------------

async function deriveDashKey(env) {
  const tgSec = env.TG_WEBHOOK_SECRET || "";
  const rtSec = env.ROUTER_SECRET || "";
  if (tgSec.length < 16 || rtSec.length < 16) return null;
  const enc = new TextEncoder();
  const digest = await crypto.subtle.digest("SHA-256", enc.encode(`owl-dash-key-v1:${tgSec}:${rtSec}`));
  return crypto.subtle.importKey("raw", digest, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
}

function getDashTtlSec(env) {
  const raw = parseInt(env.DASHBOARD_TTL_SEC || "86400", 10);
  if (!Number.isFinite(raw)) return 86400;
  return Math.max(300, Math.min(604800, raw));
}

async function signDashToken(env, nowSec) {
  const key = await deriveDashKey(env);
  if (!key) return null;
  const ttl = getDashTtlSec(env);
  const exp = String(Math.floor(nowSec) + ttl);
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`owl-dash:${exp}`));
  return { exp, sig: bytesToHex(mac), ttl };
}

async function verifyDashToken(env, expStr, sigStr, nowSec) {
  if (!EXP_RE.test(expStr || "") || !SIG_RE.test(sigStr || "")) return false;
  const exp = Number(expStr);
  if (!Number.isFinite(exp) || exp < Math.floor(nowSec)) return false;
  const key = await deriveDashKey(env);
  if (!key) return false;
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`owl-dash:${expStr}`));
  const expected = bytesToHex(mac);
  return timingSafeEqualStr(sigStr, expected);
}

// ---------------------------------------------------------------------------
// State & Monthly KV History
// ---------------------------------------------------------------------------

function defaultState() {
  return {
    grid: "unknown",
    last_alert_grid: "",
    state: "NORMAL",
    override: "AUTO",
    profile: "unknown",
    router: "OpenWrt",
    first_seen: 0,
    last_seen: 0,
    last_event_ts: 0,
    last_change_ts: 0,
    outage_since: 0,
    ups_offline: false,
    ups_down_since: 0,
    awaiting_post_boot_grid: false,
    open_interval: null,
    worker_origin: "",
    last_daily_report: "",
    last_weekly_report: "",
    last_monthly_report: "",
    muted_chats: [],
    quiet_chats: {},
    report_prefs: {},
    ups_hold_samples: [],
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
    const st = { ...defaultState(), ...parsed };
    st.muted_chats = Array.isArray(st.muted_chats) ? st.muted_chats.filter((x) => /^-?[0-9]+$/.test(String(x))).map(String) : [];
    const cleanQuiet = {};
    if (parsed.quiet_chats && typeof parsed.quiet_chats === "object" && !Array.isArray(parsed.quiet_chats)) {
      for (const [k, v] of Object.entries(parsed.quiet_chats).slice(-64)) {
        if (/^-?[0-9]+$/.test(k)) {
          if (v === "") cleanQuiet[k] = "";
          else {
            const nw = normalizeQuietWindow(v);
            if (nw) cleanQuiet[k] = nw;
          }
        }
      }
    }
    st.quiet_chats = cleanQuiet;
    const cleanReports = {};
    if (parsed.report_prefs && typeof parsed.report_prefs === "object" && !Array.isArray(parsed.report_prefs)) {
      for (const [k, v] of Object.entries(parsed.report_prefs).slice(-64)) {
        if (/^-?[0-9]+$/.test(k) && v && typeof v === "object" && !Array.isArray(v)) {
          const entry = {};
          if (typeof v.d === "boolean") entry.d = v.d;
          if (typeof v.w === "boolean") entry.w = v.w;
          if (typeof v.m === "boolean") entry.m = v.m;
          if (Object.keys(entry).length > 0) cleanReports[k] = entry;
        }
      }
    }
    st.report_prefs = cleanReports;
    st.ups_hold_samples = Array.isArray(st.ups_hold_samples)
      ? st.ups_hold_samples.map((x) => Math.floor(Number(x) || 0)).filter((x) => x >= 60 && x <= 7 * 86400).slice(-10)
      : [];
    // Backward-compatible migration from older worker state
    if (!st.first_seen && st.last_seen > 0) {
      st.first_seen = st.last_seen;
    }
    if (!st.open_interval) {
      if (st.ups_offline && st.ups_down_since > 0) {
        st.open_interval = {
          type: "ups_down",
          start: st.ups_down_since,
          hold_sec: 0,
          dep: st.grid === "offline" || st.outage_since > 0,
        };
      } else if (st.grid === "offline" && st.outage_since > 0) {
        st.open_interval = { type: "outage", start: st.outage_since, hold_sec: 0 };
      }
    }
    return st;
  } catch {
    return defaultState();
  }
}

async function saveState(env, st) {
  await env.OWL_STATE.put(STATE_KEY, JSON.stringify(st));
}

function captureWorkerOrigin(st, request) {
  try {
    const u = new URL(request.url);
    if (
      u.protocol === "https:" &&
      !u.username &&
      !u.password &&
      u.hostname.length > 0 &&
      u.hostname.length <= 253 &&
      u.origin !== st.worker_origin
    ) {
      st.worker_origin = u.origin;
      return true;
    }
  } catch {
    // ignore malformed URL
  }
  return false;
}

async function loadMonthEvents(env, monthStr) {
  if (!MONTH_RE.test(monthStr)) return [];
  const raw = await env.OWL_STATE.get(`${HIST_PREFIX}${monthStr}`);
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

async function saveMonthEvents(env, monthStr, events) {
  if (!MONTH_RE.test(monthStr)) return [];
  const cleaned = events
    .filter((e) => e && (e.t === "outage" || e.t === "ups_down") && Number(e.s) > 0 && Number(e.e) > Number(e.s))
    .sort((a, b) => a.s - b.s || a.e - b.e);
  const trimmed =
    cleaned.length > MAX_HIST_EVENTS_PER_MONTH
      ? cleaned.slice(cleaned.length - MAX_HIST_EVENTS_PER_MONTH)
      : cleaned;
  await env.OWL_STATE.put(`${HIST_PREFIX}${monthStr}`, JSON.stringify(trimmed), {
    expirationTtl: HIST_TTL_SEC,
  });
  return trimmed;
}

async function appendIntervalToHistory(env, tz, type, startSec, endSec, holdSec = 0, depleted = false) {
  const sAll = Math.floor(Number(startSec) || 0);
  const eAll = Math.floor(Number(endSec) || 0);
  const writtenByMonth = Object.create(null);
  if ((type !== "outage" && type !== "ups_down") || sAll < MIN_VALID_EPOCH || eAll <= sAll) {
    return writtenByMonth;
  }
  let cur = sAll;
  let firstChunk = true;
  let guard = 0;
  while (cur < eAll && guard < 12) {
    const p = getTzParts(cur, tz);
    const nextYm = shiftMonthStr(p.monthStr, 1);
    const nextMonthStart = localMidnightUtcSec(`${nextYm}-01`, tz);
    const chunkEnd = Math.min(eAll, nextMonthStart);
    if (chunkEnd > cur) {
      const existing = await loadMonthEvents(env, p.monthStr);
      const dup = existing.some((x) => x.t === type && x.s === cur && x.e === chunkEnd);
      if (!dup) {
        const entry = {
          t: type,
          s: cur,
          e: chunkEnd,
          ...(type === "ups_down" && firstChunk && holdSec > 0 ? { hold: Math.floor(holdSec) } : {}),
          ...(type === "ups_down" && depleted ? { dep: 1 } : {}),
        };
        existing.push(entry);
        writtenByMonth[p.monthStr] = await saveMonthEvents(env, p.monthStr, existing);
      } else {
        writtenByMonth[p.monthStr] = existing;
      }
      firstChunk = false;
    }
    cur = Math.max(chunkEnd, cur + 1);
    guard++;
  }
  return writtenByMonth;
}

async function loadEventsForMonths(env, monthStrs) {
  const unique = [...new Set(monthStrs.filter((m) => MONTH_RE.test(m)))].slice(0, 3);
  if (!unique.length) return [];
  const lists = await Promise.all(unique.map((m) => loadMonthEvents(env, m)));
  const merged = [];
  for (const lst of lists) {
    for (const item of lst) merged.push(item);
  }
  return merged;
}

// ---------------------------------------------------------------------------
// Analytics Engine (DST-aware, ups_down priority, logical blackout merging)
// ---------------------------------------------------------------------------

function mergeLogicalOutages(rawIntervals, tz) {
  const sorted = rawIntervals
    .filter((iv) => iv && (iv.t === "outage" || iv.t === "ups_down") && iv.e > iv.s)
    .sort((a, b) => a.s - b.s || a.e - b.e);
  const merged = [];
  for (const iv of sorted) {
    const last = merged.length ? merged[merged.length - 1] : null;
    if (last && iv.s - last.end <= LOGICAL_MERGE_GAP_SEC) {
      const segDur = iv.e - Math.max(iv.s, last.end);
      if (segDur > 0) {
        if (iv.t === "ups_down") last.ups_down_sec += segDur;
        else last.outage_sec += segDur;
      }
      if (iv.t === "ups_down") {
        if (iv.hold && iv.hold > 0 && !last.hold_sec) {
          last.hold_sec = Math.floor(iv.hold);
        }
        if (iv.dep) last.dep = true;
      }
      last.end = Math.max(last.end, iv.e);
      if (iv.open) last.open = true;
    } else {
      const dur = iv.e - iv.s;
      merged.push({
        start: iv.s,
        end: iv.e,
        open: Boolean(iv.open),
        outage_sec: iv.t === "outage" ? dur : 0,
        ups_down_sec: iv.t === "ups_down" ? dur : 0,
        ups_depleted: false,
        dep: Boolean(iv.t === "ups_down" && iv.dep),
        hold_sec: iv.t === "ups_down" && iv.hold > 0 ? Math.floor(iv.hold) : 0,
      });
    }
  }
  return merged.map((o) => {
    const sp = getTzParts(o.start, tz);
    const ep = getTzParts(o.end, tz);
    // True UPS battery depletion requires a preceding grid outage (explicit dep flag, hold_sec > 0, or outage_sec > 0);
    // standalone ups_down without any grid outage signal is a WAN/ISP drop or unbuffered offline period.
    const upsDepleted = o.ups_down_sec > 0 && (o.dep || o.hold_sec > 0 || o.outage_sec > 0);
    const holdSec = upsDepleted ? (o.hold_sec > 0 ? o.hold_sec : o.outage_sec) : 0;
    const { dep: _dep, ...rest } = o;
    return {
      ...rest,
      ups_depleted: upsDepleted,
      hold_sec: holdSec,
      duration_sec: Math.max(0, o.end - o.start),
      start_date: sp.dateStr,
      end_date: ep.dateStr,
      start_hm: sp.hm,
      end_hm: ep.hm,
    };
  });
}

function buildResolvedSegments(winStart, winEnd, intervals) {
  // Returns contiguous non-overlapping segments across [winStart, winEnd] with ups_down > outage > on
  if (winEnd <= winStart) return [];
  const cuts = new Set([winStart, winEnd]);
  const relevant = [];
  for (const iv of intervals) {
    const s = Math.max(winStart, iv.s);
    const e = Math.min(winEnd, iv.e);
    if (e > s) {
      cuts.add(s);
      cuts.add(e);
      relevant.push({ t: iv.t, s, e, open: Boolean(iv.open && iv.e >= winEnd) });
    }
  }
  const points = [...cuts].sort((a, b) => a - b);
  const out = [];
  for (let i = 0; i < points.length - 1; i++) {
    const a = points[i];
    const b = points[i + 1];
    if (b <= a) continue;
    let t = "on";
    let isOpen = false;
    for (const iv of relevant) {
      if (iv.s <= a && iv.e >= b) {
        if (iv.t === "ups_down") {
          t = "ups_down";
          isOpen = isOpen || iv.open;
        } else if (iv.t === "outage" && t !== "ups_down") {
          t = "outage";
          isOpen = isOpen || iv.open;
        }
      }
    }
    const prev = out.length ? out[out.length - 1] : null;
    if (prev && prev.t === t && prev.e === a) {
      prev.e = b;
      prev.open = prev.open || isOpen;
    } else {
      out.push({ t, s: a, e: b, open: isOpen });
    }
  }
  return out;
}

function computeRangeStats({ startDateStr, endDateStr, st, events, nowSec, tz }) {
  const obsStart = st.first_seen > 0 ? st.first_seen : 0;
  const allIntervals = events.map((e) => ({
    t: e.t,
    s: Number(e.s),
    e: Number(e.e),
    hold: Number(e.hold) || 0,
    dep: Boolean(e.dep),
    open: false,
  }));
  if (st.open_interval && st.open_interval.start > 0 && nowSec > st.open_interval.start) {
    allIntervals.push({
      t: st.open_interval.type === "ups_down" ? "ups_down" : "outage",
      s: Math.floor(st.open_interval.start),
      e: nowSec,
      hold: Math.floor(st.open_interval.hold_sec || 0),
      dep: Boolean(st.open_interval.dep),
      open: true,
    });
  }

  const rangeStartSec = localMidnightUtcSec(startDateStr, tz);
  const rangeEndSec = localMidnightUtcSec(shiftDateStr(endDateStr, 1), tz);
  const clampedIntervals = allIntervals
    .map((iv) => ({
      ...iv,
      s: Math.max(rangeStartSec, iv.s),
      e: Math.min(Math.min(rangeEndSec, nowSec), iv.e),
    }))
    .filter((iv) => iv.e > iv.s);

  const logicalAll = mergeLogicalOutages(clampedIntervals, tz);
  const hourly = Array.from({ length: 24 }, (_, hour) => ({
    hour,
    tracked_sec: 0,
    on_sec: 0,
    pct: 0,
  }));

  const days = [];
  let totalTracked = 0;
  let totalOn = 0;
  let totalOutage = 0;
  let totalUpsDown = 0;
  let curDate = startDateStr;
  let guard = 0;

  while (curDate <= endDateStr && guard < 40) {
    const dayStart = localMidnightUtcSec(curDate, tz);
    const dayEnd = localMidnightUtcSec(shiftDateStr(curDate, 1), tz);
    const dayMin = Math.max(60, Math.round((dayEnd - dayStart) / 60));
    const winStart = obsStart > 0 ? Math.max(dayStart, obsStart) : dayEnd;
    const winEnd = Math.min(dayEnd, nowSec);
    const trackedSec = Math.max(0, winEnd - winStart);

    let onSec = 0;
    let outageSec = 0;
    let upsDownSec = 0;
    const segments = [];

    if (trackedSec > 0) {
      const resolved = buildResolvedSegments(winStart, winEnd, clampedIntervals);
      for (const seg of resolved) {
        const dur = seg.e - seg.s;
        if (seg.t === "on") onSec += dur;
        else if (seg.t === "ups_down") upsDownSec += dur;
        else outageSec += dur;
        segments.push({
          type: seg.t,
          start_min: Number(((seg.s - dayStart) / 60).toFixed(2)),
          end_min: Number(((seg.e - dayStart) / 60).toFixed(2)),
          start_hm: getTzParts(seg.s, tz).hm,
          end_hm: seg.e >= dayEnd ? "24:00" : getTzParts(seg.e, tz).hm,
          start_ts: seg.s,
          end_ts: seg.e,
          open: seg.open,
        });
        // Distribute into local hour-of-day buckets (0..23)
        let hc = seg.s;
        let hGuard = 0;
        while (hc < seg.e && hGuard < 30) {
          const hp = getTzParts(hc, tz);
          const nextHour = hc + (3600 - (hp.minute * 60 + hp.second));
          const hEnd = Math.min(seg.e, Math.max(hc + 1, nextHour));
          const hd = hEnd - hc;
          hourly[hp.hour].tracked_sec += hd;
          if (seg.t === "on") hourly[hp.hour].on_sec += hd;
          hc = hEnd;
          hGuard++;
        }
      }
    }

    const dayLogicalCount = logicalAll.filter((o) => o.start < dayEnd && o.end > dayStart).length;
    totalTracked += trackedSec;
    totalOn += onSec;
    totalOutage += outageSec;
    totalUpsDown += upsDownSec;

    days.push({
      date: curDate,
      day_min: dayMin,
      tracked_sec: trackedSec,
      on_sec: onSec,
      outage_sec: outageSec,
      ups_down_sec: upsDownSec,
      on_pct: trackedSec > 0 ? Number(((onSec / trackedSec) * 100).toFixed(1)) : 0,
      outage_count: dayLogicalCount,
      segments,
    });

    curDate = shiftDateStr(curDate, 1);
    guard++;
  }

  for (const h of hourly) {
    h.pct = h.tracked_sec > 0 ? Number(((h.on_sec / h.tracked_sec) * 100).toFixed(1)) : 0;
  }

  const offSec = totalOutage + totalUpsDown;
  const outageCount = logicalAll.length;
  const maxOutageSec = logicalAll.reduce((m, o) => Math.max(m, o.duration_sec), 0);
  const avgOutageSec =
    outageCount > 0
      ? Math.round(logicalAll.reduce((s, o) => s + o.duration_sec, 0) / outageCount)
      : 0;

  const upsEvents = logicalAll.filter((o) => o.ups_depleted);
  const holds = upsEvents.map((o) => o.hold_sec).filter((v) => v > 0);
  const upsStats = {
    depletions: upsEvents.length,
    avg_hold_sec: holds.length ? Math.round(holds.reduce((a, b) => a + b, 0) / holds.length) : 0,
    max_hold_sec: holds.length ? Math.max(...holds) : 0,
    total_ups_down_sec: totalUpsDown,
  };

  return {
    days,
    hourly_prob: hourly,
    logical_outages: logicalAll.slice().reverse(),
    summary: {
      tracked_sec: totalTracked,
      on_sec: totalOn,
      outage_sec: totalOutage,
      ups_down_sec: totalUpsDown,
      off_sec: offSec,
      on_pct: totalTracked > 0 ? Number(((totalOn / totalTracked) * 100).toFixed(1)) : 0,
      off_pct: totalTracked > 0 ? Number(((offSec / totalTracked) * 100).toFixed(1)) : 0,
      outage_count: outageCount,
      avg_outage_sec: avgOutageSec,
      max_outage_sec: maxOutageSec,
    },
    ups_stats: upsStats,
  };
}

function computeUpsEstHoldSec(st, fallbackEvents = []) {
  if (Array.isArray(st.ups_hold_samples) && st.ups_hold_samples.length > 0) {
    const sum = st.ups_hold_samples.reduce((a, b) => a + b, 0);
    return Math.round(sum / st.ups_hold_samples.length);
  }
  const holds = [];
  for (const e of fallbackEvents || []) {
    if (e && e.t === "ups_down" && Number(e.hold) >= 60) {
      holds.push(Math.floor(Number(e.hold)));
    }
  }
  if (!holds.length) return 0;
  return Math.round(holds.reduce((a, b) => a + b, 0) / holds.length);
}

function formatHumanMode(st, lang) {
  const uk = lang === "uk";
  const stState = st.state || "NORMAL";
  const stOvr = st.override || "AUTO";
  const prof = st.profile && st.profile !== "unknown" ? escapeTgHtml(st.profile) : "";
  let stateLbl;
  if (uk) {
    stateLbl =
      stState === "OWL_STAGE2"
        ? "Економія активна · 5/6 ГГц вимкнено"
        : stState === "OWL_STAGE1"
        ? "Економія активна · LED/CPU"
        : "Штатний режим";
  } else {
    stateLbl =
      stState === "OWL_STAGE2"
        ? "Eco active · 5/6 GHz off"
        : stState === "OWL_STAGE1"
        ? "Eco active · LED/CPU"
        : "Normal mode";
  }
  const ovrLbl =
    stOvr === "FORCE_OWL" || stOvr === "FORCE_NORMAL"
      ? uk ? "вручну кнопкою" : "manual button"
      : uk ? "авто" : "auto";
  const detail = prof ? `${ovrLbl} · ${prof}` : ovrLbl;
  return `<b>${stateLbl}</b> <i>(${detail})</i>`;
}

async function buildStatsPayload(env, st, view, monthParam, nowSec, tz) {
  const todayStr = getTzParts(nowSec, tz).dateStr;
  const currentMonth = todayStr.slice(0, 7);
  let startDateStr = shiftDateStr(todayStr, -6);
  let endDateStr = todayStr;
  let normView = view || "7d";
  let normMonth = MONTH_RE.test(monthParam || "") ? monthParam : currentMonth;

  if (normView === "today") {
    startDateStr = todayStr;
    endDateStr = todayStr;
  } else if (normView === "30d") {
    startDateStr = shiftDateStr(todayStr, -29);
    endDateStr = todayStr;
  } else if (normView === "month") {
    if (normMonth > currentMonth) normMonth = currentMonth;
    const [y, m] = normMonth.split("-").map(Number);
    startDateStr = `${normMonth}-01`;
    const lastDay = `${normMonth}-${pad2(daysInMonth(y, m))}`;
    endDateStr = lastDay > todayStr ? todayStr : lastDay;
  } else {
    normView = "7d";
    startDateStr = shiftDateStr(todayStr, -6);
    endDateStr = todayStr;
  }

  const events = await loadEventsForMonths(env, monthsBetween(startDateStr, endDateStr));
  const stats = computeRangeStats({ startDateStr, endDateStr, st, events, nowSec, tz });
  const upsEstHoldSec = computeUpsEstHoldSec(st, events) || stats.ups_stats.avg_hold_sec || 0;

  return {
    router: st.router || "OpenWrt",
    grid: st.grid,
    ups_offline: Boolean(st.ups_offline),
    state: st.state || "NORMAL",
    override: st.override || "AUTO",
    profile: st.profile || "unknown",
    tz,
    now_sec: nowSec,
    today_date: todayStr,
    first_seen: st.first_seen || 0,
    last_seen: st.last_seen || 0,
    last_change_ts: st.last_change_ts || 0,
    outage_since: st.outage_since || 0,
    ups_down_since: st.ups_down_since || 0,
    ups_est_hold_sec: upsEstHoldSec,
    view: normView,
    month: normMonth,
    start_date: startDateStr,
    end_date: endDateStr,
    ...stats,
  };
}

// ---------------------------------------------------------------------------
// Telegram Bot API helpers
// ---------------------------------------------------------------------------

async function callTelegramApi(env, method, payload) {
  const botToken = env.TG_BOT_TOKEN || "";
  if (!botToken) return false;
  const hasTimeout = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function";
  const opts = {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
    ...(hasTimeout ? { signal: AbortSignal.timeout(8000) } : {}),
  };
  try {
    const resp = await fetch(`https://api.telegram.org/bot${botToken}/${method}`, opts);
    return resp.ok;
  } catch {
    return false;
  }
}

async function getBotUsername(env) {
  if (cachedBotUsername) return cachedBotUsername;
  const cfg = String(env.BOT_USERNAME || "").trim().replace(/^@/, "").toLowerCase();
  if (cfg) {
    cachedBotUsername = cfg;
    return cachedBotUsername;
  }
  const botToken = env.TG_BOT_TOKEN || "";
  if (!botToken) return "";
  const hasTimeout = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function";
  const opts = {
    method: "GET",
    ...(hasTimeout ? { signal: AbortSignal.timeout(5000) } : {}),
  };
  try {
    const resp = await fetch(`https://api.telegram.org/bot${botToken}/getMe`, opts);
    if (!resp.ok) return "";
    const data = await resp.json();
    const uname =
      data && data.ok && data.result && typeof data.result.username === "string"
        ? data.result.username.trim().toLowerCase()
        : "";
    if (uname) cachedBotUsername = uname;
    return uname;
  } catch {
    return "";
  }
}

async function sendTelegramMessage(env, chatId, text, threadId, extra = {}) {
  if (!chatId || !text) return false;
  const hasThread = Boolean(threadId && /^[0-9]+$/.test(String(threadId)) && String(chatId).startsWith("-100"));
  const payload = {
    chat_id: chatId,
    text,
    parse_mode: "HTML",
    disable_web_page_preview: true,
    ...extra,
    ...(hasThread ? { message_thread_id: Number(threadId) } : {}),
  };
  return callTelegramApi(env, "sendMessage", payload);
}

async function editTelegramMessage(env, chatId, messageId, text, replyMarkup) {
  if (!chatId || !messageId || !text) return false;
  const payload = {
    chat_id: chatId,
    message_id: messageId,
    text,
    parse_mode: "HTML",
    disable_web_page_preview: true,
    ...(replyMarkup ? { reply_markup: replyMarkup } : {}),
  };
  return callTelegramApi(env, "editMessageText", payload);
}

async function answerCallbackQuery(env, callbackQueryId, text = "") {
  if (!callbackQueryId) return false;
  const payload = {
    callback_query_id: callbackQueryId,
    ...(text ? { text } : {}),
  };
  return callTelegramApi(env, "answerCallbackQuery", payload);
}

function hasUnmutedTargets(env, mutedChats) {
  const targets = parseIdSet(env.TARGET_CHAT_IDS);
  if (!targets.size) return false;
  const mutedSet = mutedChats ? new Set([...mutedChats].map(String)) : new Set();
  for (const cid of targets) {
    if (!mutedSet.has(String(cid))) return true;
  }
  return false;
}

async function broadcastAlerts(
  env,
  text,
  { silent = false, useQuiet = false, st = null, nowSec = 0, tz = "UTC", replyMarkup = null, mutedChats = null, targetIds = null } = {}
) {
  const targets = targetIds ? new Set([...targetIds].map(String)) : parseIdSet(env.TARGET_CHAT_IDS);
  const mutedSet = mutedChats ? new Set([...mutedChats].map(String)) : new Set();
  const threadId = env.TARGET_THREAD_ID || "";
  const jobs = [];
  for (const cid of targets) {
    if (mutedSet.has(String(cid))) continue;
    const extra = {};
    let chatSilent = Boolean(silent);
    if (!chatSilent && useQuiet) {
      const win = getEffectiveQuietWindow(env, st, cid);
      if (win && isQuietTimeForWindow(nowSec, win, tz)) {
        chatSilent = true;
      }
    }
    if (chatSilent) extra.disable_notification = true;
    if (replyMarkup) extra.reply_markup = replyMarkup;
    jobs.push(sendTelegramMessage(env, cid, text, threadId, extra));
  }
  await Promise.allSettled(jobs);
}

async function buildBroadcastMarkup(env, st, nowSec, lang) {
  const uk = lang === "uk";
  const menuBtn = { text: uk ? "📊 Меню" : "📊 Menu", callback_data: "home" };
  const allowedUsers = parseIdSet(env.ALLOWED_USER_IDS);
  let chartUrl = "";
  // Group privacy guard: never embed pre-signed URLs in broadcasts when ALLOWED_USER_IDS is set
  if (allowedUsers.size === 0 && st.worker_origin) {
    const tok = await signDashToken(env, nowSec);
    if (tok) {
      chartUrl = `${st.worker_origin}/dashboard?exp=${tok.exp}&sig=${tok.sig}`;
    }
  }
  const row = chartUrl
    ? [menuBtn, { text: uk ? "📈 Графік" : "📈 Chart", url: chartUrl }]
    : [menuBtn];
  return { inline_keyboard: [row] };
}

// ---------------------------------------------------------------------------
// Interactive Menu Views (compact 4-row layout + single [📋 Журнал · 🔋 ДБЖ])
// ---------------------------------------------------------------------------

function buildHomeStatusText(env, st, todayStats, monthEvents, nowSec, tz, lang, chatId) {
  const r = escapeTgHtml(st.router || "OpenWrt");
  const ago = st.last_seen > 0 ? formatDuration(nowSec - st.last_seen, lang) : null;
  const s = todayStats.summary;
  const muted = isChatMuted(env, st, chatId);
  const modeHtml = formatHumanMode(st, lang);
  const effQuiet = getEffectiveQuietWindow(env, st, chatId);
  const quietWin = formatQuietDisplay(effQuiet);
  const quietNow = effQuiet ? isQuietTimeForWindow(nowSec, effQuiet, tz) : false;

  let upsEstLine = "";
  if (st.grid === "offline" && !st.ups_offline && st.outage_since > 0) {
    const estHold = computeUpsEstHoldSec(st, monthEvents);
    if (estHold >= 300) {
      const rem = estHold - Math.max(0, nowSec - st.outage_since);
      if (lang === "uk") {
        upsEstLine =
          rem >= 180
            ? `\n🔋 ДБЖ: орієнтовно ще <b>~${formatHumanDuration(rem, lang)}</b> <i>(середня автономність ${formatHumanDuration(estHold, lang)})</i>`
            : `\n🪫 ДБЖ: <b>на межі розряду</b> <i>(зазвичай тримає ~${formatHumanDuration(estHold, lang)})</i>`;
      } else {
        upsEstLine =
          rem >= 180
            ? `\n🔋 UPS est.: <b>~${formatHumanDuration(rem, lang)}</b> left <i>(avg autonomy ${formatHumanDuration(estHold, lang)})</i>`
            : `\n🪫 UPS est.: <b>nearing depletion</b> <i>(typical hold ~${formatHumanDuration(estHold, lang)})</i>`;
      }
    }
  }

  if (lang === "uk") {
    let gridLine = "⚪ Світло (230 В): <b>невідомо</b>";
    if (st.grid === "online") {
      const dur = st.last_change_ts > 0 ? ` · вже <b>${formatHumanDuration(nowSec - st.last_change_ts, lang)}</b>` : "";
      const since = st.last_change_ts > 0 ? ` <i>(з ${getTzParts(st.last_change_ts, tz).hm})</i>` : "";
      gridLine = `🟢 <b>Світло Є</b>${dur}${since}`;
    } else if (st.grid === "offline") {
      const dur = st.outage_since > 0 ? ` · вже <b>${formatHumanDuration(nowSec - st.outage_since, lang)}</b>` : "";
      const since = st.outage_since > 0 ? ` <i>(з ${getTzParts(st.outage_since, tz).hm})</i>` : "";
      gridLine = `🔴 <b>Світла НЕМАЄ</b>${dur}${since}`;
    }
    const linkLine = st.ups_offline
      ? `🟠 Роутер: <b>ОФЛАЙН</b> <i>(немає сигналу ${ago || "—"})</i>`
      : st.last_seen > 0
      ? `🌐 Роутер: онлайн <i>(сигнал ${ago} тому)</i>`
      : `🌐 Роутер: очікування першого сигналу`;
    const modeLine = `🦉 Режим: ${modeHtml}`;
    const muteLine = muted
      ? `\n🔕 Сповіщення для цього чату: <b>вимкнено</b>`
      : quietWin
      ? quietNow
        ? `\n🌙 Тихий режим: <b>активний зараз</b> (<code>${quietWin}</code>)`
        : `\n🌙 Тихі години: <code>${quietWin}</code>`
      : "";
    const todayLine =
      s.tracked_sec > 0
        ? `\n\n📅 Сьогодні: <b>${s.on_pct.toFixed(0)}%</b> зі світлом · <b>${formatHumanDuration(s.on_sec, lang)}</b>` +
          (s.outage_count > 0 ? ` · без світла: ${formatHumanDuration(s.off_sec, lang)}` : "")
        : "";
    return `<b>${r}</b>\n\n${gridLine}${upsEstLine}\n${linkLine}\n${modeLine}${muteLine}${todayLine}`;
  }

  let gridLine = "⚪ Mains power (230V): <b>unknown</b>";
  if (st.grid === "online") {
    const dur = st.last_change_ts > 0 ? ` · for <b>${formatHumanDuration(nowSec - st.last_change_ts, lang)}</b>` : "";
    const since = st.last_change_ts > 0 ? ` <i>(since ${getTzParts(st.last_change_ts, tz).hm})</i>` : "";
    gridLine = `🟢 <b>Power ON</b>${dur}${since}`;
  } else if (st.grid === "offline") {
    const dur = st.outage_since > 0 ? ` · for <b>${formatHumanDuration(nowSec - st.outage_since, lang)}</b>` : "";
    const since = st.outage_since > 0 ? ` <i>(since ${getTzParts(st.outage_since, tz).hm})</i>` : "";
    gridLine = `🔴 <b>Power OFF</b>${dur}${since}`;
  }
  const linkLine = st.ups_offline
    ? `🟠 Router: <b>OFFLINE</b> <i>(no heartbeat ${ago || "—"})</i>`
    : st.last_seen > 0
    ? `🌐 Router: online <i>(heartbeat ${ago} ago)</i>`
    : `🌐 Router: awaiting first heartbeat`;
  const modeLine = `🦉 Mode: ${modeHtml}`;
  const muteLine = muted
    ? `\n🔕 Alerts for this chat: <b>muted</b>`
    : quietWin
    ? quietNow
      ? `\n🌙 Quiet hours: <b>active now</b> (<code>${quietWin}</code>)`
      : `\n🌙 Quiet hours: <code>${quietWin}</code>`
    : "";
  const todayLine =
    s.tracked_sec > 0
      ? `\n\n📅 Today: <b>${s.on_pct.toFixed(0)}%</b> power on · <b>${formatHumanDuration(s.on_sec, lang)}</b>` +
        (s.outage_count > 0 ? ` · off: ${formatHumanDuration(s.off_sec, lang)}` : "")
      : "";
  return `<b>${r}</b>\n\n${gridLine}${upsEstLine}\n${linkLine}\n${modeLine}${muteLine}${todayLine}`;
}

function isRestrictedGroupChat(chatId, allowedUsers) {
  return String(chatId || "").startsWith("-") && Boolean(allowedUsers && allowedUsers.size > 0);
}

async function buildChartButton(env, st, chatId, allowedUsers, nowSec, lang) {
  const uk = lang === "uk";
  if (!isRestrictedGroupChat(chatId, allowedUsers) && st.worker_origin) {
    const tok = await signDashToken(env, nowSec);
    if (tok) {
      return {
        text: uk ? "📈 Інтерактивний графік" : "📈 Interactive Chart",
        url: `${st.worker_origin}/dashboard?exp=${tok.exp}&sig=${tok.sig}`,
      };
    }
  }
  return {
    text: uk ? "📈 Інтерактивний графік" : "📈 Interactive Chart",
    callback_data: "chart",
  };
}

async function buildHomeKeyboard(env, st, chatId, allowedUsers, nowSec, lang) {
  const uk = lang === "uk";
  const chartBtn = await buildChartButton(env, st, chatId, allowedUsers, nowSec, lang);
  const muted = isChatMuted(env, st, chatId);
  const muteLabel = uk
    ? muted ? "🔕 Сповіщ. ✕" : "🔔 Сповіщ. ✓"
    : muted ? "🔕 Alerts ✕" : "🔔 Alerts ✓";
  return {
    inline_keyboard: [
      [
        { text: uk ? "🔄 Оновити" : "🔄 Refresh", callback_data: "home" },
        { text: uk ? "📅 Сьогодні" : "📅 Today", callback_data: "day:0" },
      ],
      [
        { text: uk ? "📊 Тиждень" : "📊 Week", callback_data: "week:0" },
        { text: uk ? "🗓 Місяць" : "🗓 Month", callback_data: "month:cur" },
      ],
      [
        { text: uk ? "📋 Журнал · ДБЖ" : "📋 Log · UPS", callback_data: "log:0" },
        { text: muteLabel, callback_data: "notify:menu" },
      ],
      [chartBtn],
    ],
  };
}

async function buildNavFooter(env, st, chatId, allowedUsers, nowSec, lang) {
  const uk = lang === "uk";
  const chartBtn = await buildChartButton(env, st, chatId, allowedUsers, nowSec, lang);
  return [
    { text: uk ? "🏠 Меню" : "🏠 Menu", callback_data: "home" },
    { text: uk ? "📈 Графік" : "📈 Chart", ...(chartBtn.url ? { url: chartBtn.url } : { callback_data: "chart" }) },
  ];
}

function build24hStrip(dayObj, tz) {
  // 24 wall-clock hour cells grouped as 4 clean 6-hour rows (3+3 blocks), DST-safe
  const covOn = new Array(24).fill(0);
  const covOut = new Array(24).fill(0);
  const covUps = new Array(24).fill(0);
  if (dayObj && dayObj.tracked_sec > 0) {
    for (const seg of dayObj.segments || []) {
      let hc = seg.start_ts;
      let hGuard = 0;
      while (hc < seg.end_ts && hGuard < 30) {
        const hp = getTzParts(hc, tz);
        const nextHour = hc + (3600 - (hp.minute * 60 + hp.second));
        const hEnd = Math.min(seg.end_ts, Math.max(hc + 1, nextHour));
        const d = hEnd - hc;
        if (seg.type === "on") covOn[hp.hour] += d;
        else if (seg.type === "ups_down") covUps[hp.hour] += d;
        else covOut[hp.hour] += d;
        hc = hEnd;
        hGuard++;
      }
    }
  }
  const cells = new Array(24);
  for (let h = 0; h < 24; h++) {
    if (covOn[h] + covOut[h] + covUps[h] === 0) cells[h] = "⬜";
    else if (covUps[h] > 0) cells[h] = "🟧";
    else if (covOut[h] > 0) cells[h] = "🟥";
    else cells[h] = "🟩";
  }
  const rows = [
    `00–06  ${cells.slice(0, 3).join("")} ${cells.slice(3, 6).join("")}`,
    `06–12  ${cells.slice(6, 9).join("")} ${cells.slice(9, 12).join("")}`,
    `12–18  ${cells.slice(12, 15).join("")} ${cells.slice(15, 18).join("")}`,
    `18–24  ${cells.slice(18, 21).join("")} ${cells.slice(21, 24).join("")}`,
  ];
  return `<code>${rows.join("\n")}</code>`;
}

function buildDayTimelineLines(dayObj, todayStr, nowSec, tz, lang) {
  const uk = lang === "uk";
  if (!dayObj || dayObj.tracked_sec <= 0 || !(dayObj.segments || []).length) {
    return [];
  }
  const segs = dayObj.segments;
  const isToday = dayObj.date === todayStr;
  const fmtEnd = (seg) => {
    if (seg.open || (isToday && Math.abs(nowSec - seg.end_ts) <= 90)) {
      return uk ? "зараз" : "now";
    }
    if (seg.end_min >= (dayObj.day_min || 1440) - 0.5) return "24:00";
    return getTzParts(seg.end_ts, tz).hm;
  };
  if (segs.length === 1 && segs[0].type === "on") {
    const s0 = segs[0];
    const dur = Math.max(0, s0.end_ts - s0.start_ts);
    const startHm = getTzParts(s0.start_ts, tz).hm;
    const endTxt = fmtEnd(s0);
    return [
      uk
        ? `🟢 Світло було безперервно (${startHm}–${endTxt} · ${formatHumanDuration(dur, lang)})`
        : `🟢 Continuous power (${startHm}–${endTxt} · ${formatHumanDuration(dur, lang)})`,
    ];
  }
  const visible = segs.slice(0, 16);
  const lines = visible.map((seg) => {
    const ico = seg.type === "on" ? "🟢" : seg.type === "ups_down" ? "🟠" : "🔴";
    const startHm = getTzParts(seg.start_ts, tz).hm;
    const endTxt = fmtEnd(seg);
    const durTxt = formatHumanDuration(seg.end_ts - seg.start_ts, lang);
    const tag = seg.type === "ups_down" ? (uk ? " <i>(ДБЖ)</i>" : " <i>(UPS)</i>") : "";
    return `${ico} <code>${startHm}–${endTxt}</code> · ${durTxt}${tag}`;
  });
  const out = [...lines];
  if (segs.length > visible.length) {
    out.push(`<i>+${segs.length - visible.length} ${uk ? "ще інтервалів" : "more intervals"}</i>`);
  }
  return out;
}

async function renderMenuView(env, st, action, chatId, allowedUsers, nowSec, tz, lang) {
  const uk = lang === "uk";
  const rEsc = escapeTgHtml(st.router || "OpenWrt");
  const todayStr = getTzParts(nowSec, tz).dateStr;
  const currentMonth = todayStr.slice(0, 7);

  if (action === "home") {
    const events = await loadEventsForMonths(env, [currentMonth]);
    const stats = computeRangeStats({ startDateStr: todayStr, endDateStr: todayStr, st, events, nowSec, tz });
    return {
      text: buildHomeStatusText(env, st, stats, events, nowSec, tz, lang, chatId),
      reply_markup: await buildHomeKeyboard(env, st, chatId, allowedUsers, nowSec, lang),
    };
  }

  if (action.startsWith("day:")) {
    let off = parseInt(action.slice(4), 10);
    if (!Number.isFinite(off)) off = 0;
    off = Math.max(-365, Math.min(0, off));
    const targetDate = shiftDateStr(todayStr, off);
    const prevDate = shiftDateStr(targetDate, -1);
    const nextDate = shiftDateStr(targetDate, 1);
    const events = await loadEventsForMonths(env, [targetDate.slice(0, 7)]);
    const stats = computeRangeStats({ startDateStr: targetDate, endDateStr: targetDate, st, events, nowSec, tz });
    const d = stats.days[0];
    const wd = getWeekdayShort(targetDate, lang);
    const header = `<b>📅 ${wd}, ${shortDate(targetDate)}</b> · <i>${rEsc}</i>`;
    let text;
    if (!d || d.tracked_sec <= 0) {
      text = `${header}\n\n${uk ? "Немає даних за цей день." : "No tracked data for this day."}`;
    } else {
      const strip = build24hStrip(d, tz);
      const legend = uk
        ? "<i>🟩 було · 🟥 не було · 🟧 сів ДБЖ · ⬜ н/д</i>"
        : "<i>🟩 on · 🟥 off · 🟧 UPS down · ⬜ n/a</i>";
      const dayOffSec = d.outage_sec + d.ups_down_sec;
      const sumParts = uk
        ? [
            `🟢 Зі світлом: <b>${formatHumanDuration(d.on_sec, lang)}</b> (${d.on_pct.toFixed(0)}%)`,
            dayOffSec > 0 || d.outage_count > 0
              ? `🔴 Без світла: <b>${formatHumanDuration(dayOffSec, lang)}</b> · ${d.outage_count} відкл.`
              : `✨ Відключень не було`,
          ]
        : [
            `🟢 Power ON: <b>${formatHumanDuration(d.on_sec, lang)}</b> (${d.on_pct.toFixed(0)}%)`,
            dayOffSec > 0 || d.outage_count > 0
              ? `🔴 Power OFF: <b>${formatHumanDuration(dayOffSec, lang)}</b> · ${d.outage_count} outage(s)`
              : `✨ No outages`,
          ];
      if (d.ups_down_sec > 0) {
        sumParts.push(
          uk
            ? `🟠 Сів ДБЖ / офлайн: <b>${formatHumanDuration(d.ups_down_sec, lang)}</b>`
            : `🟠 UPS / offline: <b>${formatHumanDuration(d.ups_down_sec, lang)}</b>`
        );
      }
      const timeline = buildDayTimelineLines(d, todayStr, nowSec, tz, lang);
      const tlTitle = uk ? "<b>🕒 Коли було / не було світла:</b>" : "<b>🕒 Power timeline:</b>";
      text = [header, "", ...sumParts, "", strip, legend, ...(timeline.length ? ["", tlTitle, ...timeline] : [])].join("\n");
    }
    const navRow = [];
    if (off > -365) navRow.push({ text: `◀️ ${shortDate(prevDate)}`, callback_data: `day:${Math.max(-365, off - 1)}` });
    navRow.push({ text: "🔄", callback_data: `day:${off}` });
    if (off < 0) navRow.push({ text: `${shortDate(nextDate)} ▶️`, callback_data: `day:${Math.min(0, off + 1)}` });
    return {
      text,
      reply_markup: { inline_keyboard: [navRow, await buildNavFooter(env, st, chatId, allowedUsers, nowSec, lang)] },
    };
  }

  if (action.startsWith("week:")) {
    let off = parseInt(action.slice(5), 10);
    if (!Number.isFinite(off)) off = 0;
    off = Math.max(-52, Math.min(0, off));
    const endDate = shiftDateStr(todayStr, off * 7);
    const startDate = shiftDateStr(endDate, -6);
    const prevEnd = shiftDateStr(startDate, -1);
    const prevStart = shiftDateStr(prevEnd, -6);
    const events = await loadEventsForMonths(env, monthsBetween(prevStart, endDate));
    const curStats = computeRangeStats({ startDateStr: startDate, endDateStr: endDate, st, events, nowSec, tz });
    const prevStats = computeRangeStats({ startDateStr: prevStart, endDateStr: prevEnd, st, events, nowSec, tz });
    const lines = curStats.days.map((d) => {
      const lbl = `${getWeekdayShort(d.date, lang)} ${shortDate(d.date)}`;
      if (d.tracked_sec <= 0) return `⚪ <code>${lbl}</code>  —`;
      const upsTag = d.ups_down_sec > 0 ? " 🔋" : "";
      return `${pctDot(d.on_pct)} <code>${lbl}</code>  <b>${d.on_pct.toFixed(0)}%</b> · ${formatHumanDuration(d.on_sec, lang)}${upsTag}`;
    });
    const s = curStats.summary;
    const ps = prevStats.summary;
    let deltaLine = "";
    if (s.tracked_sec > 0 && ps.tracked_sec > 0) {
      const diff = s.on_pct - ps.on_pct;
      const sign = diff > 0 ? "+" : "";
      deltaLine = uk
        ? `\n<i>Δ до поперед. 7 днів: ${sign}${diff.toFixed(1)}%</i>`
        : `\n<i>Δ vs prior 7d: ${sign}${diff.toFixed(1)}%</i>`;
    }
    const header = `<b>📊 ${shortDate(startDate)}–${shortDate(endDate)}</b> · <i>${rEsc}</i>`;
    const weekOffLine =
      s.off_sec > 0 || s.outage_count > 0
        ? uk
          ? `🔴 Без світла: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} відкл.`
          : `🔴 Power OFF: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} outage(s)`
        : uk
        ? "✨ Відключень не було"
        : "✨ No outages";
    const totalLine =
      s.tracked_sec > 0
        ? uk
          ? `🟢 Зі світлом: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)\n${weekOffLine}${deltaLine}`
          : `🟢 Power ON: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)\n${weekOffLine}${deltaLine}`
        : uk
        ? "Немає даних за цей період."
        : "No tracked data for this period.";
    const text = [header, "", ...lines, "", totalLine].join("\n");
    const navRow = [];
    if (off > -52) navRow.push({ text: "◀️", callback_data: `week:${Math.max(-52, off - 1)}` });
    navRow.push({ text: "🔄", callback_data: `week:${off}` });
    if (off < 0) navRow.push({ text: "▶️", callback_data: `week:${Math.min(0, off + 1)}` });
    return {
      text,
      reply_markup: { inline_keyboard: [navRow, await buildNavFooter(env, st, chatId, allowedUsers, nowSec, lang)] },
    };
  }

  if (action.startsWith("month:")) {
    const arg = action.slice(6);
    const minMonth = shiftMonthStr(currentMonth, -13);
    let ym = arg === "cur" || !MONTH_RE.test(arg) ? currentMonth : arg;
    if (ym > currentMonth) ym = currentMonth;
    if (ym < minMonth) ym = minMonth;
    const [y, m] = ym.split("-").map(Number);
    const startDate = `${ym}-01`;
    const lastDay = `${ym}-${pad2(daysInMonth(y, m))}`;
    const endDate = lastDay > todayStr ? todayStr : lastDay;
    const events = await loadEventsForMonths(env, [ym]);
    const stats = computeRangeStats({ startDateStr: startDate, endDateStr: endDate, st, events, nowSec, tz });
    const trackedDays = stats.days.filter((d) => d.tracked_sec > 0);
    const s = stats.summary;
    const header = `<b>🗓 ${formatMonthTitle(ym, lang)}</b> · <i>${rEsc}</i>`;
    const navRow = [];
    if (ym > minMonth) navRow.push({ text: "◀️", callback_data: `month:${shiftMonthStr(ym, -1)}` });
    navRow.push({ text: "🔄", callback_data: `month:${ym}` });
    if (ym < currentMonth) navRow.push({ text: "▶️", callback_data: `month:${shiftMonthStr(ym, 1)}` });
    if (!trackedDays.length) {
      return {
        text: `${header}\n\n${uk ? "Немає даних за цей місяць." : "No tracked data for this month."}`,
        reply_markup: { inline_keyboard: [navRow, await buildNavFooter(env, st, chatId, allowedUsers, nowSec, lang)] },
      };
    }
    const best = trackedDays.reduce((a, b) => (b.on_pct > a.on_pct ? b : a));
    const worst = trackedDays.reduce((a, b) => (b.on_pct < a.on_pct ? b : a));
    const weekLines = [];
    for (let i = 0; i < stats.days.length; i += 7) {
      const chunk = stats.days.slice(i, i + 7);
      const wt = chunk.reduce((acc, d) => acc + d.tracked_sec, 0);
      const wo = chunk.reduce((acc, d) => acc + d.on_sec, 0);
      const wp = wt > 0 ? (wo / wt) * 100 : 0;
      const d0 = chunk[0].date;
      const d1 = chunk[chunk.length - 1].date;
      const lbl = `${d0.slice(8, 10)}–${d1.slice(8, 10)}.${d0.slice(5, 7)}`;
      weekLines.push(
        wt > 0
          ? `${pctDot(wp)} <code>${lbl}</code>  <b>${wp.toFixed(0)}%</b> · ${formatHumanDuration(wo, lang)}`
          : `⚪ <code>${lbl}</code>  —`
      );
    }
    const monthOffLine =
      s.off_sec > 0 || s.outage_count > 0
        ? uk
          ? `🔴 Без світла: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} відкл.`
          : `🔴 Power OFF: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} outage(s)`
        : uk
        ? "✨ Відключень не було"
        : "✨ No outages";
    const sumLines = uk
      ? [
          `🟢 Зі світлом: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)`,
          monthOffLine,
          `🏆 Найкращий: <b>${shortDate(best.date)}</b> (${best.on_pct.toFixed(0)}%) · Найгірший: <b>${shortDate(worst.date)}</b> (${worst.on_pct.toFixed(0)}%)`,
        ]
      : [
          `🟢 Power ON: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)`,
          monthOffLine,
          `🏆 Best: <b>${shortDate(best.date)}</b> (${best.on_pct.toFixed(0)}%) · Worst: <b>${shortDate(worst.date)}</b> (${worst.on_pct.toFixed(0)}%)`,
        ];
    const text = [header, "", ...sumLines, "", ...weekLines].join("\n");
    return {
      text,
      reply_markup: { inline_keyboard: [navRow, await buildNavFooter(env, st, chatId, allowedUsers, nowSec, lang)] },
    };
  }

  if (action.startsWith("log:")) {
    let page = parseInt(action.slice(4), 10);
    if (!Number.isFinite(page) || page < 0) page = 0;
    page = Math.min(50, page);
    const startDate = shiftDateStr(todayStr, -29);
    const events = await loadEventsForMonths(env, monthsBetween(startDate, todayStr));
    const stats = computeRangeStats({ startDateStr: startDate, endDateStr: todayStr, st, events, nowSec, tz });
    const u = stats.ups_stats;
    const totalPages = Math.max(1, Math.ceil(stats.logical_outages.length / LOG_PAGE_SIZE));
    if (page >= totalPages) page = totalPages - 1;
    const slice = stats.logical_outages.slice(page * LOG_PAGE_SIZE, (page + 1) * LOG_PAGE_SIZE);

    const holdLine =
      u.avg_hold_sec > 0
        ? uk
          ? `\n• Тримає в середньому: <b>${formatHumanDuration(u.avg_hold_sec, lang)}</b> (макс. ${formatHumanDuration(u.max_hold_sec, lang)})`
          : `\n• Average hold: <b>${formatHumanDuration(u.avg_hold_sec, lang)}</b> (max ${formatHumanDuration(u.max_hold_sec, lang)})`
        : "";
    const upsBlock = uk
      ? u.depletions > 0
        ? `<b>🔋 Автономність ДБЖ (30 дн)</b>\n• <b>${u.depletions} ${deplWord(u.depletions, lang)}</b> · офлайн разом: <b>${formatHumanDuration(u.total_ups_down_sec, lang)}</b>${holdLine}`
        : `<b>🔋 Автономність ДБЖ (30 дн)</b>\n• Розрядів не зафіксовано (офлайн: ${formatHumanDuration(u.total_ups_down_sec, lang)})`
      : u.depletions > 0
      ? `<b>🔋 UPS Autonomy (30d)</b>\n• <b>${u.depletions} ${deplWord(u.depletions, lang)}</b> · total offline: <b>${formatHumanDuration(u.total_ups_down_sec, lang)}</b>${holdLine}`
      : `<b>🔋 UPS Autonomy (30d)</b>\n• 0 depletions recorded (offline: ${formatHumanDuration(u.total_ups_down_sec, lang)})`;

    const logHeader = uk
      ? `<b>📋 Останні відключення (${page + 1}/${totalPages}):</b>`
      : `<b>📋 Recent outages (${page + 1}/${totalPages}):</b>`;
    const logLines = slice.length
      ? slice.map((o) => {
          const isWanOnly = !o.ups_depleted && o.ups_down_sec > 0;
          const ico = o.ups_depleted || isWanOnly ? "🟠" : "🔴";
          const endTxt = o.open ? (uk ? "зараз" : "now") : o.end_hm;
          const base = `${ico} <b>${shortDate(o.start_date)}</b>  <code>${o.start_hm}→${endTxt}</code> · <b>${formatHumanDuration(o.duration_sec, lang)}</b>`;
          if (o.ups_depleted && o.hold_sec > 0) {
            return `${base}\n   └ <i>${uk ? "ДБЖ тримав" : "UPS held"} ${formatHumanDuration(o.hold_sec, lang)}</i>`;
          }
          if (o.ups_depleted) {
            return `${base}\n   └ <i>${uk ? "Сів ДБЖ" : "UPS depleted"}</i>`;
          }
          if (isWanOnly) {
            return `${base}\n   └ <i>${uk ? "Офлайн / WAN" : "WAN / Offline"}</i>`;
          }
          return base;
        })
      : [uk ? "Відключень за останні 30 днів не було." : "No outages recorded in the last 30 days."];

    const text = [upsBlock, "", logHeader, ...logLines].join("\n");
    const navRow = [];
    if (page > 0) navRow.push({ text: uk ? "◀️ Новіші" : "◀️ Newer", callback_data: `log:${page - 1}` });
    navRow.push({ text: "🔄", callback_data: `log:${page}` });
    if (page < totalPages - 1) navRow.push({ text: uk ? "Старіші ▶️" : "Older ▶️", callback_data: `log:${page + 1}` });
    return {
      text,
      reply_markup: { inline_keyboard: [navRow, await buildNavFooter(env, st, chatId, allowedUsers, nowSec, lang)] },
    };
  }

  if (action === "chart") {
    // Defense-in-depth: never emit a signed dashboard URL into a restricted group chat
    if (isRestrictedGroupChat(chatId, allowedUsers)) {
      return {
        text: uk
          ? "🔒 Для безпеки в групі з обмеженим доступом посилання на графік надсилається лише в особисті повідомлення. Напишіть боту /start і натисніть кнопку знову."
          : "🔒 For privacy in a restricted group, dashboard links are only sent via direct message. Open a direct chat with the bot (/start) and try again.",
        reply_markup: { inline_keyboard: [[{ text: uk ? "🏠 Меню" : "🏠 Menu", callback_data: "home" }]] },
      };
    }
    const tok = await signDashToken(env, nowSec);
    if (!tok || !st.worker_origin) {
      return {
        text: uk
          ? "Графік тимчасово недоступний (перевірте секрети <code>TG_WEBHOOK_SECRET</code> та <code>ROUTER_SECRET</code> &gt;= 16 символів і надішліть хоча б один heartbeat із роутера)."
          : "Dashboard is unavailable right now (ensure <code>TG_WEBHOOK_SECRET</code> and <code>ROUTER_SECRET</code> are &gt;= 16 chars and at least one heartbeat has been received).",
        reply_markup: { inline_keyboard: [[{ text: uk ? "🏠 Меню" : "🏠 Menu", callback_data: "home" }]] },
      };
    }
    const dashUrl = `${st.worker_origin}/dashboard?exp=${tok.exp}&sig=${tok.sig}`;
    const validFor = formatDuration(tok.ttl, lang);
    const text = uk
      ? `<b>📈 Інтерактивний графік</b> · <i>${rEsc}</i>\nТимчасове приватне посилання діє <b>${validFor}</b>.\n<i>Не пересилайте його стороннім.</i>`
      : `<b>📈 Interactive Chart</b> · <i>${rEsc}</i>\nThis private temporary link expires in <b>${validFor}</b>.\n<i>Do not share it publicly.</i>`;
    return {
      text,
      reply_markup: {
        inline_keyboard: [
          [{ text: uk ? "🌐 Відкрити графік" : "🌐 Open Dashboard", url: dashUrl }],
          [{ text: uk ? "🏠 Меню" : "🏠 Menu", callback_data: "home" }],
        ],
      },
    };
  }

  if (action === "notify:menu") {
    const muted = isChatMuted(env, st, chatId);
    const effWin = getEffectiveQuietWindow(env, st, chatId);
    const effDisp = formatQuietDisplay(effWin);
    const quietNow = effWin ? isQuietTimeForWindow(nowSec, effWin, tz) : false;
    const rp = getEffectiveReportPrefs(env, st, chatId);
    const repParts = [];
    if (rp.d) repParts.push(uk ? "День" : "Daily");
    if (rp.w) repParts.push(uk ? "Тиждень" : "Weekly");
    if (rp.m) repParts.push(uk ? "Місяць" : "Monthly");
    const repSummary = repParts.length ? repParts.join(", ") : uk ? "вимкнено" : "off";
    const mark = (presetVal) => (effWin === presetVal ? "✓ " : "");
    const toggleBtn = {
      text: uk
        ? muted ? "🔔 Увімкнути сповіщення" : "🔕 Вимкнути сповіщення"
        : muted ? "🔔 Enable alerts" : "🔕 Mute alerts",
      callback_data: "notify:toggle",
    };
    const text = uk
      ? [
          `<b>🔔 Налаштування сповіщень</b> · <i>${rEsc}</i>`,
          "",
          `• Сповіщення: <b>${muted ? "вимкнено" : "увімкнено"}</b>`,
          `• Автозвіти: <b>${repSummary}</b>`,
          `• Тихі години (без звуку): <b>${effDisp || "вимкнено"}</b>${quietNow && !muted ? " <i>(активні зараз)</i>" : ""}`,
          "",
          `<i>Власний інтервал тиші:</i> <code>/quiet 22:30-06:30</code> <i>або</i> <code>/quiet off</code>`,
        ].join("\n")
      : [
          `<b>🔔 Notification settings</b> · <i>${rEsc}</i>`,
          "",
          `• Push alerts: <b>${muted ? "muted" : "enabled"}</b>`,
          `• Auto-reports: <b>${repSummary}</b>`,
          `• Quiet hours (silent): <b>${effDisp || "off"}</b>${quietNow && !muted ? " <i>(active now)</i>" : ""}`,
          "",
          `<i>Custom quiet window:</i> <code>/quiet 22:30-06:30</code> <i>or</i> <code>/quiet off</code>`,
        ].join("\n");
    return {
      text,
      reply_markup: {
        inline_keyboard: [
          [toggleBtn],
          [
            { text: `${rp.d ? "✅" : "❌"} ${uk ? "День" : "Daily"}`, callback_data: "rep:d" },
            { text: `${rp.w ? "✅" : "❌"} ${uk ? "Тиждень" : "Weekly"}`, callback_data: "rep:w" },
            { text: `${rp.m ? "✅" : "❌"} ${uk ? "Місяць" : "Monthly"}`, callback_data: "rep:m" },
          ],
          [
            { text: `${mark("22:00-07:00")}🌙 22:00–07:00`, callback_data: "quiet:22-07" },
            { text: `${mark("23:00-07:00")}🌙 23:00–07:00`, callback_data: "quiet:23-07" },
          ],
          [
            { text: `${mark("00:00-08:00")}🌙 00:00–08:00`, callback_data: "quiet:00-08" },
            { text: `${mark("")}${uk ? "🔊 Без тиші" : "🔊 No quiet"}`, callback_data: "quiet:off" },
          ],
          [{ text: uk ? "🏠 Меню" : "🏠 Menu", callback_data: "home" }],
        ],
      },
    };
  }

  return renderMenuView(env, st, "home", chatId, allowedUsers, nowSec, tz, lang);
}

// ---------------------------------------------------------------------------
// Scheduled Reports (Daily / Weekly / Monthly)
// ---------------------------------------------------------------------------

async function collectScheduledReports(env, st, nowSec, tz, lang) {
  if (!st.first_seen || st.first_seen <= 0 || !hasUnmutedTargets(env, st.muted_chats)) return [];
  const uk = lang === "uk";
  const p = getTzParts(nowSec, tz);
  const reports = [];

  const rEsc = escapeTgHtml(st.router || "OpenWrt");

  // 1. Daily report (~23:55-23:59 local time)
  const dailyTargets = getReportTargetIds(env, st, "d");
  if (dailyTargets.length > 0 && p.hour === 23 && p.minute >= 55 && st.last_daily_report !== p.dateStr) {
    const events = await loadEventsForMonths(env, [p.monthStr]);
    const stats = computeRangeStats({ startDateStr: p.dateStr, endDateStr: p.dateStr, st, events, nowSec, tz });
    const d = stats.days[0];
    if (d && d.tracked_sec > 0) {
      const wd = getWeekdayShort(p.dateStr, lang);
      const legend = uk ? "<i>🟩 було · 🟥 не було · 🟧 сів ДБЖ · ⬜ н/д</i>" : "<i>🟩 on · 🟥 off · 🟧 UPS down · ⬜ n/a</i>";
      const offSec = d.outage_sec + d.ups_down_sec;
      const offLine =
        offSec > 0 || d.outage_count > 0
          ? uk
            ? `🔴 Без світла: <b>${formatHumanDuration(offSec, lang)}</b> · ${d.outage_count} відкл.`
            : `🔴 Power OFF: <b>${formatHumanDuration(offSec, lang)}</b> · ${d.outage_count} outage(s)`
          : uk
          ? "✨ Відключень не було"
          : "✨ No outages";
      const text = uk
        ? `<b>🌙 Підсумок дня · ${wd}, ${shortDate(p.dateStr)}</b> · <i>${rEsc}</i>\n\n🟢 Зі світлом: <b>${formatHumanDuration(d.on_sec, lang)}</b> (${d.on_pct.toFixed(0)}%)\n${offLine}\n\n${build24hStrip(d, tz)}\n${legend}`
        : `<b>🌙 Daily summary · ${wd}, ${shortDate(p.dateStr)}</b> · <i>${rEsc}</i>\n\n🟢 Power ON: <b>${formatHumanDuration(d.on_sec, lang)}</b> (${d.on_pct.toFixed(0)}%)\n${offLine}\n\n${build24hStrip(d, tz)}\n${legend}`;
      st.last_daily_report = p.dateStr;
      reports.push({ text, targetIds: dailyTargets });
    }
  }

  // 2. Weekly report (Monday 09:00-09:14 local time, completed Mon-Sun week)
  const weeklyTargets = getReportTargetIds(env, st, "w");
  if (
    weeklyTargets.length > 0 &&
    p.weekday === 1 &&
    p.hour === 9 &&
    p.minute < 15 &&
    st.last_weekly_report !== p.dateStr
  ) {
    const endDate = shiftDateStr(p.dateStr, -1);
    const startDate = shiftDateStr(endDate, -6);
    const prevEnd = shiftDateStr(startDate, -1);
    const prevStart = shiftDateStr(prevEnd, -6);
    const events = await loadEventsForMonths(env, monthsBetween(prevStart, endDate));
    const cur = computeRangeStats({ startDateStr: startDate, endDateStr: endDate, st, events, nowSec, tz });
    const prev = computeRangeStats({ startDateStr: prevStart, endDateStr: prevEnd, st, events, nowSec, tz });
    if (cur.summary.tracked_sec > 0) {
      const s = cur.summary;
      const lines = cur.days.map((d) => {
        const lbl = `${getWeekdayShort(d.date, lang)} ${shortDate(d.date)}`;
        if (d.tracked_sec <= 0) return `⚪ <code>${lbl}</code>  —`;
        const upsTag = d.ups_down_sec > 0 ? " 🔋" : "";
        return `${pctDot(d.on_pct)} <code>${lbl}</code>  <b>${d.on_pct.toFixed(0)}%</b> · ${formatHumanDuration(d.on_sec, lang)}${upsTag}`;
      });
      let deltaTxt = "";
      if (prev.summary.tracked_sec > 0) {
        const diff = s.on_pct - prev.summary.on_pct;
        deltaTxt = uk
          ? `\n<i>Δ до поперед. тижня: ${diff > 0 ? "+" : ""}${diff.toFixed(1)}%</i>`
          : `\n<i>Δ vs prior week: ${diff > 0 ? "+" : ""}${diff.toFixed(1)}%</i>`;
      }
      const offLine =
        s.off_sec > 0 || s.outage_count > 0
          ? uk
            ? `🔴 Без світла: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} відкл.`
            : `🔴 Power OFF: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} outage(s)`
          : uk
          ? "✨ Відключень не було"
          : "✨ No outages";
      const text = uk
        ? `<b>📊 Тижневий звіт · ${shortDate(startDate)}–${shortDate(endDate)}</b> · <i>${rEsc}</i>\n\n${lines.join("\n")}\n\n🟢 Зі світлом: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)\n${offLine}${deltaTxt}`
        : `<b>📊 Weekly report · ${shortDate(startDate)}–${shortDate(endDate)}</b> · <i>${rEsc}</i>\n\n${lines.join("\n")}\n\n🟢 Power ON: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)\n${offLine}${deltaTxt}`;
      st.last_weekly_report = p.dateStr;
      reports.push({ text, targetIds: weeklyTargets });
    }
  }

  // 3. Monthly report (1st of month 09:05-09:19 local time, completed previous month)
  const monthlyTargets = getReportTargetIds(env, st, "m");
  if (
    monthlyTargets.length > 0 &&
    p.day === 1 &&
    p.hour === 9 &&
    p.minute >= 5 &&
    p.minute < 20
  ) {
    const prevYm = shiftMonthStr(p.monthStr, -1);
    if (st.last_monthly_report !== prevYm) {
      const [py, pm] = prevYm.split("-").map(Number);
      const startDate = `${prevYm}-01`;
      const endDate = `${prevYm}-${pad2(daysInMonth(py, pm))}`;
      const events = await loadEventsForMonths(env, [prevYm]);
      const stats = computeRangeStats({ startDateStr: startDate, endDateStr: endDate, st, events, nowSec, tz });
      if (stats.summary.tracked_sec > 0) {
        const s = stats.summary;
        const u = stats.ups_stats;
        const offLine =
          s.off_sec > 0 || s.outage_count > 0
            ? uk
              ? `🔴 Без світла: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} відкл.`
              : `🔴 Power OFF: <b>${formatHumanDuration(s.off_sec, lang)}</b> · ${s.outage_count} outage(s)`
            : uk
            ? "✨ Відключень не було"
            : "✨ No outages";
        const text = uk
          ? `<b>🗓 Місячний звіт · ${formatMonthTitle(prevYm, lang)}</b> · <i>${rEsc}</i>\n\n🟢 Зі світлом: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)\n${offLine}\n🔋 Розрядів ДБЖ: <b>${u.depletions}</b>`
          : `<b>🗓 Monthly report · ${formatMonthTitle(prevYm, lang)}</b> · <i>${rEsc}</i>\n\n🟢 Power ON: <b>${formatHumanDuration(s.on_sec, lang)}</b> (${s.on_pct.toFixed(1)}%)\n${offLine}\n🔋 UPS depletions: <b>${u.depletions}</b>`;
        st.last_monthly_report = prevYm;
        reports.push({ text, targetIds: monthlyTargets });
      }
    }
  }

  return reports;
}

// ---------------------------------------------------------------------------
// HTTP Route Handlers
// ---------------------------------------------------------------------------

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
  const tz = getValidTimeZone(env);
  const nowSec = Math.floor(Date.now() / 1000);
  const st = await loadState(env);
  captureWorkerOrigin(st, request);

  const router = cleanText(params.get("router") || st.router || "OpenWrt", 40) || "OpenWrt";
  const profile = cleanText(params.get("profile") || st.profile || "unknown", 20);
  const rawDurSec = Math.max(0, parseInt(params.get("duration_sec") || "0", 10) || 0);
  const durSec = Math.min(rawDurSec, 14 * 86400);
  const rawEvTs = Math.max(0, parseInt(params.get("ts") || "0", 10) || 0);
  const validEvTs = rawEvTs >= MIN_VALID_EPOCH && rawEvTs <= nowSec + 120 ? rawEvTs : 0;

  // Self-heal any future-latched last_event_ts caused by a past router NTP clock jump
  if (st.last_event_ts > nowSec + 120) {
    st.last_event_ts = 0;
  }

  // Drop stale out-of-order outage/recovery retries arriving after a newer router event
  if (
    (reason === "outage" || reason === "recovery") &&
    validEvTs > 0 &&
    st.last_event_ts >= MIN_VALID_EPOCH &&
    validEvTs < st.last_event_ts
  ) {
    return new Response("OK", { status: 200 });
  }

  if (!st.first_seen) st.first_seen = nowSec;
  st.router = router;
  st.profile = profile;
  st.last_seen = nowSec;

  // If router was marked offline by dead-man's switch, close ups_down segment first
  let hadUpsOffline = false;
  let upsDownStart = 0;
  const updatedByMonth = Object.create(null);
  if (st.ups_offline) {
    hadUpsOffline = true;
    upsDownStart = st.open_interval && st.open_interval.type === "ups_down" ? st.open_interval.start : st.ups_down_since;
    const hold = st.open_interval && st.open_interval.hold_sec ? st.open_interval.hold_sec : 0;
    const prevDep = Boolean(st.open_interval && st.open_interval.type === "ups_down" && st.open_interval.dep);
    if (upsDownStart > 0 && nowSec > upsDownStart) {
      Object.assign(updatedByMonth, await appendIntervalToHistory(env, tz, "ups_down", upsDownStart, nowSec, hold, prevDep));
    }
    st.ups_offline = false;
    st.ups_down_since = 0;
    st.open_interval = null;
  }

  let msg = "";
  const rEsc = escapeTgHtml(router);
  const pEsc = escapeTgHtml(profile);
  if (reason === "outage" && ev === "on") {
    const prevGrid = st.grid;
    const duplicate = !hadUpsOffline && st.last_alert_grid === "offline";
    const prevOnlineSec = prevGrid === "online" && st.last_change_ts > 0 ? Math.max(0, nowSec - st.last_change_ts) : 0;
    const startTs = validEvTs > 0 ? Math.min(validEvTs, nowSec) : nowSec;
    st.awaiting_post_boot_grid = false;
    st.grid = "offline";
    st.last_alert_grid = "offline";
    st.state = "OWL_STAGE1";
    if (!st.outage_since) st.outage_since = startTs;
    if (!st.open_interval || st.open_interval.type !== "outage") {
      // Never reuse prior st.outage_since after closing ups_down or an already-offline segment (prevents overlapping/wiping ups_down in KV)
      const segStart = hadUpsOffline || prevGrid === "offline" ? nowSec : st.outage_since;
      st.open_interval = { type: "outage", start: segStart, hold_sec: 0 };
    }
    if (!duplicate && !hadUpsOffline) st.last_change_ts = startTs;
    if (validEvTs > 0) st.last_event_ts = validEvTs;
    if (hadUpsOffline) {
      const downDurSec = upsDownStart > 0 && nowSec > upsDownStart ? nowSec - upsDownStart : 0;
      const downTxt = downDurSec > 0 ? formatHumanDuration(downDurSec, lang) : "";
      msg =
        lang === "uk"
          ? `🟠 <b>${rEsc}: Роутер знову онлайн (живлення від ДБЖ)</b>\nСвітла (230 В) ще немає.${downTxt ? `\nНе було зв'язку: <b>${downTxt}</b>` : ""}`
          : `🟠 <b>${rEsc}: Router back online (running on UPS)</b>\nMains power (230V) is still OFF.${downTxt ? `\nOffline duration: <b>${downTxt}</b>` : ""}`;
    } else if (!duplicate) {
      const upTxt = prevOnlineSec >= 60 ? formatHumanDuration(prevOnlineSec, lang) : "";
      msg =
        lang === "uk"
          ? `🔴 <b>${rEsc}: Світло зникло (230 В)</b>\nРежим економії: <code>${pEsc}</code>${upTxt ? `\nСвітло було: <b>${upTxt}</b>` : ""}`
          : `🔴 <b>${rEsc}: Mains power lost (230V)</b>\nLow-power mode: <code>${pEsc}</code>${upTxt ? `\nPower was on: <b>${upTxt}</b>` : ""}`;
    }
  } else if (reason === "recovery" && ev === "off") {
    const duplicate = st.last_alert_grid === "online";
    const endTs = nowSec;
    st.awaiting_post_boot_grid = false;
    if (st.open_interval && st.open_interval.start > 0 && endTs > st.open_interval.start) {
      Object.assign(
        updatedByMonth,
        await appendIntervalToHistory(
          env,
          tz,
          st.open_interval.type,
          st.open_interval.start,
          endTs,
          st.open_interval.hold_sec || 0,
          Boolean(st.open_interval.dep)
        )
      );
    } else if (!hadUpsOffline && durSec > 0 && endTs - durSec >= MIN_VALID_EPOCH) {
      Object.assign(updatedByMonth, await appendIntervalToHistory(env, tz, "outage", endTs - durSec, endTs, 0));
    }
    const calcDur = durSec > 0 ? durSec : st.outage_since > 0 ? endTs - st.outage_since : 0;
    const durTxt = calcDur > 0 ? formatHumanDuration(calcDur, lang) : "";
    st.grid = "online";
    st.last_alert_grid = "online";
    st.state = "NORMAL";
    st.outage_since = 0;
    st.open_interval = null;
    if (!duplicate) st.last_change_ts = endTs;
    if (validEvTs > 0) st.last_event_ts = validEvTs;

    if (!duplicate) {
      const todayStr = getTzParts(endTs, tz).dateStr;
      const curYm = todayStr.slice(0, 7);
      const events = updatedByMonth[curYm] || (await loadEventsForMonths(env, [curYm]));
      const todayStats = computeRangeStats({ startDateStr: todayStr, endDateStr: todayStr, st, events, nowSec: endTs, tz });
      const ts = todayStats.summary;
      const todayLine =
        ts.tracked_sec >= 60
          ? lang === "uk"
            ? `\nЗа сьогодні зі світлом: <b>${formatHumanDuration(ts.on_sec, lang)}</b> (${ts.on_pct.toFixed(0)}%)`
            : `\nPower on today: <b>${formatHumanDuration(ts.on_sec, lang)}</b> (${ts.on_pct.toFixed(0)}%)`
          : "";
      msg =
        lang === "uk"
          ? `🟢 <b>${rEsc}: Світло повернулося (230 В)</b>${durTxt ? `\nНе було світла: <b>${durTxt}</b>` : ""}${todayLine}`
          : `🟢 <b>${rEsc}: Mains power restored (230V)</b>${durTxt ? `\nOutage duration: <b>${durTxt}</b>` : ""}${todayLine}`;
    }
  } else if (reason === "manual") {
    st.state = ev === "on" ? "OWL_STAGE1" : "NORMAL";
    st.override = ev === "on" ? "FORCE_OWL" : "FORCE_NORMAL";
    msg =
      lang === "uk"
        ? ev === "on"
          ? `🔘 <b>${rEsc}</b>: увімкнено ручний режим економії (<code>${pEsc}</code>).`
          : `🔘 <b>${rEsc}</b>: ручний режим економії вимкнено.`
        : ev === "on"
        ? `🔘 <b>${rEsc}</b>: manual low-power mode enabled (<code>${pEsc}</code>).`
        : `🔘 <b>${rEsc}</b>: manual low-power mode disabled.`;
  } else if (reason === "test") {
    msg =
      lang === "uk"
        ? `🧪 <b>${rEsc}</b>: тестове сповіщення openwrt-owl через Cloudflare Worker (<code>${pEsc}</code>).`
        : `🧪 <b>${rEsc}</b>: openwrt-owl test alert via Cloudflare Worker (<code>${pEsc}</code>).`;
  }

  await saveState(env, st);
  if (msg) {
    const mutedChats = reason !== "test" ? st.muted_chats : null;
    if (hasUnmutedTargets(env, mutedChats)) {
      const replyMarkup = await buildBroadcastMarkup(env, st, nowSec, lang);
      await broadcastAlerts(env, msg, {
        useQuiet: reason !== "test",
        st,
        nowSec,
        tz,
        replyMarkup,
        mutedChats,
      });
    }
  }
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
  const tz = getValidTimeZone(env);
  const nowSec = Math.floor(Date.now() / 1000);
  const st = await loadState(env);
  captureWorkerOrigin(st, request);

  if (!st.first_seen) st.first_seen = nowSec;
  const wasDown = Boolean(st.ups_offline);
  const prevGrid = st.grid;
  const prevOutageSince = st.outage_since || 0;
  const downSince = st.open_interval && st.open_interval.type === "ups_down" ? st.open_interval.start : st.ups_down_since;
  const prevHold = st.open_interval && st.open_interval.hold_sec ? st.open_interval.hold_sec : 0;
  const prevDep = Boolean(st.open_interval && st.open_interval.type === "ups_down" && st.open_interval.dep);

  if (wasDown) {
    if (downSince > 0 && nowSec > downSince) {
      await appendIntervalToHistory(env, tz, "ups_down", downSince, nowSec, prevHold, prevDep);
    }
    st.open_interval = null;
  }

  const grid = params.get("grid");
  const hadPendingPostBoot = Boolean(st.awaiting_post_boot_grid);
  if (grid === "online" || grid === "offline") {
    st.awaiting_post_boot_grid = false;
    if (grid === "offline") {
      if (st.grid !== "offline" && !st.outage_since) st.outage_since = nowSec;
      if (!st.open_interval || st.open_interval.type !== "outage") {
        // After ups_down closes, start the new outage segment at nowSec (keep st.outage_since only for total blackout duration)
        const segStart = wasDown || hadPendingPostBoot || st.grid === "offline" ? nowSec : st.outage_since || nowSec;
        st.open_interval = { type: "outage", start: segStart, hold_sec: 0 };
        if (st.grid !== "offline") st.last_change_ts = nowSec;
      }
      if (wasDown) st.last_alert_grid = "offline";
    } else if (grid === "online") {
      // Self-heal missed /event recovery transition (e.g. cold reboot after UPS depletion)
      if (st.open_interval && st.open_interval.start > 0 && nowSec > st.open_interval.start) {
        await appendIntervalToHistory(
          env,
          tz,
          st.open_interval.type,
          st.open_interval.start,
          nowSec,
          st.open_interval.hold_sec || 0,
          Boolean(st.open_interval.dep)
        );
      }
      if (st.grid !== "online") st.last_change_ts = nowSec;
      if (wasDown || hadPendingPostBoot || st.grid !== "online" || st.last_alert_grid === "offline") {
        st.last_alert_grid = "online";
      }
      st.outage_since = 0;
      st.open_interval = null;
    }
    st.grid = grid;
  } else if (wasDown) {
    // Boot heartbeat fired before owld completed its first canary probe: wait for next confirmed grid reading
    st.awaiting_post_boot_grid = true;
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

  if ((wasDown || (hadPendingPostBoot && (grid === "online" || grid === "offline"))) && hasUnmutedTargets(env, st.muted_chats)) {
    const downDurSec = wasDown && downSince > 0 && nowSec > downSince ? nowSec - downSince : 0;
    const durTxt = downDurSec > 0 ? formatHumanDuration(downDurSec, lang) : "";
    const rEsc = escapeTgHtml(st.router || "OpenWrt");
    const hadGridOutage = prevGrid === "offline" || prevOutageSince > 0 || prevHold > 0 || prevDep;
    const totalOutageSec = hadGridOutage
      ? prevOutageSince > 0 && nowSec > prevOutageSince
        ? nowSec - prevOutageSince
        : downDurSec + prevHold
      : 0;
    const totalTxt = totalOutageSec > downDurSec + 60 ? formatHumanDuration(totalOutageSec, lang) : "";
    let msg;
    if (grid === "online" && hadGridOutage) {
      msg =
        lang === "uk"
          ? `🟢 <b>${rEsc}: Роутер онлайн — світло (230 В) повернулося!</b>${durTxt ? `\nНе було зв'язку: <b>${durTxt}</b>` : ""}${totalTxt ? `\nЗагалом без світла: <b>${totalTxt}</b>` : ""}`
          : `🟢 <b>${rEsc}: Router online — mains power (230V) is back!</b>${durTxt ? `\nOffline duration: <b>${durTxt}</b>` : ""}${totalTxt ? `\nTotal power outage: <b>${totalTxt}</b>` : ""}`;
    } else if (grid === "online") {
      msg =
        lang === "uk"
          ? `🌐 <b>${rEsc}: Роутер знову онлайн</b> (зв'язок відновлено, світло 230 В є).${durTxt ? `\nНе було зв'язку: <b>${durTxt}</b>` : ""}`
          : `🌐 <b>${rEsc}: Router back online</b> (WAN restored, mains 230V is ON).${durTxt ? `\nOffline duration: <b>${durTxt}</b>` : ""}`;
    } else if (grid === "offline") {
      msg =
        lang === "uk"
          ? `🟠 <b>${rEsc}: Роутер знову онлайн (живлення від ДБЖ)</b>\nСвітла (230 В) ще немає.${durTxt ? `\nНе було зв'язку: <b>${durTxt}</b>` : ""}`
          : `🟠 <b>${rEsc}: Router back online (running on UPS)</b>\nMains power (230V) is still OFF.${durTxt ? `\nOffline duration: <b>${durTxt}</b>` : ""}`;
    } else {
      msg =
        lang === "uk"
          ? `🌐 <b>${rEsc}: Роутер знову онлайн</b> (зв'язок/ДБЖ відновлено; стан 230 В уточнюється).${durTxt ? `\nНе було зв'язку: <b>${durTxt}</b>` : ""}`
          : `🌐 <b>${rEsc}: Router back online</b> (WAN/UPS restored; checking 230V mains status).${durTxt ? `\nOffline duration: <b>${durTxt}</b>` : ""}`;
    }
    await broadcastAlerts(env, msg, {
      useQuiet: true,
      st,
      nowSec,
      tz,
      replyMarkup: await buildBroadcastMarkup(env, st, nowSec, lang),
      mutedChats: st.muted_chats,
    });
  }

  return new Response("OK", { status: 200 });
}

function isAuthorizedTelegram(env, chatId, fromUser) {
  if (fromUser && fromUser.is_bot) return { ok: false, allowedUsers: new Set() };
  const allowedChats =
    env.ALLOWED_CHAT_IDS !== undefined ? parseIdSet(env.ALLOWED_CHAT_IDS) : parseIdSet(env.TARGET_CHAT_IDS);
  if (!allowedChats.has(String(chatId))) {
    return { ok: false, allowedUsers: new Set() };
  }
  const allowedUsers = parseIdSet(env.ALLOWED_USER_IDS);
  if (allowedUsers.size > 0) {
    const fromId = fromUser && fromUser.id !== undefined ? String(fromUser.id) : "";
    if (!allowedUsers.has(fromId)) {
      return { ok: false, allowedUsers };
    }
  }
  return { ok: true, allowedUsers };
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

  const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
  const tz = getValidTimeZone(env);
  const nowMs = Date.now();
  const nowSec = Math.floor(nowMs / 1000);

  // Branch 1: Inline keyboard button tap (callback_query)
  if (update && update.callback_query) {
    const cb = update.callback_query;
    const cbMsg = cb.message;
    if (!cb.id || !cbMsg || !cbMsg.chat || typeof cb.data !== "string") {
      return new Response("OK", { status: 200 });
    }
    const chatId = String(cbMsg.chat.id);
    const auth = isAuthorizedTelegram(env, chatId, cb.from);
    if (!auth.ok) {
      // Silent drop: never leak state or confirm bot to unauthorized users/chats
      return new Response("OK", { status: 200 });
    }
    if (!checkCooldown(lastCbByChat, chatId, CB_COOLDOWN_MS, nowMs)) {
      await answerCallbackQuery(env, cb.id, lang === "uk" ? "Зачекайте секунду…" : "Please wait a moment…");
      return new Response("OK", { status: 200 });
    }
    const action = cb.data.slice(0, 32);
    if (!/^(home|chart|notify:menu|notify:toggle|rep:[dwm]|quiet:(off|22-07|23-07|00-08)|day:-?[0-9]+|week:-?[0-9]+|month:(cur|20[2-9][0-9]-(0[1-9]|1[0-2]))|log:[0-9]+)$/.test(action)) {
      await answerCallbackQuery(env, cb.id);
      return new Response("OK", { status: 200 });
    }

    const st = await loadState(env);
    let toast = "";
    let dirty = captureWorkerOrigin(st, request);
    let renderAction = action;
    const quietPresets = {
      "quiet:off": "",
      "quiet:22-07": "22:00-07:00",
      "quiet:23-07": "23:00-07:00",
      "quiet:00-08": "00:00-08:00",
    };
    if (action === "notify:toggle") {
      const muted = toggleChatMuted(env, st, chatId);
      dirty = true;
      renderAction = "notify:menu";
      toast = lang === "uk"
        ? muted ? "🔕 Сповіщення вимкнено для цього чату" : "🔔 Сповіщення увімкнено для цього чату"
        : muted ? "🔕 Alerts muted for this chat" : "🔔 Alerts enabled for this chat";
    } else if (action === "rep:d" || action === "rep:w" || action === "rep:m") {
      const kind = action.slice(4);
      const enabled = toggleChatReportPref(env, st, chatId, kind);
      dirty = true;
      renderAction = "notify:menu";
      const labels = lang === "uk"
        ? { d: "Щоденний звіт", w: "Тижневий звіт", m: "Місячний звіт" }
        : { d: "Daily report", w: "Weekly report", m: "Monthly report" };
      toast = lang === "uk"
        ? `${enabled ? "✅" : "❌"} ${labels[kind]}: ${enabled ? "увімкнено" : "вимкнено"}`
        : `${enabled ? "✅" : "❌"} ${labels[kind]}: ${enabled ? "enabled" : "disabled"}`;
    } else if (action in quietPresets) {
      const savedWin = setChatQuietWindow(env, st, chatId, quietPresets[action]);
      dirty = true;
      renderAction = "notify:menu";
      const disp = formatQuietDisplay(savedWin);
      toast = savedWin
        ? lang === "uk" ? `🌙 Тихі години: ${disp}` : `🌙 Quiet hours: ${disp}`
        : lang === "uk" ? "🔊 Тихий режим вимкнено" : "🔊 Quiet hours disabled";
    }
    if (dirty) {
      await saveState(env, st);
    }
    // Group privacy guard: send signed dashboard URL privately via DM, never edit it into a restricted group
    if (renderAction === "chart" && isRestrictedGroupChat(chatId, auth.allowedUsers)) {
      const userId = cb.from && cb.from.id !== undefined ? String(cb.from.id) : "";
      let dmOk = false;
      if (userId) {
        const dmView = await renderMenuView(env, st, "chart", userId, auth.allowedUsers, nowSec, tz, lang);
        const dmMarkup =
          dmView.reply_markup && !isAuthorizedTelegram(env, userId, cb.from).ok
            ? { inline_keyboard: dmView.reply_markup.inline_keyboard.slice(0, 1) }
            : dmView.reply_markup;
        dmOk = await sendTelegramMessage(env, userId, dmView.text, "", { reply_markup: dmMarkup });
      }
      const dmToast = dmOk
        ? lang === "uk"
          ? "📩 Приватне посилання надіслано вам в особисті"
          : "📩 Private dashboard link sent to your DM"
        : lang === "uk"
        ? "Напишіть боту /start в особисті, щоб отримувати посилання"
        : "Open a direct chat with the bot (/start) to receive private links";
      await answerCallbackQuery(env, cb.id, dmToast);
      return new Response("OK", { status: 200 });
    }
    const view = await renderMenuView(env, st, renderAction, chatId, auth.allowedUsers, nowSec, tz, lang);
    await editTelegramMessage(env, chatId, cbMsg.message_id, view.text, view.reply_markup);
    await answerCallbackQuery(env, cb.id, toast);
    return new Response("OK", { status: 200 });
  }

  // Branch 2: Slash command message
  const msg = update && update.message;
  if (!msg || !msg.chat || typeof msg.text !== "string") {
    return new Response("OK", { status: 200 });
  }
  const chatId = String(msg.chat.id);
  const auth = isAuthorizedTelegram(env, chatId, msg.from);
  if (!auth.ok) {
    return new Response("OK", { status: 200 });
  }

  const firstTok = msg.text.trim().split(/\s+/)[0];
  const atParts = firstTok.split("@");
  if (atParts.length > 2) {
    return new Response("OK", { status: 200 });
  }
  const cmd = atParts[0].toLowerCase();
  const mention = atParts.length === 2 ? atParts[1].toLowerCase() : "";
  const cmdMap = {
    "/menu": "home",
    "/start": "home",
    "/status": "home",
    "/today": "day:0",
    "/week": "week:0",
    "/month": "month:cur",
    "/log": "log:0",
    "/reports": "notify:menu",
    "/chart": "chart",
  };
  if (!(cmd in cmdMap) && cmd !== "/help" && cmd !== "/notify" && cmd !== "/quiet") {
    return new Response("OK", { status: 200 });
  }
  if (mention) {
    const botUsername = await getBotUsername(env);
    if (!botUsername || mention !== botUsername) {
      return new Response("OK", { status: 200 });
    }
  }
  if (!checkCooldown(lastReplyByChat, chatId, CMD_COOLDOWN_MS, nowMs)) {
    return new Response("OK", { status: 200 });
  }

  const threadId = msg.message_thread_id ? String(msg.message_thread_id) : "";
  if (cmd === "/help") {
    const helpTxt =
      lang === "uk"
        ? "Команди openwrt-owl:\n/menu — головне інтерактивне меню\n/status — поточний стан світла і роутера\n/today — погодинна статистика за сьогодні\n/week — підсумок за 7 днів\n/month — статистика за місяць\n/log — журнал відключень та статистика ДБЖ\n/notify — увімкнути / вимкнути сповіщення для цього чату\n/reports — налаштувати автозвіти (день / тиждень / місяць) і тихі години\n/quiet — тихі години без звуку (/quiet 23:00-07:00 або /quiet off)\n/chart — приватне посилання на інтерактивний графік"
        : "openwrt-owl commands:\n/menu — interactive main menu\n/status — live power and router status\n/today — today's hourly breakdown\n/week — 7-day summary\n/month — monthly summary\n/log — outage journal and UPS autonomy stats\n/notify — toggle alerts on/off for this chat\n/reports — toggle daily/weekly/monthly auto-reports & quiet hours\n/quiet — configure silent quiet hours (/quiet 23:00-07:00 or /quiet off)\n/chart — private link to the interactive Web chart";
    await sendTelegramMessage(env, chatId, helpTxt, threadId);
    return new Response("OK", { status: 200 });
  }

  const st = await loadState(env);
  let dirty = captureWorkerOrigin(st, request);
  let targetAction = cmdMap[cmd] || "home";
  if (cmd === "/notify") {
    toggleChatMuted(env, st, chatId);
    dirty = true;
    targetAction = "home";
  } else if (cmd === "/quiet") {
    const quietArg = msg.text.trim().split(/\s+/).slice(1).join("").trim().toLowerCase();
    if (!quietArg) {
      targetAction = "notify:menu";
    } else if (quietArg === "off" || quietArg === "none" || quietArg === "0") {
      setChatQuietWindow(env, st, chatId, "");
      dirty = true;
      targetAction = "notify:menu";
    } else {
      const norm = normalizeQuietWindow(quietArg);
      if (!norm) {
        const errTxt =
          lang === "uk"
            ? "⚠️ Невірний формат. Приклад: <code>/quiet 23:00-07:00</code> або <code>/quiet off</code>"
            : "⚠️ Invalid format. Example: <code>/quiet 23:00-07:00</code> or <code>/quiet off</code>";
        await sendTelegramMessage(env, chatId, errTxt, threadId);
        return new Response("OK", { status: 200 });
      }
      setChatQuietWindow(env, st, chatId, norm);
      dirty = true;
      targetAction = "notify:menu";
    }
  }
  if (dirty) {
    await saveState(env, st);
  }
  if (targetAction === "chart" && isRestrictedGroupChat(chatId, auth.allowedUsers)) {
    const userId = msg.from && msg.from.id !== undefined ? String(msg.from.id) : "";
    let dmOk = false;
    if (userId) {
      const dmView = await renderMenuView(env, st, "chart", userId, auth.allowedUsers, nowSec, tz, lang);
      const dmMarkup =
        dmView.reply_markup && !isAuthorizedTelegram(env, userId, msg.from).ok
          ? { inline_keyboard: dmView.reply_markup.inline_keyboard.slice(0, 1) }
          : dmView.reply_markup;
      dmOk = await sendTelegramMessage(env, userId, dmView.text, "", { reply_markup: dmMarkup });
    }
    const groupNote = dmOk
      ? lang === "uk"
        ? "📩 Приватне посилання на інтерактивний графік надіслано вам в особисті повідомлення."
        : "📩 Your private interactive dashboard link has been sent via direct message."
      : lang === "uk"
      ? "🔒 Для безпеки посилання на графік у групі надсилається лише в особисті. Відкрийте чат із ботом (/start) і повторіть /chart."
      : "🔒 For privacy in a restricted group, dashboard links are sent via DM only. Start a direct chat with the bot (/start) and try /chart again.";
    await sendTelegramMessage(env, chatId, groupNote, threadId);
    return new Response("OK", { status: 200 });
  }
  const view = await renderMenuView(env, st, targetAction, chatId, auth.allowedUsers, nowSec, tz, lang);
  await sendTelegramMessage(env, chatId, view.text, threadId, { reply_markup: view.reply_markup });
  return new Response("OK", { status: 200 });
}

async function handleDashboardGet(request, env, url) {
  const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
  const nowSec = Math.floor(Date.now() / 1000);
  const exp = url.searchParams.get("exp") || "";
  const sig = url.searchParams.get("sig") || "";

  // 0 KV reads on expired or forged links
  if (!(await verifyDashToken(env, exp, sig, nowSec))) {
    return new Response(renderExpiredHtml(lang), { status: 403, headers: SECURITY_HEADERS_HTML });
  }

  const tz = getValidTimeZone(env);
  const st = await loadState(env);
  const payload = await buildStatsPayload(env, st, "7d", "", nowSec, tz);
  return new Response(renderDashboardHtml(payload, { exp, sig }, lang), {
    status: 200,
    headers: SECURITY_HEADERS_HTML,
  });
}

async function handleApiStatsGet(request, env, url) {
  const nowSec = Math.floor(Date.now() / 1000);
  const exp = request.headers.get("x-owl-exp") || "";
  const sig = request.headers.get("x-owl-sig") || "";

  if (!(await verifyDashToken(env, exp, sig, nowSec))) {
    return new Response(JSON.stringify({ error: "forbidden" }), {
      status: 403,
      headers: SECURITY_HEADERS_JSON,
    });
  }

  const view = url.searchParams.get("view") || "7d";
  if (view !== "today" && view !== "7d" && view !== "30d" && view !== "month") {
    return new Response(JSON.stringify({ error: "bad_view" }), {
      status: 400,
      headers: SECURITY_HEADERS_JSON,
    });
  }
  const month = url.searchParams.get("month") || "";
  if (view === "month" && month && !MONTH_RE.test(month)) {
    return new Response(JSON.stringify({ error: "bad_month" }), {
      status: 400,
      headers: SECURITY_HEADERS_JSON,
    });
  }

  const tz = getValidTimeZone(env);
  const st = await loadState(env);
  const payload = await buildStatsPayload(env, st, view, month, nowSec, tz);
  return new Response(JSON.stringify(payload), {
    status: 200,
    headers: SECURITY_HEADERS_JSON,
  });
}

// ---------------------------------------------------------------------------
// Worker Entrypoints
// ---------------------------------------------------------------------------

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "GET") {
      if (url.pathname === "/dashboard") {
        return handleDashboardGet(request, env, url);
      }
      if (url.pathname === "/api/stats") {
        return handleApiStatsGet(request, env, url);
      }
      return new Response("Not Found", { status: 404 });
    }
    if (request.method === "POST") {
      if (url.pathname === "/event") {
        return handleRouterEvent(request, env);
      }
      if (url.pathname === "/heartbeat") {
        return handleRouterHeartbeat(request, env);
      }
      if (url.pathname === "/telegram") {
        return handleTelegramWebhook(request, env);
      }
    }
    return new Response("Not Found", { status: 404 });
  },

  async scheduled(_controller, env) {
    const st = await loadState(env);
    if (!st.last_seen) return;

    const lang = env.NOTIFY_LANG === "uk" ? "uk" : "en";
    const tz = getValidTimeZone(env);
    const timeoutSec = Math.max(180, parseInt(env.HEARTBEAT_TIMEOUT_SEC || "660", 10) || 660);
    const nowSec = Math.floor(Date.now() / 1000);
    let dirty = false;

    const pendingMsgs = [];

    // 1. Dead-man's switch: split open outage -> ups_down recording exact UPS battery hold time
    if (!st.ups_offline && nowSec - st.last_seen >= timeoutSec) {
      const splitTs = st.last_seen;
      const wasGridOutage = Boolean(
        (st.open_interval && st.open_interval.type === "outage") || st.grid === "offline"
      );
      let holdSec = 0;
      if (st.open_interval && st.open_interval.type === "outage" && st.open_interval.start > 0 && splitTs > st.open_interval.start) {
        holdSec = splitTs - st.open_interval.start;
        await appendIntervalToHistory(env, tz, "outage", st.open_interval.start, splitTs, 0);
      }
      st.ups_offline = true;
      st.ups_down_since = splitTs;
      st.open_interval = { type: "ups_down", start: splitTs, hold_sec: holdSec, dep: wasGridOutage };
      if (holdSec >= 60) {
        st.ups_hold_samples = [...(st.ups_hold_samples || []), Math.floor(holdSec)].slice(-10);
      }
      dirty = true;

      if (hasUnmutedTargets(env, st.muted_chats)) {
        const mins = Math.round((nowSec - st.last_seen) / 60);
        const rEsc = escapeTgHtml(st.router || "OpenWrt");
        const holdLine =
          holdSec >= 60
            ? lang === "uk"
              ? `\nДБЖ протримав: <b>${formatHumanDuration(holdSec, lang)}</b>`
              : `\nUPS held for: <b>${formatHumanDuration(holdSec, lang)}</b>`
            : "";
        const text =
          lang === "uk"
            ? `🟠 <b>${rEsc}: Роутер недоступний</b>\nНемає сигналу &gt; ${mins} хв — ймовірно сів ДБЖ або зник інтернет.${holdLine}`
            : `🟠 <b>${rEsc}: Router unreachable</b>\nNo heartbeat for &gt; ${mins}m — UPS battery may be depleted or WAN is down.${holdLine}`;
        pendingMsgs.push({ text, targetIds: null });
      }
    }

    // 2. Automatic Daily / Weekly / Monthly reports (env defaults + per-chat Telegram toggles)
    const reportMsgs = await collectScheduledReports(env, st, nowSec, tz, lang);
    if (reportMsgs.length > 0) {
      dirty = true;
      for (const rm of reportMsgs) pendingMsgs.push(rm);
    }

    // Persist state BEFORE awaiting external Telegram API calls so concurrent heartbeats are never overwritten
    if (dirty) {
      await saveState(env, st);
    }

    if (pendingMsgs.length > 0 && hasUnmutedTargets(env, st.muted_chats)) {
      const replyMarkup = await buildBroadcastMarkup(env, st, nowSec, lang);
      for (const item of pendingMsgs) {
        await broadcastAlerts(env, item.text, {
          useQuiet: true,
          st,
          nowSec,
          tz,
          replyMarkup,
          mutedChats: st.muted_chats,
          targetIds: item.targetIds,
        });
      }
    }
  },
};
