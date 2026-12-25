#!/usr/bin/env python3
"""Static validation and normalization check for openwrt-owl (OpenWrt Low-power) repo."""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent

LF_EXTS = {".sh", ".md", ".uci", ".init", ".button", ".yml", ".yaml", ".py", ".js", ".mjs", ".toml"}
LF_NAMES = {"owl", "owld", "wps", ".gitattributes", ".gitignore", "LICENSE"}

SHELL_SCRIPTS = [
    ROOT / "openwrt/usr/sbin/owld",
    ROOT / "openwrt/etc/init.d/owl",
    ROOT / "openwrt/etc/rc.button/wps",
    ROOT / "openwrt/install.sh",
    ROOT / "openwrt/examples/owl-on.sh",
    ROOT / "openwrt/examples/owl-off.sh",
    ROOT / "openwrt/examples/owl-notify.sh",
    ROOT / ".agents/skills/openwrt-owl/scripts/probe_router.sh",
    ROOT / "tests/run_tests.sh",
]

BASHISM_PATTERNS = [
    (re.compile(r"(^|[\s;|&(])\[\["), "double-bracket [[ ... ]]"),
    (re.compile(r"(^|[\s;|&])function\s+\w+"), "bash 'function' keyword"),
    (re.compile(r"(^|[\s;|&])source\s+"), "bash 'source' builtin (use '.')"),
    (re.compile(r"\becho\s+-e\b"), "non-portable 'echo -e' (use printf)"),
    (re.compile(r"<<<"), "here-string <<<"),
    (re.compile(r"<\("), "process substitution <("),
    (re.compile(r"&>"), "bash redirect &>"),
    (re.compile(r"\bdeclare\b|\btypeset\b"), "bash declare/typeset"),
    (re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*,,\}"), "bash lowercase expansion"),
]

ASSET_PAIRS = [
    (ROOT / "openwrt/usr/sbin/owld", ROOT / ".agents/skills/openwrt-owl/assets/owld"),
    (ROOT / "openwrt/etc/init.d/owl", ROOT / ".agents/skills/openwrt-owl/assets/owl.init"),
    (ROOT / "openwrt/etc/config/owl", ROOT / ".agents/skills/openwrt-owl/assets/owl.uci"),
    (ROOT / "openwrt/etc/rc.button/wps", ROOT / ".agents/skills/openwrt-owl/assets/wps.button"),
    (ROOT / "openwrt/install.sh", ROOT / ".agents/skills/openwrt-owl/assets/install.sh"),
    (ROOT / "openwrt/examples/owl-notify.sh", ROOT / ".agents/skills/openwrt-owl/assets/owl-notify.sh"),
]


def check_and_fix_lf() -> list[str]:
    fixed = []
    for path in ROOT.rglob("*"):
        if not path.is_file():
            continue
        if ".git" in path.parts:
            continue
        if path.suffix in LF_EXTS or path.name in LF_NAMES:
            raw = path.read_bytes()
            if b"\r\n" in raw:
                path.write_bytes(raw.replace(b"\r\n", b"\n"))
                fixed.append(str(path.relative_to(ROOT)))
    return fixed


def check_bashisms(errors: list[str]) -> None:
    for script in SHELL_SCRIPTS:
        if not script.exists():
            errors.append(f"Missing shell script: {script.relative_to(ROOT)}")
            continue
        lines = script.read_text(encoding="utf-8").splitlines()
        in_awk = False
        for idx, line in enumerate(lines, 1):
            stripped = line.strip()
            if stripped in ("cat <<'REMOTE_EOF'", "REMOTE_EOF"):
                continue
            if "awk " in line and "'" in line and line.count("'") % 2 == 1:
                in_awk = True
                continue
            if in_awk:
                if "'" in line:
                    in_awk = False
                continue
            if stripped.startswith("#"):
                continue
            # Remove quoted strings for keyword scans like 'source ' inside echo "..."
            unquoted = re.sub(r'"[^"]*"|\'[^\']*\'', '""', line)
            for pat, desc in BASHISM_PATTERNS:
                if pat.search(unquoted):
                    errors.append(f"{script.relative_to(ROOT)}:{idx}: potential bashism ({desc}): {stripped}")


