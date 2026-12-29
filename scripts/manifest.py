#!/usr/bin/env python3
"""Build the manifest that ties the dump to its objects.

Everything the restore side needs to prove a restore is complete comes from the
same snapshot as the dump: schema digest, per-table counts, and the migration
journal. The manifest is encrypted before it leaves the runner.
"""
import json, os
import common as c

def main():
    tmp = c.TMP()
    state = c.load_state()
    expected = json.load(open(os.path.join(tmp, "expected.json")))["objects"]
    counts = {}
    with open(os.path.join(tmp, "counts.tsv")) as fh:
        for line in fh:
            if "\t" in line:
                name, n = line.rstrip("\n").split("\t")[:2]
                counts[name] = int(n)
    objs = [{"sha256": o["sha256"], "byte_size": o["byte_size"], "sources": o["sources"],
             "source_key": o["object_key"],
             "backup_key": f"{os.environ['PREFIX']}/objects/{o['object_key']}.age"} for o in expected]
    manifest = {
        "format": "hse-one-backup/2",
        "created_utc": open(os.path.join(tmp, "ts")).read().strip(),
        "commit": os.environ["GITHUB_SHA"],
        "run_id": os.environ["GITHUB_RUN_ID"],
        "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT", "1"),
        "prefix": os.environ["PREFIX"],
        "snapshot_exported": True,
        "database": state["dump"],
        "schema_sha256": open(os.path.join(tmp, "schema.sha256")).read().strip(),
        "table_counts": counts,
        "objects": objs,
        "counts": {"objects": len(objs),
                   "object_bytes": sum(o["byte_size"] or 0 for o in objs)},
        "uploaded_objects": len(state["objects"]),
        "conditional_create_supported": state["conditional_create"],
        "encryption": "age x25519 to the owner's public key; the private key is not in CI",
        "restore": "owner-side only, allow-listed private temporary database, see docs/backup-production.md",
    }
    with open(os.path.join(tmp, "manifest.json"), "w") as fh:
        json.dump(manifest, fh, sort_keys=True, indent=1)
    print(f"manifest built: {len(objs)} objects, {len(counts)} tables, "
          f"dump {state['dump']['bytes']} bytes ciphertext")

if __name__ == "__main__":
    main()
