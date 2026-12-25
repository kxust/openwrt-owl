#!/usr/bin/env node
// Automated unit & security tests for openwrt-owl Cloudflare Worker (worker.js + dashboard.js).
// Zero external dependencies (Node.js 20+ built-ins only).

import assert from "node:assert/strict";
import { timingSafeEqual } from "node:crypto";
import worker from "../.agents/skills/openwrt-owl/templates/cloudflare-worker/worker.js";

// Polyfill Cloudflare Workers' crypto.subtle.timingSafeEqual on Node.js WebCrypto
if (typeof globalThis.crypto.subtle.timingSafeEqual !== "function") {
  globalThis.crypto.subtle.timingSafeEqual = (a, b) => {
    const ba = Buffer.from(a instanceof ArrayBuffer ? new Uint8Array(a) : a);
    const bb = Buffer.from(b instanceof ArrayBuffer ? new Uint8Array(b) : b);
    if (ba.byteLength !== bb.byteLength) return false;
    return timingSafeEqual(ba, bb);
  };
}

const ROUTER_SECRET = "a".repeat(32);
const TG_WEBHOOK_SECRET = "b".repeat(32);
const TG_BOT_TOKEN = "123456789:AABBccddEEFFgghhIIJJkkLLmmNNooPP";
const WORKER_ORIGIN = "https://owl-test.workers.dev";

function createMockKv() {
  const store = new Map();
  const kv = {
    reads: 0,
    writes: 0,
    store,
    async get(key) {
      kv.reads++;
      return store.has(key) ? store.get(key) : null;
    },
    async put(key, val) {
      kv.writes++;
      store.set(key, String(val));
    },
    async delete(key) {
      store.delete(key);
    },
  };
  return kv;
}

function createEnv(kv, overrides = {}) {
  return {
    OWL_STATE: kv,
    TG_BOT_TOKEN,
    TG_WEBHOOK_SECRET,
    ROUTER_SECRET,
    TARGET_CHAT_IDS: "111111",
    NOTIFY_LANG: "uk",
    HEARTBEAT_TIMEOUT_SEC: "660",
    TIMEZONE: "Europe/Kyiv",
    QUIET_HOURS: "23:00-07:00",
    AUTO_DAILY_REPORT: "1",
    AUTO_WEEKLY_REPORT: "1",
    AUTO_MONTHLY_REPORT: "1",
    DASHBOARD_TTL_SEC: "86400",
    ...overrides,
  };
}

let tgCalls = [];
let mockBotUsername = "MyTestOwlBot";
let dmFailForUsers = new Set();

globalThis.fetch = async (url, opts = {}) => {
  const u = String(url);
  const m = /\/bot[^/]+\/([A-Za-z]+)$/.exec(u);
  const method = m ? m[1] : "unknown";
  if (method === "getMe") {
    tgCalls.push({ method, payload: null });
    return new Response(
      JSON.stringify({ ok: true, result: { id: 123456789, is_bot: true, username: mockBotUsername } }),
      { status: 200, headers: { "Content-Type": "application/json" } }
    );
  }
  const payload = opts.body ? JSON.parse(String(opts.body)) : {};
  tgCalls.push({ method, payload });
  if (method === "sendMessage" && dmFailForUsers.has(String(payload.chat_id))) {
    return new Response(JSON.stringify({ ok: false, error_code: 403 }), { status: 403 });
  }
  return new Response(JSON.stringify({ ok: true, result: { message_id: 1 } }), {
    status: 200,
    headers: { "Content-Type": "application/json" },
  });
};

const realDateNow = Date.now;
let fakeNowSec = 1743300000; // 2025-03-30T02:00:00Z
Date.now = () => fakeNowSec * 1000;

function advanceSec(delta) {
  fakeNowSec += delta;
}

async function postEvent(env, form, { bearer = ROUTER_SECRET, useBodyToken = false } = {}) {
  const params = new URLSearchParams(form);
  const headers = { "Content-Type": "application/x-www-form-urlencoded" };
  if (useBodyToken) {
    params.set("token", bearer);
  } else if (bearer) {
    headers.Authorization = `Bearer ${bearer}`;
  }
  const req = new Request(`${WORKER_ORIGIN}/event`, { method: "POST", headers, body: params.toString() });
  return worker.fetch(req, env);
}

