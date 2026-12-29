#!/usr/bin/env python3
"""Turn the snapshot inventory into the exact object list this backup must hold.

Two different object keys can point at the same bytes (a legacy library_files key
and the content-addressed blobs/<xx>/<sha> key, for example). Collapsing them by
hash would lose one of the mappings and quietly drop a file from the backup, so
every distinct key is kept as its own entry, and the hash index keeps the list of
keys that share it.
"""
import csv, json, sys

def main():
    src, dst = sys.argv[1], sys.argv[2]
    entries, sha_keys = {}, {}
    with open(src, newline="") as fh:
        for n, r in enumerate(csv.DictReader(fh), start=2):
            sha = (r.get("sha256") or "").strip()
            source = (r.get("source") or "").strip()
            raw_key = (r.get("object_key") or "").strip()
            if not sha:
                print(f"::error::row {n} has no sha256; refusing to guess"); sys.exit(1)
            if source == "s3" and not raw_key:
                print(f"::error::row {n} is an object-store row with no object_key"); sys.exit(1)
            key = raw_key or f"blobs/{sha[:2]}/{sha}"
            size = int(r["byte_size"]) if r.get("byte_size") not in ("", None) else None
            e = entries.get(key)
            if e:
                if e["sha256"] != sha:
                    print("::error::one object key is claimed by two different hashes"); sys.exit(1)
                if e["byte_size"] is not None and size is not None and e["byte_size"] != size:
                    print("::error::one object key is claimed with two different sizes"); sys.exit(1)
                e["sources"] = sorted(set(e["sources"] + [source]))
                if e["byte_size"] is None:
                    e["byte_size"] = size
            else:
                entries[key] = {"object_key": key, "sha256": sha, "byte_size": size, "sources": [source]}
            sha_keys.setdefault(sha, set()).add(key)
    if not entries:
        print("::error::the inventory is empty; an empty backup is not a backup"); sys.exit(1)
    objects = sorted(entries.values(), key=lambda x: x["object_key"])
    json.dump({"objects": objects,
               "sha_keys": {k: sorted(v) for k, v in sha_keys.items()}}, open(dst, "w"), indent=1)
    print(f"inventory: {len(objects)} object keys over {len(sha_keys)} hashes; sources: "
          + ", ".join(sorted({s for o in objects for s in o["sources"]})))

if __name__ == "__main__":
    main()
