#!/usr/bin/env python3
"""Encrypt and upload the dump and every referenced object, then record what was written.

Rules:
  * the destination key is created, never replaced. If the store supports a
    conditional create we use it and say so; if it does not, we say plainly that
    immutability rests on the unique prefix plus the HEAD check, not on the store;
  * a HEAD that is not a confirmed 404 fails the run (403 and network errors are
    not absence);
  * reads use the source identity only, writes use the destination identity only;
  * plaintext exists in memory only; the only file written is ciphertext;
  * nothing but aggregate counts is printed.
"""
import argparse, base64, csv, hashlib, json, os, subprocess, tempfile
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

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def upload(local, key, state):
    """Upload one ciphertext file, refusing to replace anything."""
    if state["conditional_create"] is not True:
        if c.head(c.DST_BUCKET(), key, "destination") == "present":
            c.fail("an object already exists at this run's key; refusing to overwrite")
    digest, status = c.put(local, c.DST_BUCKET(), key, "destination",
                           conditional=state["conditional_create"] is not False)
    if status == "unsupported":
        state["conditional_create"] = False
        if c.head(c.DST_BUCKET(), key, "destination") == "present":
            c.fail("an object already exists at this run's key; refusing to overwrite")
        digest, status = c.put(local, c.DST_BUCKET(), key, "destination", conditional=False)
        if status != "ok":
            c.fail("upload failed")
    elif state["conditional_create"] is None:
        state["conditional_create"] = True
    return digest

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--expected", required=True)
    a = ap.parse_args()
    want = {o["sha256"]: o for o in json.load(open(a.expected))["objects"]}
    state = c.load_state()
    tmp = c.TMP()
    recipient = os.environ["AGE_RECIPIENT"]
    prefix = os.environ["PREFIX"]

    def encrypt_from_stream(proc, dest):
        age = subprocess.Popen(["age", "-r", recipient, "-o", dest],
                               stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
        h, n = hashlib.sha256(), 0
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
            h.update(chunk); n += len(chunk); age.stdin.write(chunk)
        age.stdin.close()
        if age.wait() != 0:
            c.fail("encryption failed for one object")
        return h.hexdigest(), n

    # ---- the dump first, so a run that dies early still leaves the database ----
    dump = os.path.join(tmp, "database.dump.age")
    dump_key = f"{prefix}/database.dump.age"
    digest = upload(dump, dump_key, state)
    state["dump"] = {"key": dump_key, "sha256": digest, "bytes": os.path.getsize(dump)}

    # ---- objects the app keeps on the object store ----
    b2_first = [s for s in sorted(want) if "s3" in want[s]["sources"]]
    for sha in b2_first:
        o = want[sha]
        src_key = o["object_key"] or f"blobs/{sha[:2]}/{sha}"
        dst_key = f"{prefix}/objects/{src_key}.age"
        if state["conditional_create"] is not True and c.head(c.DST_BUCKET(), dst_key, "destination") == "present":
            c.fail("an object already exists at this run's key; refusing to overwrite")
        src = c.get_stream(c.SRC_BUCKET(), src_key, "source")
        with tempfile.NamedTemporaryFile(suffix=".age", dir=tmp, delete=False) as tf:
            path = tf.name
        got, n = encrypt_from_stream(src, path)
        if src.wait() != 0 or got != sha or (o["byte_size"] and n != o["byte_size"]):
            c.fail("an object changed or vanished between verification and upload")
        state["objects"][dst_key] = {"sha256": upload(path, dst_key, state),
                                     "bytes": os.path.getsize(path), "source_sha256": sha}
        os.unlink(path)

    # ---- objects whose bytes live in the database ----
    remaining = {s for s in want if s not in set(b2_first)}
    if remaining:
        p = psql_stream("COPY (SELECT sha256, data_base64 FROM attachment_blobs) "
                        "TO STDOUT WITH (FORMAT csv);")
        for row in csv.reader(p.stdout):
            if len(row) < 2 or row[0].strip() not in remaining:
                continue
            sha, raw = row[0].strip(), base64.b64decode(row[1])
            if hashlib.sha256(raw).hexdigest() != sha:
                c.fail("an object changed between verification and upload")
            dst_key = f"{prefix}/objects/blobs/{sha[:2]}/{sha}.age"
            if state["conditional_create"] is not True and c.head(c.DST_BUCKET(), dst_key, "destination") == "present":
                c.fail("an object already exists at this run's key; refusing to overwrite")
            with tempfile.NamedTemporaryFile(suffix=".age", dir=tmp, delete=False) as tf:
                path = tf.name
            age = subprocess.Popen(["age", "-r", recipient, "-o", path],
                                   stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
            age.stdin.write(raw); age.stdin.close()
            if age.wait() != 0:
                c.fail("encryption failed for one object")
            state["objects"][dst_key] = {"sha256": upload(path, dst_key, state),
                                         "bytes": os.path.getsize(path), "source_sha256": sha}
            os.unlink(path)
            remaining.discard(sha)
        if p.wait() != 0:
            c.fail("the database stream failed")
    if remaining:
        c.fail(f"{len(remaining)} object(s) could not be read for upload")

    c.save_state(state)
    claim = ("conditional create supported by the store"
             if state["conditional_create"] else
             "conditional create NOT supported; immutability rests on the unique prefix and the HEAD check only")
    print(f"uploaded: 1 dump + {len(state['objects'])} objects; {claim}")

if __name__ == "__main__":
    main()
