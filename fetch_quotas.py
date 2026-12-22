#!/usr/bin/env python3
"""
T3 Quota HUD - Live multi-provider quota collector (Claude, ChatGPT/Codex, Gemini/Antigravity).

Data sources (all official CLI interfaces, zero T3 Code modification):
- ChatGPT (Codex): `codex app-server` JSON-RPC `account/rateLimits/read` (fallback: ~/.codex rollout logs)
- Claude (Claude Code): `claude -p "/usage" --output-format json --max-turns 1` (fallback: statusLine cache)
- Gemini (Antigravity): `agy usage --output-format json` / `agy -p "/usage" --output-format json`
"""

import argparse
import concurrent.futures
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

HUD_DIR = Path.home() / ".t3-quota-hud"
CLAUDE_CACHE = HUD_DIR / "claude-limits.json"
GEMINI_CACHE = HUD_DIR / "gemini-limits.json"
SNAPSHOT_CACHE = HUD_DIR / "last-snapshot.json"

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def clamp_pct(val):
    if val is None:
        return None
    try:
        return max(0, min(100, int(round(float(val)))))
    except (TypeError, ValueError):
        return None


def parse_timestamp(val):
    if val is None:
        return None
    if isinstance(val, (int, float)):
        return int(val / 1000) if val > 10_000_000_000 else int(val)
    if isinstance(val, str):
        s = val.strip()
        if not s:
            return None
        if s.isdigit():
            n = int(s)
            return int(n / 1000) if n > 10_000_000_000 else n
        try:
            from datetime import datetime
            dt = datetime.fromisoformat(s.replace("Z", "+00:00"))
            return int(dt.timestamp())
        except Exception:
            return None
    return None


def apply_reset_check(remaining_pct, resets_at, now_ts):
    if remaining_pct is None:
        return None, False
    if resets_at is not None and now_ts >= resets_at:
        return 100, True
    return remaining_pct, False


# ---------------------------------------------------------------------------
# 1. ChatGPT (Codex) - Official `codex app-server` JSON-RPC + rollout fallback
# ---------------------------------------------------------------------------
def _fetch_codex_live(now_ts):
    codex_bin = shutil.which("codex")
    if not codex_bin:
        return None

    proc = None
    try:
        proc = subprocess.Popen(
            [codex_bin, "app-server"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=NO_WINDOW,
        )

        # Initialize handshake
        proc.stdin.write(json.dumps({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"clientInfo": {"name": "t3-quota-hud", "version": "1.1.0"}},
        }) + "\n")
        proc.stdin.flush()

        # Read initialize response (skip any early notifications)
        deadline = time.time() + 10.0
        while time.time() < deadline:
            line = proc.stdout.readline()
            if not line:
                return None
            try:
                msg = json.loads(line)
            except Exception:
                continue
            if msg.get("id") == 1:
                break

        proc.stdin.write(json.dumps({
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": {},
        }) + "\n")
        proc.stdin.write(json.dumps({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "account/rateLimits/read",
            "params": {},
        }) + "\n")
        proc.stdin.flush()

        result = None
        while time.time() < deadline:
            line = proc.stdout.readline()
            if not line:
                break
            try:
                msg = json.loads(line)
            except Exception:
                continue
            if msg.get("id") == 2:
                result = msg.get("result")
                break

        if not isinstance(result, dict):
            return None

        rl = result.get("rateLimits")
        if not isinstance(rl, dict):
            by_id = result.get("rateLimitsByLimitId") or {}
            rl = by_id.get("codex") or next(iter(by_id.values()), None)
        if not isinstance(rl, dict):
            return None

        primary = rl.get("primary") or {}
        secondary = rl.get("secondary") or {}

        h5_used = primary.get("usedPercent")
        if h5_used is None:
            h5_used = primary.get("used_percent")
        h5_reset = parse_timestamp(primary.get("resetsAt") or primary.get("resets_at"))
        h5_rem = clamp_pct(100.0 - float(h5_used)) if h5_used is not None else None
        h5_rem, h5_exp = apply_reset_check(h5_rem, h5_reset, now_ts)

        wk_used = secondary.get("usedPercent")
        if wk_used is None:
            wk_used = secondary.get("used_percent")
        wk_reset = parse_timestamp(secondary.get("resetsAt") or secondary.get("resets_at"))
        wk_rem = clamp_pct(100.0 - float(wk_used)) if wk_used is not None else None
        wk_rem, wk_exp = apply_reset_check(wk_rem, wk_reset, now_ts)

        plan = rl.get("planType") or rl.get("plan_type") or ""
        note = f"Codex ライブ取得 ({plan})" if plan else "Codex ライブ取得"

        return {
            "status": "ok",
            "source": "codex-app-server",
            "h5Remaining": h5_rem,
            "h5ResetsAt": None if h5_exp else h5_reset,
            "h5ResetText": None,
            "wkRemaining": wk_rem,
            "wkResetsAt": None if wk_exp else wk_reset,
            "wkResetText": None,
            "recordedAt": now_ts,
            "note": note,
        }
    except Exception:
        return None
    finally:
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=2)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass


