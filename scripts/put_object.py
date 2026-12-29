#!/usr/bin/env python3
"""Put one file into the backup bucket, refusing to replace anything."""
import argparse, json, os
import common as c

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", required=True)
    ap.add_argument("--key", required=True)
    ap.add_argument("--role", default="destination")
    a = ap.parse_args()
    state = c.load_state()
    if state.get("conditional_create") is not True:
        if c.head(c.DST_BUCKET(), a.key, "destination") == "present":
            c.fail("an object already exists at this key; refusing to overwrite")
    digest, status = c.put(a.file, c.DST_BUCKET(), a.key, a.role,
                           conditional=state.get("conditional_create") is not False)
    if status == "unsupported":
        state["conditional_create"] = False
        if c.head(c.DST_BUCKET(), a.key, "destination") == "present":
            c.fail("an object already exists at this key; refusing to overwrite")
        digest, status = c.put(a.file, c.DST_BUCKET(), a.key, a.role, conditional=False)
        if status != "ok":
            c.fail("upload failed")
    state.setdefault("objects", {})
    state["manifest"] = {"key": a.key, "sha256": digest, "bytes": os.path.getsize(a.file)}
    c.save_state(state)
    print("manifest uploaded (encrypted)")

if __name__ == "__main__":
    main()
