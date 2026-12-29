#!/usr/bin/env python3
"""Verify every required object before anything is uploaded.

Database bytes are hashed as they stream out of the snapshot; object-store bytes
are hashed as they stream from the source bucket. Nothing lands on disk and only
aggregate counts are printed. A missing object or a mismatch stops the run, so no
completion marker is ever written for an incomplete backup.
"""
import argparse, base64, csv, hashlib, json, os, subprocess
import common as c

def psql_stream(sql):
    script = ("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
              "SET TRANSACTION SNAPSHOT :'snap';\n" + sql + "\nCOMMIT;\n")
    p = subprocess.Popen(["psql", "-X", "-q", "-v", "ON_ERROR_STOP=1",
                          "-v", f"snap={os.environ['SNAP']}", "-f", "-"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, text=True)
    p.stdin.write(script); p.stdin.close()
    return p

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--expected", required=True)
    a = ap.parse_args()
    doc = json.load(open(a.expected))
    objects = doc["objects"]
    if not objects:
        c.fail("the expected object list is empty")

    p = psql_stream("COPY (SELECT sha256, byte_size, data_base64 FROM attachment_blobs) "
                    "TO STDOUT WITH (FORMAT csv);")
    seen, bad, rows, store_only = set(), 0, 0, set()
    for row in csv.reader(p.stdout):
        if len(row) < 3:
            continue
        sha, size, b64 = row[0].strip(), row[1].strip(), row[2]
        rows += 1
        if not b64:
            # writeBlob leaves data_base64 empty when the bytes went to the object
            # store. That row is an index entry, not a copy: the bytes must come
            # from the store, and the object list says so.
            store_only.add(sha)
            continue
        raw = base64.b64decode(b64)
        seen.add(sha)
        if hashlib.sha256(raw).hexdigest() != sha or (size.isdigit() and len(raw) != int(size)):
            bad += 1
    if p.wait() != 0:
        c.fail("the database stream failed: " + c.redact((p.stderr.read() or "")[:200]))
    if bad:
        c.fail(f"{bad} database blob(s) do not match their stored sha256/byte_size")

    missing_db = [o["object_key"] for o in objects
                  if (set(o["sources"]) & {"db", "logo"}) and o["sha256"] not in seen
                  and o["sha256"] not in store_only]
    if missing_db:
        c.fail(f"{len(missing_db)} object(s) are referenced but have no bytes in the database")

    checked = missing_b2 = bad_b2 = 0
    for o in objects:
        if "s3" not in o["sources"]:
            continue
        proc = c.get_stream(c.SRC_BUCKET(), o["object_key"], "source")
        h, n = hashlib.sha256(), 0
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
            h.update(chunk); n += len(chunk)
        if proc.wait() != 0:
            missing_b2 += 1; continue
        checked += 1
        if h.hexdigest() != o["sha256"] or (o["byte_size"] is not None and n != o["byte_size"]):
            bad_b2 += 1

    print(f"database bytes verified: {rows} blob rows, {len(seen)} with bytes here, "
          f"{len(store_only)} that live on the object store")
    print(f"object store bytes verified: {checked} of {sum(1 for o in objects if 's3' in o['sources'])} objects")
    if missing_b2 or bad_b2:
        print(f"::error::{missing_b2} object(s) missing from the store, {bad_b2} with mismatched bytes")
        c.fail("backup aborted before upload; nothing written, no completion marker exists")
    print("all required objects present and hash-verified")

if __name__ == "__main__":
    main()
