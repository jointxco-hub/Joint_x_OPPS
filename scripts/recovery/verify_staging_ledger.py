"""Verify a private ledger export against the committed read-only recovery index.
No SQL is executed and no SQL bodies are printed. Exit nonzero on any mismatch.
"""
import csv
import hashlib
import json
import sys
from pathlib import Path

def verify(csv_path, index_path):
    index = json.loads(Path(index_path).read_text(encoding="utf-8"))
    if index.get("project_ref") != "tijiamrfnxrbitafiflj":
        raise ValueError("Expected staging recovery index")
    entries = index["entries"]
    expected = {e["version"]: e for e in entries}
    if len(entries) != len(expected) or len(expected) != 229:
        raise ValueError("Unexpected or duplicate index entries")
    csv.field_size_limit(10_000_000)
    seen = set()
    recovered = 0
    with Path(csv_path).open(encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            v = row["version"]
            if v in seen or v not in expected:
                raise ValueError("Unexpected or duplicate version: " + v)
            seen.add(v)
            e = expected[v]
            count = int(row["statement_count"])
            if count != e["statement_count"] or row["name"] != (e["name"] or ""):
                raise ValueError("Metadata mismatch: " + v)
            if count:
                body = row["statements_json"]
                if not isinstance(json.loads(body), list) or len(json.loads(body)) != count:
                    raise ValueError("Statement count mismatch: " + v)
                digest = hashlib.sha256(body.encode("utf-8")).hexdigest()
                if digest != row["statements_sha256"] or digest != e["statements_sha256"]:
                    raise ValueError("Fingerprint mismatch: " + v)
                recovered += 1
            elif row["statements_json"] not in ("", "null", "[]") or row["statements_sha256"] or e["statements_sha256"]:
                raise ValueError("Unexpected missing-body metadata: " + v)
    if seen != set(expected) or recovered != 228:
        raise ValueError("Incomplete migration archive")
    return len(seen), recovered

if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: python verify_staging_ledger.py PRIVATE.csv INDEX.json")
    try:
        total, recovered = verify(sys.argv[1], sys.argv[2])
        print(f"PASS: {total} ledger entries; {recovered} SQL fingerprints verified; one missing original body.")
    except (OSError, ValueError, KeyError, TypeError) as exc:
        # Avoid printing parsed JSON content or other SQL-related exception details.
        print("FAIL: archive or fingerprint verification failed; review privately.", file=sys.stderr)
        raise SystemExit(1)