def _read_codex_rollout_fallback(now_ts):
    codex_dir = Path.home() / ".codex"
    patterns = [
        str(codex_dir / "sessions" / "*" / "*" / "*" / "rollout-*.jsonl"),
        str(codex_dir / "archived_sessions" / "rollout-*.jsonl"),
    ]
    files = []
    for pat in patterns:
        files.extend(glob.glob(pat))

    if not files:
        return {
            "status": "unconfigured",
            "source": "codex-rollout",
            "h5Remaining": None,
            "h5ResetsAt": None,
            "h5ResetText": None,
            "wkRemaining": None,
            "wkResetsAt": None,
            "wkResetText": None,
            "note": "codex CLI / ログが見つかりません",
        }

    files.sort(key=lambda p: os.path.getmtime(p), reverse=True)
    for fpath in files[:15]:
        file_rl = None
        try:
            with open(fpath, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    if '"rate_limits"' not in line:
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    rl = (obj.get("payload") or {}).get("rate_limits") if isinstance(obj.get("payload"), dict) else obj.get("rate_limits")
                    if not isinstance(rl, dict):
                        continue
                    if str(rl.get("limit_id") or "").startswith("codex_"):
                        continue
                    if rl.get("primary") or rl.get("secondary"):
                        file_rl = rl
        except OSError:
            continue
        if file_rl:
            primary = file_rl.get("primary") or {}
            secondary = file_rl.get("secondary") or {}
            h5_used = primary.get("used_percent")
            h5_reset = parse_timestamp(primary.get("resets_at"))
            h5_rem = clamp_pct(100.0 - float(h5_used)) if h5_used is not None else None
            h5_rem, h5_exp = apply_reset_check(h5_rem, h5_reset, now_ts)

            wk_used = secondary.get("used_percent")
            wk_reset = parse_timestamp(secondary.get("resets_at"))
            wk_rem = clamp_pct(100.0 - float(wk_used)) if wk_used is not None else None
            wk_rem, wk_exp = apply_reset_check(wk_rem, wk_reset, now_ts)
            return {
                "status": "ok",
                "source": "codex-rollout",
                "h5Remaining": h5_rem,
                "h5ResetsAt": None if h5_exp else h5_reset,
                "h5ResetText": None,
                "wkRemaining": wk_rem,
                "wkResetsAt": None if wk_exp else wk_reset,
                "wkResetText": None,
                "recordedAt": int(os.path.getmtime(fpath)),
                "note": "Codex ローカルログ (フォールバック)",
            }

    return {
        "status": "unconfigured",
        "source": "codex-rollout",
        "h5Remaining": None,
        "h5ResetsAt": None,
        "h5ResetText": None,
        "wkRemaining": None,
        "wkResetsAt": None,
        "wkResetText": None,
        "note": "Codex クォータ未取得",
    }


def fetch_codex(now_ts):
    live = _fetch_codex_live(now_ts)
    if live is not None:
        return live
    return _read_codex_rollout_fallback(now_ts)


# ---------------------------------------------------------------------------
# 2. Claude (Claude Code) - Official `claude -p "/usage" --output-format json`
# ---------------------------------------------------------------------------
_MONTH_MAP = {
    "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
    "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
}


def _parse_claude_reset_timestamp(reset_text, now_ts):
    """Parse Claude CLI reset strings like 'Dec 22, 10:30am (Asia/Tokyo)',
    'Dec 25, 2pm (Asia/Tokyo)', or '11pm (Asia/Tokyo)' into a Unix timestamp."""
    if not reset_text:
        return None
    from datetime import datetime, timedelta

    s = reset_text.strip()
    tz = datetime.fromtimestamp(now_ts).astimezone().tzinfo
    m_tz = re.search(r"\(([^()]+)\)\s*$", s)
    if m_tz:
        tz_name = m_tz.group(1).strip()
        s = s[:m_tz.start()].strip()
        try:
            from zoneinfo import ZoneInfo
            tz = ZoneInfo(tz_name)
        except Exception:
            pass

    now_dt = datetime.fromtimestamp(now_ts, tz=tz)

    # Optional month + day: e.g. "Dec 22, 10:30am" or "Dec 25 2pm"
    m_full = re.match(
        r"^(?:([A-Za-z]+)\s+(\d{1,2})(?:,|\s+at)?\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)$",
        s,
        re.IGNORECASE,
    )
    if not m_full:
        return None

    mon_str, day_str, hr_str, min_str, ampm = m_full.groups()
    hour = int(hr_str)
    minute = int(min_str) if min_str else 0
    ampm = ampm.lower()
    if ampm == "am":
        hour = 0 if hour == 12 else hour
    else:
        hour = 12 if hour == 12 else hour + 12
    if not (0 <= hour <= 23 and 0 <= minute <= 59):
        return None

    try:
        if mon_str and day_str:
            month = _MONTH_MAP.get(mon_str[:3].lower())
            if not month:
                return None
            day = int(day_str)
            year = now_dt.year
            candidate = datetime(year, month, day, hour, minute, tzinfo=tz)
            # Handle Dec -> Jan year rollover (if candidate is >180 days in the past)
            if (now_dt - candidate).days > 180:
                candidate = datetime(year + 1, month, day, hour, minute, tzinfo=tz)
        else:
            # Time-only (e.g. "11pm"): assume today, or tomorrow if already passed
            candidate = now_dt.replace(hour=hour, minute=minute, second=0, microsecond=0)
            if candidate.timestamp() <= now_ts:
                candidate = candidate + timedelta(days=1)
        return int(candidate.timestamp())
    except ValueError:
        return None


def _parse_claude_usage_text(text):
    h5_rem = None
    h5_reset_txt = None
    wk_rem = None
    wk_reset_txt = None

    for line in (text or "").splitlines():
        s = line.strip()
        low = s.lower()
        # e.g. "Current session: 18% used · resets 11pm (Asia/Tokyo)"
        if low.startswith("current session"):
            m = re.search(r"(\d+(?:\.\d+)?)\s*%\s*used", s, re.IGNORECASE)
            if m:
                h5_rem = clamp_pct(100.0 - float(m.group(1)))
            else:
                m2 = re.search(r"(\d+(?:\.\d+)?)\s*%\s*(?:left|remaining)", s, re.IGNORECASE)
                if m2:
                    h5_rem = clamp_pct(float(m2.group(1)))
            mr = re.search(r"resets?\s+(.+)$", s, re.IGNORECASE)
            if mr:
                h5_reset_txt = mr.group(1).strip()

        # e.g. "Current week (all models): 29% used · day 4 of 7 · resets Dec 25, 2pm (Asia/Tokyo)"
        elif low.startswith("current week") and ("all models" in low or wk_rem is None):
            m = re.search(r"(\d+(?:\.\d+)?)\s*%\s*used", s, re.IGNORECASE)
            if m:
                wk_rem = clamp_pct(100.0 - float(m.group(1)))
            else:
                m2 = re.search(r"(\d+(?:\.\d+)?)\s*%\s*(?:left|remaining)", s, re.IGNORECASE)
                if m2:
                    wk_rem = clamp_pct(float(m2.group(1)))
            mr = re.search(r"resets?\s+(.+)$", s, re.IGNORECASE)
            if mr:
                wk_reset_txt = mr.group(1).strip()

    return h5_rem, h5_reset_txt, wk_rem, wk_reset_txt


def _fetch_claude_live(now_ts):
    claude_bin = shutil.which("claude")
    if not claude_bin:
        return None
    try:
        proc = subprocess.run(
            [claude_bin, "-p", "/usage", "--output-format", "json", "--max-turns", "1"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15,
            creationflags=NO_WINDOW,
        )
        raw = (proc.stdout or "").strip()
        if not raw:
            return None

        # Parse JSON (may have leading non-JSON lines)
        obj = None
        for line in reversed(raw.splitlines()):
            line = line.strip()
            if line.startswith("{"):
                try:
                    obj = json.loads(line)
                    break
                except Exception:
                    pass
        if not isinstance(obj, dict):
            return None

        result_text = obj.get("result") or ""
        h5_rem, h5_reset_txt, wk_rem, wk_reset_txt = _parse_claude_usage_text(result_text)
        if h5_rem is None and wk_rem is None:
            return None

        h5_rst = _parse_claude_reset_timestamp(h5_reset_txt, now_ts)
        wk_rst = _parse_claude_reset_timestamp(wk_reset_txt, now_ts)

        return {
            "status": "ok",
            "source": "claude-cli",
            "h5Remaining": h5_rem,
            "h5ResetsAt": h5_rst,
            "h5ResetText": h5_reset_txt,
            "wkRemaining": wk_rem,
            "wkResetsAt": wk_rst,
            "wkResetText": wk_reset_txt,
            "recordedAt": now_ts,
            "note": "Claude CLI ライブ取得 (/usage)",
        }
    except Exception:
        return None


def _read_claude_cache_fallback(now_ts):
    if not CLAUDE_CACHE.exists():
        return {
            "status": "unconfigured",
            "source": "claude-cli",
            "h5Remaining": None,
            "h5ResetsAt": None,
            "h5ResetText": None,
            "wkRemaining": None,
            "wkResetsAt": None,
            "wkResetText": None,
            "note": "Claude CLI 未取得",
        }
    try:
        data = json.loads(CLAUDE_CACHE.read_text(encoding="utf-8"))
        h5_rem = clamp_pct(data.get("h5Remaining"))
        h5_reset = parse_timestamp(data.get("h5ResetsAt"))
        h5_rem, h5_exp = apply_reset_check(h5_rem, h5_reset, now_ts)
        wk_rem = clamp_pct(data.get("wkRemaining"))
        wk_reset = parse_timestamp(data.get("wkResetsAt"))
        wk_rem, wk_exp = apply_reset_check(wk_rem, wk_reset, now_ts)
        if h5_rem is None and wk_rem is None:
            raise ValueError("empty")
        return {
            "status": "ok",
            "source": data.get("source", "claude-statusline"),
            "h5Remaining": h5_rem,
            "h5ResetsAt": None if h5_exp else h5_reset,
            "h5ResetText": None,
            "wkRemaining": wk_rem,
            "wkResetsAt": None if wk_exp else wk_reset,
            "wkResetText": None,
            "recordedAt": parse_timestamp(data.get("updatedAt")),
            "note": data.get("note", "Claude キャッシュ"),
        }
    except Exception:
        return {
            "status": "unconfigured",
            "source": "claude-cli",
            "h5Remaining": None,
            "h5ResetsAt": None,
            "h5ResetText": None,
            "wkRemaining": None,
            "wkResetsAt": None,
            "wkResetText": None,
            "note": "Claude クォータ取得エラー",
        }


def fetch_claude(now_ts):
    live = _fetch_claude_live(now_ts)
    if live is not None:
        return live
    return _read_claude_cache_fallback(now_ts)


# ---------------------------------------------------------------------------
# 3. Gemini (Antigravity) - Official `agy usage --output-format json` loop
# ---------------------------------------------------------------------------
def find_agy_binary():
    found = shutil.which("agy")
    if found:
        return found
    local_app = os.environ.get("LOCALAPPDATA") or ""
    candidates = [
        Path(local_app) / "agy" / "bin" / "agy.exe",
        Path.home() / ".local" / "bin" / "agy.exe",
    ]
    for c in candidates:
        if c.exists():
            return str(c)
    return None


def _extract_gemini_from_payload(payload, raw_text=""):
    h5_rem = None
    h5_reset = None
    h5_reset_txt = None
    wk_rem = None
    wk_reset = None
    wk_reset_txt = None

    # 1. Exact parser for official `agy usage --json` v1.5+/1.6+ schema:
    #    command.data.groups[].buckets[] with id="gemini-5h" / "gemini-weekly",
    #    remaining_fraction (0..1), and reset_time (ISO8601)
    if isinstance(payload, dict):
        groups = (((payload.get("command") or {}).get("data") or {}).get("groups")) or []
        for g in groups:
            if not isinstance(g, dict):
                continue
            for b in g.get("buckets") or []:
                if not isinstance(b, dict):
                    continue
                bid = str(b.get("id") or "").lower()
                frac = b.get("remaining_fraction")
                pct = clamp_pct(float(frac) * 100.0) if frac is not None else None
                rst = parse_timestamp(b.get("reset_time") or b.get("resetsAt") or b.get("resets_at"))
                if bid == "gemini-5h" and pct is not None:
                    h5_rem = pct
                    h5_reset = rst
                elif bid == "gemini-weekly" and pct is not None:
                    wk_rem = pct
                    wk_reset = rst

    if h5_rem is not None or wk_rem is not None:
        return h5_rem, h5_reset, h5_reset_txt, wk_rem, wk_reset, wk_reset_txt

    # 2. Generic fallback walker for other agy versions / structures
    def walk(node):
        nonlocal h5_rem, h5_reset, wk_rem, wk_reset
        if isinstance(node, dict):
            bid = str(node.get("id") or node.get("name") or node.get("label") or "").lower()
            if bid and "3p" not in bid:
                frac = node.get("remaining_fraction")
                rem = node.get("remainingPercent") if "remainingPercent" in node else node.get("remaining_percent", node.get("remaining"))
                used = node.get("usedPercent") if "usedPercent" in node else node.get("used_percent", node.get("utilization"))
                pct = None
                if frac is not None:
                    pct = clamp_pct(float(frac) * 100.0)
                elif rem is not None:
                    pct = clamp_pct(rem)
                elif used is not None:
                    pct = clamp_pct(100.0 - float(used))
                rst = parse_timestamp(node.get("reset_time") or node.get("resetsAt") or node.get("resets_at") or node.get("refreshAt"))
                if pct is not None:
                    if ("5h" in bid or "five" in bid or "5-hour" in bid) and h5_rem is None:
                        h5_rem = pct
                        h5_reset = rst
                    elif ("week" in bid or "7d" in bid) and wk_rem is None:
                        wk_rem = pct
                        wk_reset = rst

            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    if payload is not None:
        walk(payload)

    # 3. Text fallback from `response` / stdout
    text_blob = raw_text
    if isinstance(payload, dict):
        for key in ("response", "result"):
            if isinstance(payload.get(key), str):
                text_blob = payload[key] + "\n" + text_blob
    if (h5_rem is None or wk_rem is None) and text_blob:
        for line in text_blob.splitlines():
            low = line.lower()
            if "3p" in low or "claude" in low or "gpt" in low:
                continue
            m_pct = re.search(r"(\d+(?:\.\d+)?)\s*%", line)
            if not m_pct:
                continue
            val = float(m_pct.group(1))
            is_used = ("used" in low) and ("remaining" not in low)
            pct = clamp_pct(100.0 - val) if is_used else clamp_pct(val)
            m_iso = re.search(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)", line)
            rst = parse_timestamp(m_iso.group(1)) if m_iso else None
            if ("five hour" in low or "5-hour" in low or "5h" in low) and h5_rem is None:
                h5_rem = pct
                h5_reset = rst
            elif ("weekly" in low or "week" in low or "7d" in low) and wk_rem is None:
                wk_rem = pct
                wk_reset = rst

    return h5_rem, h5_reset, h5_reset_txt, wk_rem, wk_reset, wk_reset_txt


def fetch_gemini(now_ts):
    agy_bin = find_agy_binary()
    if agy_bin:
        clean_env = {
            k: v for k, v in os.environ.items()
            if not (k.startswith("ANTIGRAVITY_") or k.startswith("AGY_") or k == "GEMINI_HOME")
        }
        commands = [
            [agy_bin, "usage", "--output-format", "json"],
        ]
        for cmd in commands:
            try:
                proc = subprocess.run(
                    cmd,
                    env=clean_env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=15,
                    creationflags=NO_WINDOW,
                )
                raw = (proc.stdout or "").strip()
                if not raw:
                    continue
                payload = None
                try:
                    payload = json.loads(raw)
                except Exception:
                    for line in reversed(raw.splitlines()):
                        if line.strip().startswith("{"):
                            try:
                                payload = json.loads(line.strip())
                                break
                            except Exception:
                                pass
                h5_rem, h5_rst, h5_txt, wk_rem, wk_rst, wk_txt = _extract_gemini_from_payload(payload, raw)
                if h5_rem is not None or wk_rem is not None:
                    HUD_DIR.mkdir(parents=True, exist_ok=True)
                    rec = {
                        "status": "ok",
                        "source": "agy-cli",
                        "agyInstalled": True,
                        "h5Remaining": h5_rem,
                        "h5ResetsAt": h5_rst,
                        "h5ResetText": h5_txt,
                        "wkRemaining": wk_rem,
                        "wkResetsAt": wk_rst,
                        "wkResetText": wk_txt,
                        "recordedAt": now_ts,
                        "note": "agy CLI 自動取得",
                    }
                    try:
                        GEMINI_CACHE.write_text(json.dumps(rec, ensure_ascii=False, indent=2), encoding="utf-8")
                    except OSError:
                        pass
                    return rec
            except Exception:
                continue

    # Fallback to cached value if present
    if GEMINI_CACHE.exists():
        try:
            data = json.loads(GEMINI_CACHE.read_text(encoding="utf-8"))
            h5_rem = clamp_pct(data.get("h5Remaining"))
            h5_rst = parse_timestamp(data.get("h5ResetsAt"))
            h5_rem, h5_exp = apply_reset_check(h5_rem, h5_rst, now_ts)
            wk_rem = clamp_pct(data.get("wkRemaining"))
            wk_rst = parse_timestamp(data.get("wkResetsAt"))
            wk_rem, wk_exp = apply_reset_check(wk_rem, wk_rst, now_ts)
            if h5_rem is not None or wk_rem is not None:
                return {
                    "status": "ok",
                    "source": data.get("source", "agy-cache"),
                    "agyInstalled": agy_bin is not None,
                    "h5Remaining": h5_rem,
                    "h5ResetsAt": None if h5_exp else h5_rst,
                    "h5ResetText": data.get("h5ResetText"),
                    "wkRemaining": wk_rem,
                    "wkResetsAt": None if wk_exp else wk_rst,
                    "wkResetText": data.get("wkResetText"),
                    "recordedAt": parse_timestamp(data.get("recordedAt") or data.get("updatedAt")),
                    "note": data.get("note", "Gemini キャッシュ"),
                }
        except Exception:
            pass

    note = (
        "agy CLI 応答待ち (要 agy ログイン確認)"
        if agy_bin
        else "agy CLI 未導入 (install後に自動ループ取得)"
    )
    return {
        "status": "unconfigured",
        "source": "agy-cli",
        "agyInstalled": agy_bin is not None,
        "h5Remaining": None,
        "h5ResetsAt": None,
        "h5ResetText": None,
        "wkRemaining": None,
        "wkResetsAt": None,
        "wkResetText": None,
        "note": note,
    }


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    parser = argparse.ArgumentParser()
    parser.add_argument("--demo", action="store_true", help="Return sample demo data.")
    parser.add_argument("--cached", action="store_true", help="Return last cached snapshot immediately if available.")
    args = parser.parse_args()

    now_ts = int(time.time())

    if args.demo:
        out = {
            "updatedAt": now_ts,
            "demo": True,
            "providers": {
                "claude": {
                    "status": "ok",
                    "source": "demo",
                    "h5Remaining": 82,
                    "h5ResetsAt": now_ts + 2 * 3600 + 18 * 60,
                    "h5ResetText": None,
                    "wkRemaining": 64,
                    "wkResetsAt": now_ts + 3 * 86400 + 4 * 3600,
                    "wkResetText": None,
                    "note": "デモデータ",
                },
                "chatgpt": {
                    "status": "ok",
                    "source": "demo",
                    "h5Remaining": 37,
                    "h5ResetsAt": now_ts + 6 * 60,
                    "h5ResetText": None,
                    "wkRemaining": 62,
                    "wkResetsAt": now_ts + 5 * 86400 + 15 * 3600,
                    "wkResetText": None,
                    "note": "デモデータ",
                },
                "gemini": {
                    "status": "ok",
                    "source": "demo",
                    "h5Remaining": 98,
                    "h5ResetsAt": now_ts + 4 * 3600 + 59 * 60,
                    "h5ResetText": None,
                    "wkRemaining": 95,
                    "wkResetsAt": now_ts + 1 * 86400 + 1 * 3600,
                    "wkResetText": None,
                    "note": "デモデータ",
                },
            },
        }
        print(json.dumps(out, ensure_ascii=True))
        return

    if args.cached and SNAPSHOT_CACHE.exists():
        try:
            cached_obj = json.loads(SNAPSHOT_CACHE.read_text(encoding="utf-8"))
            print(json.dumps(cached_obj, ensure_ascii=True))
            return
        except Exception:
            pass

    # Query all 3 providers concurrently so total latency is ~2-3s instead of sequential
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
        f_claude = ex.submit(fetch_claude, now_ts)
        f_codex = ex.submit(fetch_codex, now_ts)
        f_gemini = ex.submit(fetch_gemini, now_ts)
        res_claude = f_claude.result()
        res_codex = f_codex.result()
        res_gemini = f_gemini.result()

    out = {
        "updatedAt": now_ts,
        "demo": False,
        "providers": {
            "claude": res_claude,
            "chatgpt": res_codex,
            "gemini": res_gemini,
        },
    }

    try:
        HUD_DIR.mkdir(parents=True, exist_ok=True)
        SNAPSHOT_CACHE.write_text(json.dumps(out, ensure_ascii=False), encoding="utf-8")
    except OSError:
        pass

    print(json.dumps(out, ensure_ascii=True))


if __name__ == "__main__":
    main()
