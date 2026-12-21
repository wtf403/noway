"""Account inventory consumed only by the authenticated admin."""
import json
import math
import re
from pathlib import Path

EMAIL = re.compile(r"[^\s@<>]{1,128}@[^\s@<>]{1,128}\Z")
TIERS = {"free", "pro", "pro+", "ultra", "enterprise", "unknown"}


def account_snapshot(path: Path, now: float) -> dict:
    empty = {"state": "unavailable", "accounts": [], "age": None}
    try:
        with path.open("rb") as stream:
            raw = stream.read(128_001)
        if len(raw) > 128_000:
            return empty
        doc = json.loads(raw)
        observed = doc["observed_at"]
        if (doc["version"] != 1 or type(observed) not in (int, float)
                or not math.isfinite(observed) or observed <= 0 or observed > now + 10):
            return empty
        accounts = doc["accounts"]
        if not isinstance(accounts, list) or len(accounts) > 100:
            return empty
        rows, seen = [], set()
        for row in accounts:
            email, tier, sessions = row["email"], row["tier"], row["sessions"]
            if (not isinstance(email, str) or not EMAIL.fullmatch(email) or email in seen
                    or tier not in TIERS or type(sessions) is not int or not 0 <= sessions <= 1000):
                return empty
            seen.add(email)
            rows.append({"email": email, "tier": tier, "sessions": sessions})
        rows.sort(key=lambda row: ({"ultra": 0, "pro+": 1, "pro": 2, "free": 3}.get(row["tier"], 4), row["email"]))
        age = max(0, int(now - observed))
        return {"state": "stale" if age > 180 else "available", "accounts": rows, "age": age}
    except (OSError, ValueError, TypeError, KeyError, OverflowError):
        return empty
