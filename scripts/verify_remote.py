#!/usr/bin/env python3
"""Re-read every uploaded item and compare it with what we recorded.

Size comes from a HEAD on the stored object; the hash comes from streaming the
object back. A mismatch means the backup is not what we think it is, so the run
stops before the completion marker is written.
"""
import hashlib, json, os
import common as c

def remote_sha_and_size(key):
    h = hashlib.sha256(); n = 0
    proc = c.get_stream(c.DST_BUCKET(), key, "destination")
    for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
        h.update(chunk); n += len(chunk)
    if proc.wait() != 0:
        c.fail("an uploaded object could not be read back")
    return h.hexdigest(), n

def main():
    state = c.load_state()
    items = dict(state["objects"])
    items[state["dump"]["key"]] = state["dump"]
    items[state["manifest"]["key"]] = state["manifest"]
    bad = 0
    for key, rec in items.items():
        sha, size = remote_sha_and_size(key)
        if sha != rec["sha256"] or size != rec["bytes"]:
            bad += 1
    print(f"remote verification: {len(items)} items re-read, {bad} mismatched")
    if bad:
        c.fail("an uploaded object does not match what was recorded; no completion marker will be written")

if __name__ == "__main__":
    main()
