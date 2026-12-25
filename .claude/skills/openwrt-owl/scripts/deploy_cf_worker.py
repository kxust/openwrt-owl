#!/usr/bin/env python3
"""Zero-dependency Cloudflare Workers REST API deployer for openwrt-owl.

Deploys worker.js + dashboard.js (ES modules), creates/reuses the OWL_STATE KV
namespace, binds plaintext variables and encrypted secret_text secrets, enables
the workers.dev route, configures the */5 * * * * cron trigger, and verifies
Edge TLS + the HTTP 403 /dashboard HMAC guard.

Security model:
  - Uses Python 3 stdlib only (no Node.js, npm, or third-party packages).
  - Secrets are NEVER accepted as CLI arguments (prevents argv/history leaks).
    Pass them strictly via environment variables (in-memory process env):
      CF_API_TOKEN        (required: Cloudflare Scoped API Token with
                           "Edit Cloudflare Workers" permissions; delete after setup)
      TG_BOT_TOKEN        (required for full deploy)
      TARGET_CHAT_IDS     (required for full deploy, comma-separated numeric IDs)
      ROUTER_SECRET       (required for full deploy, >= 16 chars)
      TG_WEBHOOK_SECRET   (required for full deploy, >= 16 chars)
      ALLOWED_CHAT_IDS    (optional)
      ALLOWED_USER_IDS    (optional)
      TARGET_THREAD_ID    (optional, positive integer)
  - Strict TLS only (default system CA bundle) against api.cloudflare.com.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

CF_API_BASE = "https://api.cloudflare.com/client/v4"
WORKER_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
SUBDOMAIN_RE = re.compile(r"^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$")
ACCOUNT_ID_RE = re.compile(r"^[0-9a-f]{32}$")
BOT_TOKEN_RE = re.compile(r"^[0-9]{5,15}:[A-Za-z0-9_-]{20,}$")
CHAT_ID_RE = re.compile(r"^-?[0-9]+$")
QUIET_RE = re.compile(r"^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$")
TZ_RE = re.compile(r"^[A-Za-z0-9_+./-]{1,64}$")
CRON_EXPR = "*/5 * * * *"


def fail(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    raise SystemExit(1)


def clean_secret_env(name: str, required: bool = False) -> str:
    val = os.environ.get(name, "").strip()
    if not val:
        if required:
            fail(f"Missing required environment variable: {name}")
        return ""
    if "\r" in val or "\n" in val:
        fail(f"{name} must be a single line (no newlines)")
    if "<" in val or ">" in val:
        fail(
            f"{name} contains angle brackets ('<' or '>'). "
            f"Remove placeholder brackets and provide the raw value only."
        )
    return val


def normalize_id_list(name: str, raw: str, allow_none_keyword: bool = False) -> str:
    if not raw:
        return ""
    low = raw.strip().lower()
    if allow_none_keyword and low in ("none", "off"):
        return low
    parts = [p.strip() for p in re.split(r"[\s,]+", raw) if p.strip()]
    if not parts:
        fail(f"{name} must contain at least one numeric Telegram ID")
    for p in parts:
        if not CHAT_ID_RE.fullmatch(p):
            fail(f"Invalid numeric Telegram ID in {name}: {p!r} (expected digits with optional leading '-')")
    # Preserve order while deduplicating
    seen: set[str] = set()
    uniq: list[str] = []
    for p in parts:
        if p not in seen:
            seen.add(p)
            uniq.append(p)
    return ",".join(uniq)


def validate_inputs(args: argparse.Namespace) -> dict[str, object]:
    if not WORKER_NAME_RE.fullmatch(args.worker_name):
        fail(f"Invalid --worker-name {args.worker_name!r} (lowercase letters, digits, hyphens, max 63 chars)")
    if args.subdomain and not SUBDOMAIN_RE.fullmatch(args.subdomain):
        fail(f"Invalid --subdomain {args.subdomain!r} (lowercase letters, digits, hyphens, 3-63 chars)")
    if args.account_id and not ACCOUNT_ID_RE.fullmatch(args.account_id):
        fail(f"Invalid --account-id {args.account_id!r} (expected 32 lowercase hex characters)")
    if args.lang not in ("en", "uk"):
        fail("--lang must be 'en' or 'uk'")
    if not TZ_RE.fullmatch(args.timezone):
        fail(f"Invalid --timezone {args.timezone!r}")
    quiet = args.quiet_hours.strip().replace("\u2013", "-").replace("\u2014", "-")
    if quiet and not QUIET_RE.fullmatch(quiet):
        fail(f"Invalid --quiet-hours {args.quiet_hours!r} (expected HH:MM-HH:MM or empty)")
    for flag, val in (("daily", args.daily), ("weekly", args.weekly), ("monthly", args.monthly)):
        if val not in ("0", "1"):
            fail(f"--{flag} must be '0' or '1'")
    if not (180 <= args.heartbeat_timeout <= 86400):
        fail("--heartbeat-timeout must be between 180 and 86400 seconds")
    if not (300 <= args.dashboard_ttl <= 604800):
        fail("--dashboard-ttl must be between 300 and 604800 seconds")

    cf_token = clean_secret_env("CF_API_TOKEN", required=not args.dry_run)
    secrets_map: dict[str, str] = {}
    if not args.update_code_only:
        bot_tok = clean_secret_env("TG_BOT_TOKEN", required=True)
        if not BOT_TOKEN_RE.fullmatch(bot_tok):
            fail("Invalid TG_BOT_TOKEN format (expected '<digits>:<token>' from @BotFather)")
        router_sec = clean_secret_env("ROUTER_SECRET", required=True)
        if len(router_sec) < 16 or any(ch.isspace() for ch in router_sec):
            fail("ROUTER_SECRET must be at least 16 non-whitespace characters")
        wh_sec = clean_secret_env("TG_WEBHOOK_SECRET", required=True)
        if len(wh_sec) < 16 or any(ch.isspace() for ch in wh_sec):
            fail("TG_WEBHOOK_SECRET must be at least 16 non-whitespace characters")
        target_ids = normalize_id_list("TARGET_CHAT_IDS", clean_secret_env("TARGET_CHAT_IDS", required=True))

        secrets_map = {
            "TG_BOT_TOKEN": bot_tok,
            "TG_WEBHOOK_SECRET": wh_sec,
            "ROUTER_SECRET": router_sec,
            "TARGET_CHAT_IDS": target_ids,
        }
        allowed_chats = clean_secret_env("ALLOWED_CHAT_IDS", required=False)
        if allowed_chats:
            secrets_map["ALLOWED_CHAT_IDS"] = normalize_id_list("ALLOWED_CHAT_IDS", allowed_chats, allow_none_keyword=True)
        allowed_users = clean_secret_env("ALLOWED_USER_IDS", required=False)
        if allowed_users:
            secrets_map["ALLOWED_USER_IDS"] = normalize_id_list("ALLOWED_USER_IDS", allowed_users)
        thread_id = clean_secret_env("TARGET_THREAD_ID", required=False)
        if thread_id:
            if not re.fullmatch(r"[0-9]+", thread_id) or int(thread_id) <= 0:
                fail("TARGET_THREAD_ID must be a positive integer")
            secrets_map["TARGET_THREAD_ID"] = thread_id

    plain_vars = {
        "NOTIFY_LANG": args.lang,
        "HEARTBEAT_TIMEOUT_SEC": str(args.heartbeat_timeout),
        "TIMEZONE": args.timezone,
        "QUIET_HOURS": quiet,
        "AUTO_DAILY_REPORT": args.daily,
        "AUTO_WEEKLY_REPORT": args.weekly,
        "AUTO_MONTHLY_REPORT": args.monthly,
        "DASHBOARD_TTL_SEC": str(args.dashboard_ttl),
    }

    return {
        "cf_token": cf_token,
        "secrets": secrets_map,
        "plain_vars": plain_vars,
    }


def cf_request(
    method: str,
    path: str,
    cf_token: str,
    body: bytes | None = None,
    content_type: str = "application/json",
    allow_http_errors: tuple[int, ...] = (),
) -> tuple[int, dict]:
    if not path.startswith("/"):
        fail(f"Internal error: invalid API path {path!r}")
    url = f"{CF_API_BASE}{path}"
    headers = {
        "Authorization": f"Bearer {cf_token}",
        "User-Agent": "openwrt-owl-deployer/1.0",
    }
    if body is not None:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=25, context=ctx) as resp:
            status = resp.status
            raw = resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        status = exc.code
        raw = exc.read().decode("utf-8", errors="replace")
        if status not in allow_http_errors:
            try:
                parsed = json.loads(raw)
                errs = parsed.get("errors") or []
                err_txt = "; ".join(f"[{e.get('code')}] {e.get('message')}" for e in errs) if errs else raw[:300]
            except Exception:
                err_txt = raw[:300]
            fail(f"Cloudflare API {method} {path} returned HTTP {status}: {err_txt}")
    except urllib.error.URLError as exc:
        fail(f"Network/TLS error calling Cloudflare API {path}: {exc.reason}")

    try:
        data = json.loads(raw) if raw else {}
    except json.JSONDecodeError:
        fail(f"Unexpected non-JSON response from Cloudflare API {path} (HTTP {status})")
    if status not in allow_http_errors and not data.get("success", False):
        errs = data.get("errors") or []
        err_txt = "; ".join(f"[{e.get('code')}] {e.get('message')}" for e in errs) if errs else str(data)[:300]
        fail(f"Cloudflare API {method} {path} failed: {err_txt}")
    return status, data


def build_multipart_worker_payload(
    worker_js: bytes,
    dashboard_js: bytes,
    kv_namespace_id: str | None,
    plain_vars: dict[str, str],
    secrets_map: dict[str, str],
    update_code_only: bool,
) -> tuple[bytes, str]:
    metadata: dict[str, object] = {
        "main_module": "worker.js",
        "compatibility_date": "2024-11-01",
    }
    if update_code_only:
        metadata["keep_bindings"] = ["kv_namespace", "plain_text", "secret_text"]
    else:
        bindings: list[dict[str, str]] = []
        if kv_namespace_id:
            bindings.append({"type": "kv_namespace", "name": "OWL_STATE", "namespace_id": kv_namespace_id})
        for k, v in plain_vars.items():
            bindings.append({"type": "plain_text", "name": k, "text": v})
        for k, v in secrets_map.items():
            bindings.append({"type": "secret_text", "name": k, "text": v})
        metadata["bindings"] = bindings

    boundary = f"----OwlBoundary{uuid.uuid4().hex}"
    parts: list[bytes] = []

    def add_part(name: str, filename: str | None, ctype: str, content: bytes) -> None:
        disp = f'form-data; name="{name}"'
        if filename:
            disp += f'; filename="{filename}"'
        header = (
            f"--{boundary}\r\n"
            f"Content-Disposition: {disp}\r\n"
            f"Content-Type: {ctype}\r\n\r\n"
        ).encode("utf-8")
        parts.append(header + content + b"\r\n")

    add_part("metadata", None, "application/json", json.dumps(metadata, separators=(",", ":")).encode("utf-8"))
    add_part("worker.js", "worker.js", "application/javascript+module", worker_js)
    add_part("dashboard.js", "dashboard.js", "application/javascript+module", dashboard_js)
    parts.append(f"--{boundary}--\r\n".encode("utf-8"))
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


def resolve_account_id(cf_token: str, explicit_id: str) -> str:
    if explicit_id:
        return explicit_id
    _, data = cf_request("GET", "/accounts?per_page=50", cf_token)
    accounts = data.get("result") or []
    if not accounts:
        fail("No Cloudflare accounts found for this API token (ensure 'Account Settings: Read' or 'Edit Cloudflare Workers' template was used)")
    if len(accounts) == 1:
        return str(accounts[0]["id"])
    listing = ", ".join(f"{a.get('name', '?')} ({a.get('id')})" for a in accounts)
    fail(f"Multiple Cloudflare accounts found; pass --account-id <id>. Available: {listing}")
    return ""


def ensure_subdomain(cf_token: str, account_id: str, desired_subdomain: str) -> str:
    status, data = cf_request(
        "GET",
        f"/accounts/{account_id}/workers/subdomain",
        cf_token,
        allow_http_errors=(404,),
    )
    current = str((data.get("result") or {}).get("subdomain") or "").strip().lower() if status == 200 else ""
    if desired_subdomain:
        if current and current != desired_subdomain:
            fail(
                f"Account already has workers.dev subdomain '{current}'. Cloudflare's public API only supports "
                f"creating an initial subdomain and returns HTTP 409 (10036) when renaming an existing one. "
                f"Omit --subdomain to keep '{current}', or rename it manually first in Cloudflare Dashboard "
                f"(Workers & Pages -> Account details -> Subdomain -> Change; note this changes URLs for all Workers on the account)."
            )
        if not current:
            cf_request(
                "PUT",
                f"/accounts/{account_id}/workers/subdomain",
                cf_token,
                body=json.dumps({"subdomain": desired_subdomain}).encode("utf-8"),
            )
            return desired_subdomain
        return current
    if current:
        return current
    fail(
        "This Cloudflare account does not have a workers.dev subdomain yet. "
        "Re-run with --subdomain <neutral-name> (e.g. --subdomain home-power-owl) to register one."
    )
    return ""


def ensure_kv_namespace(cf_token: str, account_id: str, title: str) -> str:
    _, data = cf_request("GET", f"/accounts/{account_id}/storage/kv/namespaces?per_page=100", cf_token)
    for ns in data.get("result") or []:
        if ns.get("title") == title and ns.get("id"):
            return str(ns["id"])
    _, created = cf_request(
        "POST",
        f"/accounts/{account_id}/storage/kv/namespaces",
        cf_token,
        body=json.dumps({"title": title}).encode("utf-8"),
    )
    ns_id = str((created.get("result") or {}).get("id") or "")
    if not ns_id:
        fail(f"Failed to create KV namespace {title!r}")
    return ns_id


def wait_for_tls_403(worker_url: str, max_wait_sec: int) -> bool:
    test_url = f"{worker_url}/dashboard?exp=1&sig=deadbeef"
    deadline = time.monotonic() + max(0, max_wait_sec)
    ctx = ssl.create_default_context()
    while True:
        req = urllib.request.Request(test_url, method="GET", headers={"User-Agent": "openwrt-owl-deployer/1.0"})
        try:
            with urllib.request.urlopen(req, timeout=10, context=ctx) as resp:
                # Unexpected 200 on invalid sig would indicate misconfiguration
                if resp.status == 403:
                    return True
        except urllib.error.HTTPError as exc:
            if exc.code == 403:
                return True
        except (urllib.error.URLError, ssl.SSLError, OSError):
            pass
        if time.monotonic() >= deadline:
            return False
        time.sleep(5)


def main() -> int:
    skill_dir = Path(__file__).resolve().parent.parent
    default_tpl_dir = skill_dir / "templates" / "cloudflare-worker"

    parser = argparse.ArgumentParser(
        description="Deploy openwrt-owl Cloudflare Worker via Cloudflare REST API (no Node.js required)."
    )
    parser.add_argument("--template-dir", default=str(default_tpl_dir), help="Path to worker.js & dashboard.js directory")
    parser.add_argument("--worker-name", default="owl-notify", help="Cloudflare Worker script name (default: owl-notify)")
    parser.add_argument("--kv-title", default="OWL_STATE", help="KV namespace title (default: OWL_STATE)")
    parser.add_argument("--account-id", default="", help="Optional 32-hex Cloudflare Account ID (auto-detected if single account)")
    parser.add_argument("--subdomain", default="", help="Optional workers.dev subdomain to register on a brand-new account that has no subdomain yet (existing subdomains can only be renamed in the Cloudflare Dashboard)")
    parser.add_argument("--lang", default="en", choices=("en", "uk"), help="Bot & dashboard language (default: en)")
    parser.add_argument("--timezone", default="UTC", help="IANA timezone (e.g. Europe/Kyiv)")
    parser.add_argument("--quiet-hours", default="", help="Default silent window HH:MM-HH:MM (e.g. 23:00-07:00)")
    parser.add_argument("--daily", default="1", choices=("0", "1"), help="Default AUTO_DAILY_REPORT (0|1)")
    parser.add_argument("--weekly", default="1", choices=("0", "1"), help="Default AUTO_WEEKLY_REPORT (0|1)")
    parser.add_argument("--monthly", default="1", choices=("0", "1"), help="Default AUTO_MONTHLY_REPORT (0|1)")
    parser.add_argument("--heartbeat-timeout", type=int, default=660, help="UPS/WAN offline threshold in seconds (default: 660)")
    parser.add_argument("--dashboard-ttl", type=int, default=86400, help="Signed dashboard link lifetime in seconds (default: 86400)")
    parser.add_argument("--update-code-only", action="store_true", help="Upload updated worker.js & dashboard.js while keeping existing KV/vars/secrets")
    parser.add_argument("--wait-tls", type=int, default=120, help="Seconds to wait for workers.dev Edge TLS + 403 verification (0 to skip)")
    parser.add_argument("--dry-run", action="store_true", help="Validate inputs and build multipart payload without calling Cloudflare API")
    args = parser.parse_args()

    cfg = validate_inputs(args)
    tpl_dir = Path(args.template_dir)
    worker_path = tpl_dir / "worker.js"
    dash_path = tpl_dir / "dashboard.js"
    if not worker_path.is_file() or not dash_path.is_file():
        fail(f"Missing worker.js or dashboard.js in {tpl_dir}")
    worker_js = worker_path.read_bytes()
    dashboard_js = dash_path.read_bytes()

    if args.dry_run:
        payload, ctype = build_multipart_worker_payload(
            worker_js,
            dashboard_js,
            kv_namespace_id="0" * 32 if not args.update_code_only else None,
            plain_vars=cfg["plain_vars"],  # type: ignore[arg-type]
            secrets_map=cfg["secrets"],  # type: ignore[arg-type]
            update_code_only=args.update_code_only,
        )
        print(
            f"DRY_RUN_OK worker={args.worker_name} bytes={len(payload)} "
            f"update_code_only={int(args.update_code_only)} "
            f"plain_vars={len(cfg['plain_vars'])} secrets={len(cfg['secrets'])} "  # type: ignore[arg-type]
            f"boundary_ok={int('boundary=' in ctype)}"
        )
        return 0

    cf_token = str(cfg["cf_token"])
    account_id = resolve_account_id(cf_token, args.account_id)
    subdomain = ensure_subdomain(cf_token, account_id, args.subdomain)
    kv_id = None if args.update_code_only else ensure_kv_namespace(cf_token, account_id, args.kv_title)

    payload, ctype = build_multipart_worker_payload(
        worker_js,
        dashboard_js,
        kv_namespace_id=kv_id,
        plain_vars=cfg["plain_vars"],  # type: ignore[arg-type]
        secrets_map=cfg["secrets"],  # type: ignore[arg-type]
        update_code_only=args.update_code_only,
    )
    cf_request(
        "PUT",
        f"/accounts/{account_id}/workers/scripts/{args.worker_name}",
        cf_token,
        body=payload,
        content_type=ctype,
    )
    cf_request(
        "POST",
        f"/accounts/{account_id}/workers/scripts/{args.worker_name}/subdomain",
        cf_token,
        body=json.dumps({"enabled": True}).encode("utf-8"),
    )
    if not args.update_code_only:
        cf_request(
            "PUT",
            f"/accounts/{account_id}/workers/scripts/{args.worker_name}/schedules",
            cf_token,
            body=json.dumps([{"cron": CRON_EXPR}]).encode("utf-8"),
        )

    worker_url = f"https://{args.worker_name}.{subdomain}.workers.dev"
    tls_ok = True
    if args.wait_tls > 0:
        tls_ok = wait_for_tls_403(worker_url, args.wait_tls)

    print(f"ACCOUNT_ID={account_id}")
    if kv_id:
        print(f"KV_NAMESPACE_ID={kv_id}")
    print(f"WORKER_URL={worker_url}")
    print(f"TLS_403_OK={1 if tls_ok else 0}")
    if not tls_ok:
        print(
            "WARN: Worker deployed, but Edge TLS certificate is still propagating "
            "(normal for 1-3 minutes after subdomain creation/rename). Re-check shortly.",
            file=sys.stderr,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
