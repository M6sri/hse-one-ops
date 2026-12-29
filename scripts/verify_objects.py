#!/usr/bin/env python3
"""Verify every required object before anything is uploaded.

Database bytes are hashed as they stream out of the snapshot; object-store bytes
are hashed as they stream from the source bucket. Nothing lands on disk, and only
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
    want = {o["sha256"]: o for o in json.load(open(a.expected))["objects"]}
    db_required = {s for s, o in want.items() if "db" in o["sources"] or "logo" in o["sources"]}
    b2_required = {s for s, o in want.items() if "s3" in o["sources"]}

    p = psql_stream("COPY (SELECT sha256, byte_size, data_base64 FROM attachment_blobs) "
                    "TO STDOUT WITH (FORMAT csv);")
    seen, bad, rows = set(), 0, 0
    for row in csv.reader(p.stdout):
        if len(row) < 3:
            continue
        sha, size, b64 = row[0].strip(), row[1].strip(), row[2]
        raw = base64.b64decode(b64)
        rows += 1; seen.add(sha)
        if hashlib.sha256(raw).hexdigest() != sha or (size.isdigit() and len(raw) != int(size)):
            bad += 1
    if p.wait() != 0:
        c.fail("the database stream failed: " + c.redact((p.stderr.read() or "")[:200]))
    if bad:
        c.fail(f"{bad} database blob(s) do not match their stored sha256/byte_size")
    missing_db = sorted(db_required - seen)

    missing_b2 = bad_b2 = checked_b2 = 0
    for sha in sorted(b2_required):
        o = want[sha]
        key = o["object_key"] or f"blobs/{sha[:2]}/{sha}"
        proc = c.get_stream(c.SRC_BUCKET(), key, "source")
        h, n = hashlib.sha256(), 0
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
            h.update(chunk); n += len(chunk)
        if proc.wait() != 0:
            missing_b2 += 1; continue
        checked_b2 += 1
        if h.hexdigest() != sha or (o["byte_size"] and n != o["byte_size"]):
            bad_b2 += 1

    print(f"database bytes verified: {rows} blob rows, {len(db_required)} required hashes present")
    print(f"object store bytes verified: {checked_b2} of {len(b2_required)} required objects")
    if missing_db or missing_b2 or bad_b2:
        if missing_db: print(f"::error::{len(missing_db)} required object(s) missing from the database")
        if missing_b2: print(f"::error::{missing_b2} required object(s) missing from the object store")
        if bad_b2:     print(f"::error::{bad_b2} object(s) whose bytes do not match their hash")
        c.fail("backup aborted before upload; nothing written, no completion marker exists")
    print("all required objects present and hash-verified")

if __name__ == "__main__":
    main()