def check_skill(errors: list[str]) -> None:
    skill_dir = ROOT / ".agents/skills/openwrt-owl"
    skill_md = skill_dir / "SKILL.md"
    if not skill_md.exists():
        errors.append("Missing SKILL.md")
        return
    text = skill_md.read_text(encoding="utf-8")
    lines = text.splitlines()
    if len(lines) >= 500:
        errors.append(f"SKILL.md too long: {len(lines)} lines (>= 500)")

    m = re.match(r"^---\n(.*?)\n---\n", text, flags=re.DOTALL)
    if not m:
        errors.append("SKILL.md missing YAML frontmatter")
        return
    fm = {}
    for line_no, line in enumerate(m.group(1).splitlines(), 1):
        if ":" in line and not line.startswith(" "):
            k, v = line.split(":", 1)
            v_raw = v.strip()
            if v_raw and not (
                (v_raw.startswith('"') and v_raw.endswith('"'))
                or (v_raw.startswith("'") and v_raw.endswith("'"))
            ) and re.search(r":(?:\s|$)", v_raw):
                errors.append(f"SKILL.md YAML line {line_no}: unquoted scalar contains ':' ({k.strip()})")
            fm[k.strip()] = v_raw.strip('"').strip("'")
    try:
        import yaml  # type: ignore
        yaml.safe_load(m.group(1))
    except ImportError:
        pass
    except Exception as exc:
        errors.append(f"SKILL.md YAML parse error: {exc}")

    name = fm.get("name", "")
    desc = fm.get("description", "")
    if name != skill_dir.name:
        errors.append(f"SKILL.md name '{name}' != directory '{skill_dir.name}'")
    if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name) or len(name) > 64:
        errors.append(f"Invalid SKILL.md name format: '{name}'")
    if not desc or len(desc) > 200:
        errors.append(f"SKILL.md description length {len(desc)} (must be 1..200)")

    # Verify relative markdown links resolve inside skill_dir
    for link in re.findall(r"\[[^\]]+\]\((\./[^)]+)\)", text):
        target = (skill_dir / link).resolve()
        if not target.exists():
            errors.append(f"SKILL.md broken link: {link}")

    # Verify asset parity
    for src, dst in ASSET_PAIRS:
        if not src.exists() or not dst.exists():
            errors.append(f"Missing asset pair: {src} vs {dst}")
        elif src.read_bytes() != dst.read_bytes():
            errors.append(f"Asset mismatch: {src.relative_to(ROOT)} != {dst.relative_to(ROOT)}")

    # Verify .claude mirror parity
    claude_dir = ROOT / ".claude/skills/openwrt-owl"
    if not claude_dir.exists():
        errors.append("Missing .claude/skills/openwrt-owl mirror")
        return
    src_files = {p.relative_to(skill_dir): p.read_bytes() for p in skill_dir.rglob("*") if p.is_file()}
    dst_files = {p.relative_to(claude_dir): p.read_bytes() for p in claude_dir.rglob("*") if p.is_file()}
    if src_files.keys() != dst_files.keys():
        errors.append(f"Skill mirror file list mismatch: {set(src_files) ^ set(dst_files)}")
    for rel in src_files:
        if rel in dst_files and src_files[rel] != dst_files[rel]:
            errors.append(f"Skill mirror content mismatch: {rel}")


def check_sizes(errors: list[str]) -> None:
    total = 0
    for p in (ROOT / "openwrt").rglob("*"):
        if p.is_file():
            total += p.stat().st_size
    if total > 100 * 1024:
        errors.append(f"openwrt/ total size too large for 8 MiB flash: {total} bytes")
    print(f"[check_repo] openwrt/ total size = {total} bytes ({total / 1024:.1f} KiB)")


def check_cf_deployer(errors: list[str]) -> None:
    import os
    import subprocess

    script = ROOT / ".agents/skills/openwrt-owl/scripts/deploy_cf_worker.py"
    if not script.is_file():
        errors.append(f"Missing Cloudflare deployer script: {script.relative_to(ROOT)}")
        return
    base_env = {
        **os.environ,
        "PYTHONDONTWRITEBYTECODE": "1",
        "TG_BOT_TOKEN": "123456789:AABBccddEEFFgghhIIJJkkLLmmNNooPP",
        "TARGET_CHAT_IDS": "111111, 222222",
        "ROUTER_SECRET": "a" * 32,
        "TG_WEBHOOK_SECRET": "b" * 32,
    }
    res = subprocess.run(
        [
            sys.executable,
            "-B",
            str(script),
            "--dry-run",
            "--worker-name",
            "owl-notify",
            "--lang",
            "uk",
            "--timezone",
            "Europe/Kyiv",
            "--quiet-hours",
            "23:00-07:00",
            "--daily",
            "0",
            "--weekly",
            "1",
            "--monthly",
            "0",
        ],
        env=base_env,
        capture_output=True,
        text=True,
    )
    if res.returncode != 0 or "DRY_RUN_OK" not in res.stdout:
        errors.append(f"deploy_cf_worker.py --dry-run failed: {res.stderr or res.stdout}")
        return
    bad_env = {**base_env, "TARGET_CHAT_IDS": "<111111,222222>"}
    bad_res = subprocess.run(
        [sys.executable, str(script), "--dry-run"],
        env=bad_env,
        capture_output=True,
        text=True,
    )
    if bad_res.returncode == 0:
        errors.append("deploy_cf_worker.py must reject angle brackets (<...>) in TARGET_CHAT_IDS")
    upd_res = subprocess.run(
        [sys.executable, str(script), "--dry-run", "--update-code-only"],
        env=os.environ,
        capture_output=True,
        text=True,
    )
    if upd_res.returncode != 0 or "update_code_only=1" not in upd_res.stdout:
        errors.append(f"deploy_cf_worker.py --update-code-only --dry-run failed: {upd_res.stderr or upd_res.stdout}")

    # Verify ensure_subdomain refuses calling PUT on an existing account subdomain (Cloudflare public API returns 409 / 10036)
    sub_check = subprocess.run(
        [
            sys.executable,
            "-B",
            "-c",
            (
                "import sys; sys.path.insert(0, r'" + str(script.parent) + "'); "
                "import deploy_cf_worker as d; "
                "d.cf_request = lambda m, p, t, **kw: (200, {'success': True, 'result': {'subdomain': 'existing-sub'}}); "
                "d.ensure_subdomain('tok', 'a'*32, 'new-sub')"
            ),
        ],
        capture_output=True,
        text=True,
    )
    if sub_check.returncode == 0 or "Cloudflare Dashboard" not in sub_check.stderr:
        errors.append("deploy_cf_worker.py ensure_subdomain must refuse renaming existing subdomain and point to Cloudflare Dashboard")


def main() -> int:
    fixed = check_and_fix_lf()
    if fixed:
        print(f"[check_repo] Normalized CRLF -> LF in {len(fixed)} file(s): {', '.join(fixed)}")

    errors: list[str] = []
    check_bashisms(errors)
    check_skill(errors)
    check_sizes(errors)
    check_cf_deployer(errors)

    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        return 1
    print("[check_repo] All static, LF, parity, bashism, and skill checks PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