async function postHeartbeat(env, form, { bearer = ROUTER_SECRET } = {}) {
  const params = new URLSearchParams(form);
  const headers = { "Content-Type": "application/x-www-form-urlencoded" };
  if (bearer) headers.Authorization = `Bearer ${bearer}`;
  const req = new Request(`${WORKER_ORIGIN}/heartbeat`, { method: "POST", headers, body: params.toString() });
  return worker.fetch(req, env);
}

async function postTelegram(env, update, secret = TG_WEBHOOK_SECRET) {
  const headers = { "Content-Type": "application/json" };
  if (secret) headers["X-Telegram-Bot-Api-Secret-Token"] = secret;
  const req = new Request(`${WORKER_ORIGIN}/telegram`, { method: "POST", headers, body: JSON.stringify(update) });
  return worker.fetch(req, env);
}

async function runTests() {
  // 1. Auth & zero-KV-read 403 guards
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    tgCalls = [];

    assert.equal((await postEvent(env, { event: "on", reason: "outage" }, { bearer: "" })).status, 403);
    assert.equal((await postEvent(env, { event: "on", reason: "outage" }, { bearer: "wrong" })).status, 403);
    assert.equal((await postTelegram(env, { message: { chat: { id: 111111 }, text: "/menu" } }, "wrong")).status, 403);

    // Unauthorized Telegram chat gets silent 200 OK with 0 API calls
    const unauth = await postTelegram(env, { message: { chat: { id: 999999 }, from: { id: 999999 }, text: "/menu" } });
    assert.equal(unauth.status, 200);
    assert.equal(tgCalls.length, 0, "unauthorized chat must receive complete silence");

    // Invalid/expired dashboard links return 403 with 0 KV reads
    const readsBefore = kv.reads;
    const d1 = await worker.fetch(new Request(`${WORKER_ORIGIN}/dashboard?exp=1&sig=${"0".repeat(64)}`), env);
    assert.equal(d1.status, 403);
    assert.equal(kv.reads, readsBefore, "expired dashboard link must do 0 KV reads");

    const api403 = await worker.fetch(
      new Request(`${WORKER_ORIGIN}/api/stats?view=7d`, {
        headers: { "X-Owl-Exp": String(fakeNowSec + 3600), "X-Owl-Sig": "f".repeat(64) },
      }),
      env
    );
    assert.equal(api403.status, 403);
    assert.equal(kv.reads, readsBefore, "forged /api/stats token must do 0 KV reads");

    // Fallback body token works (OpenWrt 22.03 uclient-fetch without --header)
    const rBody = await postEvent(env, { event: "on", reason: "test", router: "Archer" }, { useBodyToken: true });
    assert.equal(rBody.status, 200);
    assert.equal(tgCalls.length, 1);
    console.log("  [OK] 1. Auth, silent drop, fallback body token, and 0-KV-read 403 guards");
  }

  // 2. Fix #1: Missed /event recovery self-healed via /heartbeat resets last_alert_grid so next outage alerts
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    tgCalls = [];
    fakeNowSec = 1743500000;

    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    advanceSec(300);
    await postEvent(env, { event: "on", reason: "outage", profile: "aggressive", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 1, "first blackout must alert");
    assert.match(tgCalls[0].payload.text, /Світло зникло \(230 В\)/);

    // Recovery event is lost; 5 min later router sends heartbeat grid=online
    advanceSec(300);
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });

    // Next real blackout MUST NOT be treated as duplicate!
    advanceSec(600);
    await postEvent(env, { event: "on", reason: "outage", profile: "aggressive", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 2, "next blackout after heartbeat self-heal must NOT be silently dropped");
    console.log("  [OK] 2. Missed recovery heartbeat self-heal resets last_alert_grid");
  }

  // 3. UPS depletion, post-reboot recovery message, UPS autonomy estimate, human-readable mode & quiet hours
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    tgCalls = [];
    fakeNowSec = 1743500000;

    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    advanceSec(300);
    // Outage starts
    await postEvent(env, { event: "on", reason: "outage", profile: "aggressive", router: "Archer", ts: String(fakeNowSec) });
    // Router stays alive on UPS for 1 hour (3600s), sending a heartbeat at +3600s
    advanceSec(3600);
    await postHeartbeat(env, { grid: "offline", state: "OWL_STAGE2", override: "AUTO", router: "Archer" });
    // UPS battery dies; +700s later cron dead-man's switch triggers
    advanceSec(700);
    tgCalls = [];
    await worker.scheduled({}, env);
    assert.equal(tgCalls.length, 1);
    assert.match(tgCalls[0].payload.text, /Роутер недоступний/);
    assert.match(tgCalls[0].payload.text, /ДБЖ протримав: <b>1 год<\/b>/);

    // 2 hours later, mains power returns and router boots fresh sending heartbeat grid=online
    advanceSec(7200);
    tgCalls = [];
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    assert.equal(tgCalls.length, 1);
    assert.match(tgCalls[0].payload.text, /Роутер онлайн — світло \(230 В\) повернулося!/);
    assert.match(tgCalls[0].payload.text, /Загалом без світла:/);

    // Another blackout begins: /menu must show human-readable mode, quiet hours, and UPS autonomy estimate
    advanceSec(600);
    await postEvent(env, { event: "on", reason: "outage", profile: "aggressive", router: "Archer", ts: String(fakeNowSec) });
    advanceSec(900); // 15 min into blackout (~45 min left of 1h avg autonomy)
    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/menu" } });
    assert.equal(tgCalls.length, 1);
    const menuTxt = tgCalls[0].payload.text;
    assert.match(menuTxt, /ДБЖ: орієнтовно ще <b>~45 хв<\/b>/, `missing UPS estimate: ${menuTxt}`);
    assert.match(menuTxt, /Економія активна/, `expected human-readable mode: ${menuTxt}`);
    assert.doesNotMatch(menuTxt, /OWL_STAGE1/, "raw OWL_STAGE1 should not leak into Telegram home view");
    assert.match(menuTxt, /23:00–07:00/, `expected quiet hours indicator: ${menuTxt}`);

    // Verify router returning during ongoing outage (grid=offline) reports UPS power clearly
    advanceSec(700);
    await worker.scheduled({}, env);
    advanceSec(600);
    tgCalls = [];
    await postHeartbeat(env, { grid: "offline", state: "OWL_STAGE1", override: "AUTO", router: "Archer" });
    assert.equal(tgCalls.length, 1);
    assert.match(tgCalls[0].payload.text, /живлення від ДБЖ/);
    assert.match(tgCalls[0].payload.text, /Світла \(230 В\) ще немає/);
    console.log("  [OK] 3. UPS depletion, post-reboot recovery wording, autonomy estimate & human mode");
  }

  // 4. Fix #3: Pure WAN drop is NOT counted as UPS battery depletion (0m hold bug)
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    tgCalls = [];
    fakeNowSec = 1743600000;

    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    advanceSec(700);
    await worker.scheduled({}, env); // WAN drops while grid is online
    advanceSec(1200);
    tgCalls = [];
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    assert.equal(tgCalls.length, 1);
    assert.match(tgCalls[0].payload.text, /зв'язок відновлено, світло 230 В є/);

    // Get a signed dashboard token via /chart
    advanceSec(10);
    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/chart" } });
    const dashUrl = tgCalls[0].payload.reply_markup.inline_keyboard[0][0].url;
    const parsed = new URL(dashUrl);
    const exp = parsed.searchParams.get("exp");
    const sig = parsed.searchParams.get("sig");

    const apiResp = await worker.fetch(
      new Request(`${WORKER_ORIGIN}/api/stats?view=today`, { headers: { "X-Owl-Exp": exp, "X-Owl-Sig": sig } }),
      env
    );
    assert.equal(apiResp.status, 200);
    const data = await apiResp.json();
    assert.equal(data.ups_stats.depletions, 0, "pure WAN drop must NOT increment UPS depletions");
    assert.equal(data.ups_stats.avg_hold_sec, 0);
    assert.ok(data.summary.ups_down_sec >= 1800, "WAN offline duration must still be tracked");
    assert.equal(data.logical_outages.length, 1);
    assert.equal(data.logical_outages[0].ups_depleted, false);
    console.log("  [OK] 4. Pure WAN drop separated from UPS battery depletions");
  }

  // 5. Fix #4: No duplicate overlapping outage interval when recovery arrives right after ups_offline
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    fakeNowSec = 1743700000;

    await postHeartbeat(env, { grid: "online", router: "Archer" });
    advanceSec(300);
    await postEvent(env, { event: "on", reason: "outage", profile: "smart", router: "Archer", ts: String(fakeNowSec) });
    advanceSec(1800);
    await postHeartbeat(env, { grid: "offline", router: "Archer" });
    advanceSec(700);
    await worker.scheduled({}, env); // splits outage -> ups_down
    advanceSec(900);
    await postEvent(env, {
      event: "off",
      reason: "recovery",
      profile: "smart",
      duration_sec: "3400",
      router: "Archer",
      ts: String(fakeNowSec),
    });

    const histKey = [...kv.store.keys()].find((k) => k.startsWith("hist_"));
    assert.ok(histKey, "monthly history key must exist");
    const events = JSON.parse(kv.store.get(histKey));
    assert.equal(events.length, 2, `expected exact [outage, ups_down], got ${JSON.stringify(events)}`);
    assert.equal(events[0].t, "outage");
    assert.equal(events[1].t, "ups_down");
    assert.ok(events[0].e <= events[1].s, "intervals must not overlap");
    console.log("  [OK] 5. No duplicate overlapping outage interval on recovery after ups_offline");
  }

  // 6. Fix #2: Restricted group privacy guard (signed URL sent strictly via DM, never posted to group)
  {
    const kv = createMockKv();
    const groupId = "-1001234567890";
    const env = createEnv(kv, {
      TARGET_CHAT_IDS: groupId,
      ALLOWED_USER_IDS: "111111",
    });
    fakeNowSec = 1743800000;

    // Seed worker_origin via heartbeat & trigger outage broadcast
    await postHeartbeat(env, { grid: "online", router: "Archer" });
    tgCalls = [];
    advanceSec(60);
    await postEvent(env, { event: "on", reason: "outage", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 1);
    const bRow = tgCalls[0].payload.reply_markup.inline_keyboard[0];
    assert.equal(bRow.some((b) => Boolean(b.url)), false, "restricted group broadcast must NEVER include signed URL");

    // Unauthorized user in group is silently dropped
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, {
      callback_query: {
        id: "cb_unauth",
        from: { id: 999999 },
        message: { message_id: 50, chat: { id: Number(groupId) } },
        data: "chart",
      },
    });
    assert.equal(tgCalls.length, 0);

    // Authorized admin taps chart button in group -> DM sent to 111111, group message NOT edited
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, {
      callback_query: {
        id: "cb_chart",
        from: { id: 111111 },
        message: { message_id: 50, chat: { id: Number(groupId) } },
        data: "chart",
      },
    });
    const dmCall = tgCalls.find((c) => c.method === "sendMessage" && String(c.payload.chat_id) === "111111");
    assert.ok(dmCall, "signed chart URL must be sent via DM to admin");
    const dmBtnUrl = dmCall.payload.reply_markup.inline_keyboard[0][0].url;
    assert.match(dmBtnUrl, /\/dashboard\?exp=\d+&sig=[0-9a-f]{64}$/);
    assert.equal(
      tgCalls.some((c) => c.method === "editMessageText"),
      false,
      "group message must NEVER be edited with signed URL"
    );

    // Authorized admin runs /chart in group -> DM sent, group reply contains NO URL/sig
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, {
      message: { chat: { id: Number(groupId) }, from: { id: 111111 }, text: "/chart" },
    });
    const grpReply = tgCalls.find((c) => c.method === "sendMessage" && String(c.payload.chat_id) === groupId);
    assert.ok(grpReply);
    assert.doesNotMatch(grpReply.payload.text, /sig=|https?:\/\//i, "group reply must not contain any signed URL");
    assert.ok(
      tgCalls.some((c) => c.method === "sendMessage" && String(c.payload.chat_id) === "111111"),
      "/chart in restricted group must deliver link to DM"
    );
    console.log("  [OK] 6. Restricted group privacy guard delivers signed dashboard URL via DM only");
  }

  // 7. Fix #5: DST-safe build24hStrip on 23-hour spring-forward day (2025-03-30 Europe/Kyiv)
  {
    const kv = createMockKv();
    const env = createEnv(kv, { TIMEZONE: "Europe/Kyiv", TARGET_CHAT_IDS: "222222" });
    // 2025-03-30 in Europe/Kyiv: 00:00 EET = 2025-03-29T22:00:00Z; 03:00 jumps to 04:00 EEST (UTC+3)
    // Outage 14:00..16:00 EEST = 2025-03-30T11:00:00Z .. 2025-03-30T13:00:00Z
    const dayStartUtc = Math.floor(Date.parse("2025-03-29T22:00:00Z") / 1000);
    const outStart = Math.floor(Date.parse("2025-03-30T11:00:00Z") / 1000);
    const outEnd = Math.floor(Date.parse("2025-03-30T13:00:00Z") / 1000);
    fakeNowSec = Math.floor(Date.parse("2025-03-30T17:00:00Z") / 1000); // 20:00 EEST

    await kv.put(
      "router_state",
      JSON.stringify({
        grid: "online",
        router: "Archer",
        first_seen: dayStartUtc,
        last_seen: fakeNowSec,
        worker_origin: WORKER_ORIGIN,
      })
    );
    await kv.put("hist_2025-03", JSON.stringify([{ t: "outage", s: outStart, e: outEnd }]));

    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: 222222 }, from: { id: 222222 }, text: "/today" } });
    assert.equal(tgCalls.length, 1);
    const txt = tgCalls[0].payload.text;
    assert.match(txt, /00–06  🟩🟩🟩 ⬜🟩🟩/, `DST skipped hour 03:00 must be ⬜: ${txt}`);
    assert.match(txt, /12–18  🟩🟩🟥 🟥🟩🟩/, `DST outage 14:00-16:00 must align to hours 14-15: ${txt}`);
    console.log("  [OK] 7. DST-safe build24hStrip on 23-hour spring-forward day");
  }

  // 8. Bot @mention filtering + per-chat /notify mute toggle
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    fakeNowSec = 1743900000;

    // /status@OtherBot is ignored (getMe is called once to learn MyTestOwlBot, 0 replies sent)
    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/status@OtherBot" } });
    assert.equal(
      tgCalls.some((c) => c.method === "sendMessage"),
      false,
      "/status@OtherBot must be ignored"
    );

    // /status@MyTestOwlBot replies normally
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/status@MyTestOwlBot" } });
    assert.equal(tgCalls.filter((c) => c.method === "sendMessage").length, 1);

    // Mute alerts via /notify -> outage is silenced, test still delivers
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/notify" } });
    assert.match(tgCalls[0].payload.text, /вимкнено/);

    tgCalls = [];
    advanceSec(60);
    await postEvent(env, { event: "on", reason: "outage", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 0, "muted chat must not receive automatic outage alert");

    await postEvent(env, { event: "on", reason: "test", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 1, "explicit test alert must still deliver when muted");

    // Unmute via /notify -> recovery alert delivers
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/notify" } });
    tgCalls = [];
    advanceSec(60);
    await postEvent(env, { event: "off", reason: "recovery", router: "Archer", duration_sec: "120", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 1, "unmuted chat must receive recovery alert");
    console.log("  [OK] 8. @OtherBot mention filter and /notify mute/unmute toggle");
  }

  // 9. Dashboard HTML security headers + V8 syntax verification of emitted client JS
  {
    const kv = createMockKv();
    const env = createEnv(kv);
    fakeNowSec = 1744000000;
    await postHeartbeat(env, { grid: "online", router: "Archer-C6" });
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: 111111 }, from: { id: 111111 }, text: "/chart" } });
    const dashUrl = tgCalls[0].payload.reply_markup.inline_keyboard[0][0].url;

    const resp = await worker.fetch(new Request(dashUrl), env);
    assert.equal(resp.status, 200);
    assert.match(resp.headers.get("Content-Security-Policy") || "", /frame-ancestors 'none'/);
    assert.equal(resp.headers.get("X-Frame-Options"), "DENY");
    assert.equal(resp.headers.get("Referrer-Policy"), "no-referrer");
    assert.equal(resp.headers.get("X-Content-Type-Options"), "nosniff");

    const html = await resp.text();
    assert.match(html, /id="owl-first-day"/);
    assert.match(html, /id="dash-foot"/);
    assert.match(html, /230 В/);
    assert.doesNotMatch(html, /innerHTML/);

    const scriptMatch = /<script>([\s\S]*?)<\/script>\s*<\/body>/.exec(html);
    assert.ok(scriptMatch, "dashboard HTML must contain inline client script");
    // Throws SyntaxError if generated client JS has any syntax flaw in V8
    new Function(scriptMatch[1]);
    console.log("  [OK] 9. Dashboard HTML security headers, DOM elements & V8 client JS parse check");
  }

  // 10. Per-chat quiet hours (/quiet, preset buttons, custom window, invalid input, multi-user disable_notification)
  {
    const kv = createMockKv();
    const env = createEnv(kv, {
      TARGET_CHAT_IDS: "333333,444444",
      QUIET_HOURS: "23:00-07:00",
      TIMEZONE: "Europe/Kyiv",
    });
    // 2025-04-08T19:30:00Z = 22:30 EEST (inside 22:00-07:00, outside default 23:00-07:00)
    fakeNowSec = Math.floor(Date.parse("2025-04-08T19:30:00Z") / 1000);

    // Chat 333333 taps preset quiet:22-07 via callback
    tgCalls = [];
    await postTelegram(env, {
      callback_query: {
        id: "cb_q1",
        from: { id: 333333 },
        message: { message_id: 10, chat: { id: 333333 } },
        data: "quiet:22-07",
      },
    });
    const editCall = tgCalls.find((c) => c.method === "editMessageText");
    assert.ok(editCall && /22:00–07:00/.test(editCall.payload.text), "quiet:22-07 must render 22:00–07:00 in notify:menu");
    assert.match(editCall.payload.text, /активні зараз/, "22:30 EEST must show quiet hours active now");

    // Chat 444444 sets /quiet off (explicit override of wrangler QUIET_HOURS)
    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: 444444 }, from: { id: 444444 }, text: "/quiet off" } });
    assert.match(tgCalls[0].payload.text, /Тихі години \(без звуку\): <b>вимкнено<\/b>/);

    // Trigger outage at 22:30 EEST -> 333333 gets silent alert, 444444 gets loud alert!
    tgCalls = [];
    advanceSec(60);
    await postEvent(env, { event: "on", reason: "outage", router: "Archer", ts: String(fakeNowSec) });
    const msg333 = tgCalls.find((c) => c.method === "sendMessage" && String(c.payload.chat_id) === "333333");
    const msg444 = tgCalls.find((c) => c.method === "sendMessage" && String(c.payload.chat_id) === "444444");
    assert.ok(msg333 && msg444, "both chats must receive outage alert");
    assert.equal(msg333.payload.disable_notification, true, "chat 333333 (22:00-07:00) must get silent alert at 22:31");
    assert.equal(Boolean(msg444.payload.disable_notification), false, "chat 444444 (/quiet off) must get loud alert");

    // Custom interval with en-dash + invalid format guard
    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: 444444 }, from: { id: 444444 }, text: "/quiet 22:15–06:45" } });
    assert.match(tgCalls[0].payload.text, /22:15–06:45/);

    tgCalls = [];
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: 444444 }, from: { id: 444444 }, text: "/quiet 99:00-07:00" } });
    assert.match(tgCalls[0].payload.text, /Невірний формат/);
    console.log("  [OK] 10. Per-chat /quiet presets, custom window, validation & per-recipient silent delivery");
  }

  // 11. Future NTP clock jump guard + scheduled() save-before-fetch race guard + Channel/Admin-DM scope
  {
    const kv = createMockKv();
    const channelId = "-100999999";
    const adminDmId = 555555;
    const env = createEnv(kv, {
      TARGET_CHAT_IDS: channelId,
      ALLOWED_CHAT_IDS: String(adminDmId),
      QUIET_HOURS: "",
      TIMEZONE: "Europe/Kyiv",
    });
    // 2025-04-10T09:30:00Z = 12:30 EEST
    fakeNowSec = Math.floor(Date.parse("2025-04-10T09:30:00Z") / 1000);

    // 11a: Far-future router ts (+1 year NTP jump) must NOT latch last_event_ts in the future, and oversized duration_sec is capped
    tgCalls = [];
    await postEvent(env, {
      event: "on",
      reason: "outage",
      profile: "aggressive",
      router: "Archer",
      ts: String(fakeNowSec + 86400 * 365),
    });
    assert.equal(tgCalls.length, 1, "outage with bad future router ts must still alert");
    const stAfterFuture = JSON.parse(kv.store.get("router_state"));
    assert.equal(stAfterFuture.last_event_ts, 0, "future router ts must be ignored instead of latching last_event_ts");
    assert.equal(stAfterFuture.outage_since, fakeNowSec, "future router ts must fall back outage_since to Worker nowSec");

    advanceSec(120);
    tgCalls = [];
    await postEvent(env, {
      event: "off",
      reason: "recovery",
      profile: "aggressive",
      router: "Archer",
      duration_sec: "99999999",
      ts: String(fakeNowSec),
    });
    assert.equal(tgCalls.length, 1, "normal recovery after bad future ts must NOT be dropped as stale");

    // Pre-poisoned future last_event_ts in KV self-heals on next valid event
    const poisoned = JSON.parse(kv.store.get("router_state"));
    poisoned.last_event_ts = 2500000000;
    await kv.put("router_state", JSON.stringify(poisoned));
    advanceSec(60);
    tgCalls = [];
    await postEvent(env, { event: "on", reason: "outage", profile: "aggressive", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 1, "pre-poisoned future last_event_ts must self-heal");
    assert.equal(JSON.parse(kv.store.get("router_state")).last_event_ts, fakeNowSec);

    // 11b: scheduled() must persist router_state to KV BEFORE executing Telegram HTTP calls
    advanceSec(700);
    let savedBeforeTelegramFetch = false;
    const prevFetch = globalThis.fetch;
    globalThis.fetch = async (url, opts) => {
      if (String(url).includes("/sendMessage")) {
        const snap = JSON.parse(kv.store.get("router_state") || "{}");
        savedBeforeTelegramFetch = snap.ups_offline === true;
      }
      return prevFetch(url, opts);
    };
    try {
      await worker.scheduled({}, env);
    } finally {
      globalThis.fetch = prevFetch;
    }
    assert.equal(savedBeforeTelegramFetch, true, "scheduled() must save router_state to KV before calling Telegram API");
    advanceSec(60);
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });

    // 11c: Admin DM (ALLOWED_CHAT_IDS) controls broadcast channel (TARGET_CHAT_IDS) quiet hours & mute scope
    advanceSec(10);
    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: adminDmId }, from: { id: adminDmId }, text: "/quiet 11:00-14:00" } });
    assert.match(tgCalls[0].payload.text, /11:00–14:00/);

    advanceSec(60);
    tgCalls = [];
    await postEvent(env, { event: "on", reason: "outage", router: "Archer", ts: String(fakeNowSec) });
    const chQuietMsg = tgCalls.find((c) => c.method === "sendMessage" && String(c.payload.chat_id) === channelId);
    assert.ok(chQuietMsg, "broadcast channel must receive outage alert");
    assert.equal(chQuietMsg.payload.disable_notification, true, "admin DM /quiet must apply silent hours to broadcast channel");

    // Admin mutes alerts from DM -> broadcast channel is muted
    advanceSec(10);
    await postTelegram(env, { message: { chat: { id: adminDmId }, from: { id: adminDmId }, text: "/notify" } });
    advanceSec(60);
    tgCalls = [];
    await postEvent(env, { event: "off", reason: "recovery", router: "Archer", duration_sec: "60", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 0, "admin DM /notify mute must silence broadcast channel");

    // Admin unmutes via callback button in DM -> broadcast channel receives next outage
    advanceSec(10);
    await postTelegram(env, {
      callback_query: {
        id: "cb_adm_unmute",
        from: { id: adminDmId },
        message: { message_id: 77, chat: { id: adminDmId } },
        data: "notify:toggle",
      },
    });
    advanceSec(60);
    tgCalls = [];
    await postEvent(env, { event: "on", reason: "outage", router: "Archer", ts: String(fakeNowSec) });
    assert.equal(tgCalls.length, 1, "admin DM notify:toggle unmute must restore broadcast channel alerts");
    console.log("  [OK] 11. Future NTP ts guard, scheduled() save-before-fetch & Channel/Admin-DM alert scope");
  }

  // 12. Per-chat Daily / Weekly / Monthly auto-report toggles (/reports, rep:d/w/m, targeted cron delivery)
  {
    const kv = createMockKv();
    const env = createEnv(kv, {
      TARGET_CHAT_IDS: "666666,777777",
      AUTO_DAILY_REPORT: "0",
      AUTO_WEEKLY_REPORT: "1",
      AUTO_MONTHLY_REPORT: "0",
      QUIET_HOURS: "",
      TIMEZONE: "Europe/Kyiv",
    });
    // Start tracking on Sun 2025-04-13 12:00 EEST (09:00Z)
    fakeNowSec = Math.floor(Date.parse("2025-04-13T09:00:00Z") / 1000);
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });

    // User 666666 runs /reports -> opens notify:menu showing default Weekly ON, Daily & Monthly OFF
    tgCalls = [];
    await postTelegram(env, { message: { chat: { id: 666666 }, from: { id: 666666 }, text: "/reports" } });
    assert.equal(tgCalls.length, 1);
    assert.match(tgCalls[0].payload.text, /Автозвіти: <b>Тиждень<\/b>/);
    const repRow = tgCalls[0].payload.reply_markup.inline_keyboard[1];
    assert.equal(repRow[0].callback_data, "rep:d");
    assert.equal(repRow[1].callback_data, "rep:w");
    assert.equal(repRow[2].callback_data, "rep:m");

    // User 666666 enables Daily (rep:d) and disables Weekly (rep:w)
    advanceSec(5);
    tgCalls = [];
    await postTelegram(env, {
      callback_query: {
        id: "cb_rep_d",
        from: { id: 666666 },
        message: { message_id: 21, chat: { id: 666666 } },
        data: "rep:d",
      },
    });
    assert.match(
      tgCalls.find((c) => c.method === "editMessageText").payload.text,
      /Автозвіти: <b>День, Тиждень<\/b>/
    );

    advanceSec(5);
    tgCalls = [];
    await postTelegram(env, {
      callback_query: {
        id: "cb_rep_w",
        from: { id: 666666 },
        message: { message_id: 21, chat: { id: 666666 } },
        data: "rep:w",
      },
    });
    assert.match(
      tgCalls.find((c) => c.method === "editMessageText").payload.text,
      /Автозвіти: <b>День<\/b>/
    );

    // Sun 2025-04-13 23:56 EEST (20:56Z): Daily report must deliver ONLY to 666666 (not 777777!)
    fakeNowSec = Math.floor(Date.parse("2025-04-13T20:56:00Z") / 1000);
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    tgCalls = [];
    await worker.scheduled({}, env);
    const dailySent = tgCalls.filter((c) => c.method === "sendMessage");
    assert.equal(dailySent.length, 1, "daily report must deliver only to the chat that enabled it");
    assert.equal(String(dailySent[0].payload.chat_id), "666666");
    assert.match(dailySent[0].payload.text, /Підсумок дня/);

    // Mon 2025-04-14 09:05 EEST (06:05Z): Weekly report must deliver ONLY to 777777 (not 666666!)
    fakeNowSec = Math.floor(Date.parse("2025-04-14T06:05:00Z") / 1000);
    await postHeartbeat(env, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    tgCalls = [];
    await worker.scheduled({}, env);
    const weeklySent = tgCalls.filter((c) => c.method === "sendMessage");
    assert.equal(weeklySent.length, 1, "weekly report must deliver only to chats with weekly enabled");
    assert.equal(String(weeklySent[0].payload.chat_id), "777777");
    assert.match(weeklySent[0].payload.text, /Тижневий звіт/);

    // Verify Admin DM (ALLOWED_CHAT_IDS) can enable Monthly report for broadcast channel (-100888888)
    const chKv = createMockKv();
    const chEnv = createEnv(chKv, {
      TARGET_CHAT_IDS: "-100888888",
      ALLOWED_CHAT_IDS: "888888",
      AUTO_DAILY_REPORT: "0",
      AUTO_WEEKLY_REPORT: "0",
      AUTO_MONTHLY_REPORT: "0",
      QUIET_HOURS: "",
      TIMEZONE: "Europe/Kyiv",
    });
    fakeNowSec = Math.floor(Date.parse("2025-04-20T10:00:00Z") / 1000);
    await postHeartbeat(chEnv, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    await postTelegram(chEnv, {
      callback_query: {
        id: "cb_ch_m",
        from: { id: 888888 },
        message: { message_id: 30, chat: { id: 888888 } },
        data: "rep:m",
      },
    });
    // Thu 2025-05-01 09:10 EEST (06:10Z): Monthly report delivers to channel -100888888
    fakeNowSec = Math.floor(Date.parse("2025-05-01T06:10:00Z") / 1000);
    await postHeartbeat(chEnv, { grid: "online", state: "NORMAL", override: "AUTO", router: "Archer" });
    tgCalls = [];
    await worker.scheduled({}, chEnv);
    const monthlySent = tgCalls.filter((c) => c.method === "sendMessage");
    assert.equal(monthlySent.length, 1, "admin DM rep:m must enable monthly report on broadcast channel");
    assert.equal(String(monthlySent[0].payload.chat_id), "-100888888");
    assert.match(monthlySent[0].payload.text, /Місячний звіт/);
    console.log("  [OK] 12. Per-chat Daily/Weekly/Monthly auto-report toggles (/reports, rep:d/w/m)");
  }

  console.log("ALL WORKER & DASHBOARD TESTS PASSED.");
}

try {
  await runTests();
} finally {
  Date.now = realDateNow;
}
