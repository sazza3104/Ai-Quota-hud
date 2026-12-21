#!/usr/bin/env python3
"""
Official Claude Code statusLine bridge for T3 Quota HUD.
Reads Claude Code's JSON payload from stdin, saves rate_limits (five_hour & seven_day)
to ~/.t3-quota-hud/claude-limits.json, and outputs a clean compact status line.
"""

import json
import sys
import time
from pathlib import Path

HUD_DIR = Path.home() / ".t3-quota-hud"
CLAUDE_CACHE = HUD_DIR / "claude-limits.json"


def main():
    raw = sys.stdin.read()
    try:
        data = json.loads(raw) if raw.strip() else {}
    except Exception:
        data = {}

    rl = data.get("rate_limits") or {}
    five = rl.get("five_hour") or {}
    seven = rl.get("seven_day") or {}

    h5_used = five.get("used_percentage")
    wk_used = seven.get("used_percentage")

    if h5_used is not None or wk_used is not None:
        HUD_DIR.mkdir(parents=True, exist_ok=True)
        record = {
            "source": "claude-statusline",
            "h5Used": h5_used,
            "h5Remaining": max(0, min(100, int(round(100.0 - float(h5_used))))) if h5_used is not None else None,
            "h5ResetsAt": five.get("resets_at"),
            "wkUsed": wk_used,
            "wkRemaining": max(0, min(100, int(round(100.0 - float(wk_used))))) if wk_used is not None else None,
            "wkResetsAt": seven.get("resets_at"),
            "updatedAt": int(time.time()),
            "note": "Claude Code statusLine (自動更新)",
        }
        try:
            CLAUDE_CACHE.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")
        except OSError:
            pass

        parts = []
        if h5_used is not None:
            parts.append(f"5h:{int(round(100.0 - float(h5_used)))}%")
        if wk_used is not None:
            parts.append(f"7d:{int(round(100.0 - float(wk_used)))}%")
        print(" | ".join(parts))
    else:
        model = (data.get("model") or {}).get("display_name") or "Claude"
        print(model)


if __name__ == "__main__":
    main()
