#!/usr/bin/env python3
"""Build the manifest that ties the dump to its objects and to what the snapshot held.

Everything the restore side needs in order to prove a restore is complete comes
from the same snapshot as the dump: the schema digest, per-table counts and
content digests, and the migration journal. Each object carries both its plaintext
hash and the hash and size of its ciphertext, so a restore can check the file it
downloaded before it decrypts anything.
"""
import json, os
import common as c

def read_facts(path):
    facts = []
    with open(path) as fh:
        header = fh.readline().rstrip("\n").split("\t")
        if header != ["table", "count", "digest"]:
            c.fail("the snapshot facts file does not have the expected header")
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 3:
                c.fail("a snapshot facts line is malformed")
            facts.append({"table": parts[0], "count": int(parts[1]), "digest": parts[2]})
    if not facts:
        c.fail("the snapshot facts file is empty")
    return facts

def main():
    tmp = c.TMP()
    state = c.load_state()
    doc = json.load(open(os.path.join(tmp, "expected.json")))
    expected = doc["objects"]
    facts = read_facts(os.path.join(tmp, "counts.tsv"))
    objects = []
    for o in expected:
        backup_key = f"{os.environ['PREFIX']}/objects/{o['object_key']}.age"
        rec = state["objects"].get(backup_key)
        if not rec:
            c.fail("an expected object has no recorded upload")
        objects.append({"object_key": o["object_key"], "sha256": o["sha256"],
                        "byte_size": o["byte_size"], "sources": o["sources"],
                        "backup_key": backup_key,
                        "ciphertext_sha256": rec["sha256"], "ciphertext_bytes": rec["bytes"]})
    manifest = {
        "format": "hse-one-backup/3",
        "created_utc": open(os.path.join(tmp, "ts")).read().strip(),
        "commit": os.environ["GITHUB_SHA"],
        "run_id": os.environ["GITHUB_RUN_ID"],
        "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT", "1"),
        "prefix": os.environ["PREFIX"],
        "snapshot_exported": True,
        "database": state["dump"],
        "schema_sha256": open(os.path.join(tmp, "schema.sha256")).read().strip(),
        "table_facts": facts,
        "objects": objects,
        "skipped_objects": doc.get("skipped", []),
        "counts": {"objects": len(objects), "object_bytes": sum(o["byte_size"] or 0 for o in objects),
                   "tables": len(facts), "rows": sum(f["count"] for f in facts)},
        "conditional_create_supported": state["conditional_create"],
        "encryption": "age x25519 to the owner's public key; the private key is not in CI",
        "restore": "owner-side only, allow-listed private temporary database, see docs/backup-production.md",
    }
    with open(os.path.join(tmp, "manifest.json"), "w") as fh:
        json.dump(manifest, fh, sort_keys=True, indent=1)
    print(f"manifest built: {len(objects)} objects, {len(facts)} tables, "
          f"dump {state['dump']['bytes']} bytes ciphertext")

if __name__ == "__main__":
    main()
