#!/usr/bin/env python3
"""Turn the snapshot inventory into the exact object list this backup must hold."""
import csv, json, sys

def main():
    src, dst = sys.argv[1], sys.argv[2]
    seen = {}
    with open(src, newline="") as fh:
        for r in csv.DictReader(fh):
            sha = (r.get("sha256") or "").strip()
            if not sha:
                continue
            size = int(r["byte_size"]) if r.get("byte_size") not in ("", None) else None
            key = r.get("object_key") or f"blobs/{sha[:2]}/{sha}"
            prev = seen.get(sha)
            if prev and prev["byte_size"] and size and prev["byte_size"] != size:
                print("::error::two rows disagree on the size of one content hash"); sys.exit(1)
            seen[sha] = {"sha256": sha,
                         "byte_size": (prev["byte_size"] if prev and prev["byte_size"] else size),
                         "sources": sorted(set((prev["sources"] if prev else []) + [r["source"]])),
                         "object_key": key}
    rows = sorted(seen.values(), key=lambda x: x["sha256"])
    json.dump({"objects": rows}, open(dst, "w"), indent=1)
    print(f"inventory: {len(rows)} distinct objects, sources: "
          + ", ".join(sorted({s for r in rows for s in r["sources"]})))

if __name__ == "__main__":
    main()
