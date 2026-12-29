#!/usr/bin/env python3
"""Encrypt and upload every referenced object into the backup bucket, then stop.

Order and rules:
  * destination key is checked first: an existing key is never overwritten;
  * bytes are read from the object store when the app keeps them there, otherwise
    from the database inside the exported snapshot;
  * each object is hashed again on the way through, so a changed or vanished
    object fails the run instead of producing a backup with a hole;
  * plaintext exists only in memory: the temp file on disk is ciphertext.
Only aggregate counts are printed.
"""
import argparse, base64, csv, hashlib, json, os, subprocess, sys, tempfile

def sh(cmd, **kw):
    return subprocess.Popen(cmd, **kw)

def psql_stream(sql, pgurl, snapshot):
    env = dict(os.environ, PGURL=pgurl, SNAP=snapshot)
    script = ("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
              "SET TRANSACTION SNAPSHOT :'snap';\n" + sql + "\nCOMMIT;\n")
    p = subprocess.Popen(["sh", "-c", 'psql "$PGURL" -v ON_ERROR_STOP=1 -v snap="$SNAP" -q -f -'],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, text=True)
    p.stdin.write(script); p.stdin.close()
    return p

def key_exists(bucket, key, endpoint):
    return subprocess.run(["aws", "--endpoint-url", endpoint, "s3api", "head-object",
                           "--bucket", bucket, "--key", key],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

def upload(local, bucket, key, endpoint):
    r = subprocess.run(["aws", "--endpoint-url", endpoint, "s3", "cp", "--only-show-errors",
                        "--no-progress", local, f"s3://{bucket}/{key}"],
                       stdout=subprocess.DEVNULL)
    if r.returncode != 0:
        print("::error::upload failed for one object"); sys.exit(1)

def encrypt_stream(src_proc, recipient, dest_path):
    """Pipe src_proc.stdout through age into dest_path. Returns (sha256, bytes) of the source."""
    age = sh(["age", "-r", recipient, "-o", dest_path], stdin=subprocess.PIPE,
             stdout=subprocess.DEVNULL)
    h, n = hashlib.sha256(), 0
    for chunk in iter(lambda: src_proc.stdout.read(1 << 20), b""):
        h.update(chunk); n += len(chunk); age.stdin.write(chunk)
    age.stdin.close()
    if age.wait() != 0:
        print("::error::encryption failed for one object"); sys.exit(1)
    return h.hexdigest(), n

def main():
    ap = argparse.ArgumentParser()
    for f in ("--expected", "--src-bucket", "--endpoint", "--dst-bucket", "--prefix",
              "--recipient", "--pgurl", "--snapshot", "--tmp"):
        ap.add_argument(f, required=True)
    a = ap.parse_args()
    want = {o["sha256"]: o for o in json.load(open(a.expected))["objects"]}
    b2_first = [s for s in sorted(want) if "s3" in want[s]["sources"]]
    db_rest = [s for s in sorted(want) if s not in set(b2_first)]

    done = 0
    # ---- objects the app keeps on the object store ----
    for sha in b2_first:
        o = want[sha]
        src_key = o["object_key"] or f"blobs/{sha[:2]}/{sha}"
        dst_key = f'{a.prefix}/objects/{src_key}.age'
        if key_exists(a.dst_bucket, dst_key, a.endpoint):
            print("::error::refusing to overwrite an existing backup object"); sys.exit(1)
        src = sh(["aws", "--endpoint-url", a.endpoint, "s3", "cp", "--only-show-errors",
                  f"s3://{a.src_bucket}/{src_key}", "-"], stdout=subprocess.PIPE,
                 stderr=subprocess.DEVNULL)
        with tempfile.NamedTemporaryFile(suffix=".age", dir=a.tmp, delete=False) as tf:
            path = tf.name
        got, n = encrypt_stream(src, a.recipient, path)
        if src.wait() != 0 or got != sha or (o["byte_size"] and n != o["byte_size"]):
            print("::error::an object changed or vanished between verification and upload"); sys.exit(1)
        upload(path, a.dst_bucket, dst_key, a.endpoint); os.unlink(path); done += 1

    # ---- objects whose bytes live in the database, one stream for all of them ----
    remaining = set(db_rest)
    if remaining:
        p = psql_stream("COPY (SELECT sha256, data_base64 FROM attachment_blobs) "
                        "TO STDOUT WITH (FORMAT csv);", a.pgurl, a.snapshot)
        for row in csv.reader(p.stdout):
            if len(row) < 2 or row[0].strip() not in remaining:
                continue
            sha, raw = row[0].strip(), base64.b64decode(row[1])
            dst_key = f'{a.prefix}/objects/blobs/{sha[:2]}/{sha}.age'
            if key_exists(a.dst_bucket, dst_key, a.endpoint):
                print("::error::refusing to overwrite an existing backup object"); sys.exit(1)
            with tempfile.NamedTemporaryFile(suffix=".age", dir=a.tmp, delete=False) as tf:
                path = tf.name
            age = sh(["age", "-r", a.recipient, "-o", path], stdin=subprocess.PIPE,
                     stdout=subprocess.DEVNULL)
            age.stdin.write(raw); age.stdin.close()
            if age.wait() != 0:
                print("::error::encryption failed for one object"); sys.exit(1)
            if hashlib.sha256(raw).hexdigest() != sha:
                print("::error::an object changed between verification and upload"); sys.exit(1)
            upload(path, a.dst_bucket, dst_key, a.endpoint); os.unlink(path)
            remaining.discard(sha); done += 1
        if p.wait() != 0:
            print("::error::the database stream failed"); sys.exit(1)
    if remaining:
        print(f"::error::{len(remaining)} object(s) could not be read for upload"); sys.exit(1)
    print(f"objects uploaded encrypted: {done}")

if __name__ == "__main__":
    main()
