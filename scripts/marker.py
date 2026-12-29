#!/usr/bin/env python3
"""Write the completion marker last. A prefix without it is not a backup."""
import json, os, subprocess
import common as c

def main():
    state = c.load_state()
    marker = {
        "format": "hse-one-backup-marker/2",
        "prefix": os.environ["PREFIX"],
        "created_utc": open(os.path.join(c.TMP(), "ts")).read().strip(),
        "commit": os.environ["GITHUB_SHA"],
        "run_id": os.environ["GITHUB_RUN_ID"],
        "dump_sha256": state["dump"]["sha256"],
        "manifest_sha256": state["manifest"]["sha256"],
        "objects": len(state["objects"]),
        "conditional_create_supported": state["conditional_create"],
        "complete": True,
    }
    path = os.path.join(c.TMP(), "_COMPLETE")
    with open(path, "w") as fh:
        json.dump(marker, fh, indent=1)
    key = f"{os.environ['PREFIX']}/_COMPLETE"
    if c.head(c.DST_BUCKET(), key, "destination") == "present":
        c.fail("a completion marker already exists at this prefix")
    digest, status = c.put(path, c.DST_BUCKET(), key, "destination",
                           conditional=state["conditional_create"] is not False)
    if status == "unsupported":
        digest, status = c.put(path, c.DST_BUCKET(), key, "destination", conditional=False)
    if status != "ok":
        c.fail("the completion marker could not be written")
    print("completion marker written last")

if __name__ == "__main__":
    main()
