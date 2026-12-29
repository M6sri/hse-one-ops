#!/usr/bin/env python3
"""Verify every object a production backup must contain, before anything is uploaded.

Bytes are hashed while they stream: nothing is written to disk and nothing but
aggregate counts is printed. A missing object or a hash mismatch exits non-zero,
so the workflow never reaches the completion marker.
"""
import argparse, base64, csv, hashlib, json, os, subprocess, sys

def psql_stream(sql, pgurl, snapshot):
    """Run SQL as the read-only role inside the exported snapshot; return the process."""
    env = dict(os.environ, PGURL=pgurl, SNAP=snapshot)
    script = ("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
              "SET TRANSACTION SNAPSHOT :'snap';\n" + sql + "\nCOMMIT;\n")
    p = subprocess.Popen(["sh", "-c", 'psql "$PGURL" -v ON_ERROR_STOP=1 -v snap="$SNAP" -q -f -'],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, text=True)
    p.stdin.write(script)
    p.stdin.close()
    return p

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--expected", required=True)
    ap.add_argument("--pgurl", required=True)
    ap.add_argument("--snapshot", required=True)
    ap.add_argument("--src-bucket", required=True)
    ap.add_argument("--endpoint", required=True)
    a = ap.parse_args()

    want = {o["sha256"]: o for o in json.load(open(a.expected))["objects"]}
    db_required = {s for s, o in want.items() if "db" in o["sources"] or "logo" in o["sources"]}
    b2_required = {s for s, o in want.items() if "s3" in o["sources"]}

    # ---- database bytes: one stream, hashed in memory, never on disk ----
    p = psql_stream("COPY (SELECT sha256, byte_size, data_base64 FROM attachment_blobs) "
                    "TO STDOUT WITH (FORMAT csv);", a.pgurl, a.snapshot)
    seen_db, bad_db, rows = set(), [], 0
    for row in csv.reader(p.stdout):
        if len(row) < 3:
            continue
        sha, size, b64 = row[0].strip(), row[1].strip(), row[2]
        raw = base64.b64decode(b64)
        rows += 1
        seen_db.add(sha)
        if hashlib.sha256(raw).hexdigest() != sha:
            bad_db.append(sha)
        elif size.isdigit() and len(raw) != int(size):
            bad_db.append(sha)
    if p.wait() != 0:
        print("::error::the database stream failed"); sys.exit(1)
    if bad_db:
        print(f"::error::{len(bad_db)} database blob(s) whose bytes do not match their stored sha256/byte_size")
        sys.exit(1)
    missing_db = sorted(db_required - seen_db)

    # ---- object store bytes: stream each required object, hash and size ----
    missing_b2, bad_b2, checked_b2 = [], [], 0
    for sha in sorted(b2_required):
        o = want[sha]
        key = o["object_key"] or f"blobs/{sha[:2]}/{sha}"
        proc = subprocess.Popen(
            ["aws", "--endpoint-url", a.endpoint, "s3", "cp", "--only-show-errors",
             f"s3://{a.src_bucket}/{key}", "-"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        h, n = hashlib.sha256(), 0
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
            h.update(chunk); n += len(chunk)
        if proc.wait() != 0:
            missing_b2.append(sha); continue
        checked_b2 += 1
        if h.hexdigest() != sha or (o["byte_size"] and n != o["byte_size"]):
            bad_b2.append(sha)

    print(f"database bytes verified: {rows} blob rows, {len(db_required)} required hashes present")
    print(f"object store bytes verified: {checked_b2} of {len(b2_required)} required objects")
    if missing_db or missing_b2 or bad_b2:
        if missing_db: print(f"::error::{len(missing_db)} required object(s) missing from the database")
        if missing_b2: print(f"::error::{len(missing_b2)} required object(s) missing from the object store")
        if bad_b2:     print(f"::error::{len(bad_b2)} object(s) whose bytes do not match their hash")
        print("::error::backup aborted before upload; nothing was written and no completion marker exists")
        sys.exit(1)
    print("all required objects present and hash-verified")

if __name__ == "__main__":
    main()
