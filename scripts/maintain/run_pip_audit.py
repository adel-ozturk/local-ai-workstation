"""Run pip-audit against all local Docker image lock files with documented exception checks."""

from __future__ import annotations

import datetime
import json
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
EXCEPTIONS_FILE = REPO_ROOT / ".github" / "pip-audit-exceptions.json"
LOCK_FILES = (
    REPO_ROOT / "docker" / "mcp-tools" / "requirements.txt",
    REPO_ROOT / "docker" / "tts-router" / "requirements.txt",
    REPO_ROOT / "docker" / "jupyter" / "requirements.txt",
)


def main() -> int:
    ignore_ids: list[str] = []
    if EXCEPTIONS_FILE.is_file():
        data = json.loads(EXCEPTIONS_FILE.read_text(encoding="utf-8"))
        today = datetime.date.today()
        for entry in data.get("exceptions", []):
            vuln_id = str(entry.get("id") or "").strip()
            reason = str(entry.get("reason") or "").strip()
            review_raw = str(entry.get("review_date") or "").strip()
            if not vuln_id or not reason or not review_raw:
                print(f"[FAIL] Invalid exception entry in {EXCEPTIONS_FILE}: {entry}", file=sys.stderr)
                return 1
            review_date = datetime.date.fromisoformat(review_raw)
            if review_date < today:
                print(
                    f"[FAIL] Exception {vuln_id} expired on {review_raw} (today is {today.isoformat()})",
                    file=sys.stderr,
                )
                return 1
            ignore_ids.append(vuln_id)

    failed = False
    for lock in LOCK_FILES:
        cmd = [sys.executable, "-m", "pip_audit", "-r", str(lock), "--no-deps", "--disable-pip"]
        for vid in ignore_ids:
            cmd.extend(["--ignore-vuln", vid])
        print(f"=== pip-audit: {lock.relative_to(REPO_ROOT)} ===")
        proc = subprocess.run(cmd, check=False)
        if proc.returncode != 0:
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
