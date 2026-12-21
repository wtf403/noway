"""Import server account names and session counts without copying credentials."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

REMOTE_INVENTORY = '''
import json
from collections import Counter
from pathlib import Path
root = Path('/opt/colab-proxy/config')
sessions = json.loads((root / 'sessions.json').read_text())
if not isinstance(sessions, dict):
    raise ValueError('Unsupported session registry')
counts = Counter(row.get('account_id') for row in sessions.values() if isinstance(row, dict))
accounts = [dict(email=path.stem, sessions=counts[path.stem])
            for path in sorted((root / 'tokens').glob('*.json'))
            if not path.name.startswith('temp_')]
print(json.dumps(dict(accounts=accounts)))
'''


def collect(host: str, tiers_path: Path, output: Path) -> int:
    response = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, "python3 -"],
        input=REMOTE_INVENTORY, text=True, capture_output=True, timeout=30, check=True)
    inventory = json.loads(response.stdout)
    tiers = json.loads(tiers_path.read_text()) if tiers_path.is_file() else {}
    rows = [{"email": row["email"], "sessions": row["sessions"],
             "tier": tiers.get(row["email"], "unknown")} for row in inventory["accounts"]]
    payload = {"version": 1, "observed_at": time.time(), "accounts": rows}
    output.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=output.parent, prefix=".accounts-")
    try:
        with os.fdopen(descriptor, "w") as stream:
            json.dump(payload, stream)
        os.replace(temporary, output)
    finally:
        Path(temporary).unlink(missing_ok=True)
    return len(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="us2")
    parser.add_argument("--tiers", type=Path, default=Path.home() / ".config/colab/tiers.json")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--watch", type=int, default=0)
    args = parser.parse_args()
    if args.watch and args.watch < 30:
        parser.error("watch interval must be at least 30 seconds")
    while True:
        try:
            count = collect(args.host, args.tiers, args.output)
            print(f"Imported {count} server accounts", flush=True)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            if not args.watch:
                raise SystemExit("Account import failed; previous snapshot retained") from None
            print("Account import failed; previous snapshot retained", flush=True)
        if not args.watch:
            return
        time.sleep(args.watch)


if __name__ == "__main__":
    main()
