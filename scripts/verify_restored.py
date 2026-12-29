#!/usr/bin/env python3
"""Compare a restored database with the snapshot facts in the manifest.

The table set must match exactly in both directions, and every table must match
its content digest, not just its row count.
"""
import argparse, json, sys
import snapshot_facts as sf

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", required=True)
    a = ap.parse_args()
    m = json.load(open(a.manifest))
    want = {t: (n, d) for t, n, d in ((r["table"], r["count"], r["digest"]) for r in m["table_facts"])}
    got = {t: (n, d) for t, n, d in sf.facts()}
    missing = sorted(set(want) - set(got))
    extra = sorted(set(got) - set(want))
    mismatch = [(t, want[t], got[t]) for t in sorted(set(want) & set(got)) if want[t] != got[t]]
    print(f"tables: backup {len(want)}, restored {len(got)}, missing {len(missing)}, extra {len(extra)}, mismatched {len(mismatch)}")
    for t in missing[:5]:
        print(f"  missing table {t}")
    for t in extra[:5]:
        print(f"  unexpected table {t}")
    for t, w, g in mismatch[:5]:
        print(f"  {t}: backup count/digest {w[0]}/{w[1][:8]} restored {g[0]}/{g[1][:8]}")
    if missing or extra or mismatch:
        sys.exit("the restored database does not match the backup")
    print("restore verified: every table present, every count and content digest equal")

if __name__ == "__main__":
    main()
