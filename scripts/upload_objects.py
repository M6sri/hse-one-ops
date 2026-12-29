#!/usr/bin/env python3
"""Encrypt and upload the dump and every referenced object, then record what was written.

Rules:
  * every distinct object key is uploaded, even when two keys share one hash;
  * a destination key is created, never replaced. If the store supports a
    conditional create we use it and say so; if it does not, we say plainly that
    the protection rests on the unique prefix and the HEAD check alone;
  * a HEAD that is not a confirmed S3 "no such key" fails the run;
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
    if state["conditional_create"] is not True:
        if c.head(c.DST_BUCKET(), key, "destination") == "present":
            c.fail("an object already exists at this run's key; refusing to overwrite")
    digest, status = c.put(local, c.DST_BUCKET(), key, "destination",
                           conditional=state["conditional_create"] is not False)
    if status == "refused":
        c.fail("the store refused the conditional write because the key already exists")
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

def encrypt_stream(proc, dest, recipient):
    age = subprocess.Popen(["age", "-r", recipient, "-o", dest],
                           stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    h, n = hashlib.sha256(), 0
    for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
        h.update(chunk); n += len(chunk); age.stdin.write(chunk)
    age.stdin.close()
    if age.wait() != 0:
        c.fail("encryption failed for one object")
    return h.hexdigest(), n

def encrypt_bytes(raw, dest, recipient):
    age = subprocess.Popen(["age", "-r", recipient, "-o", dest],
                           stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    age.stdin.write(raw); age.stdin.close()
    if age.wait() != 0:
        c.fail("encryption failed for one object")

def record(state, key, path, source_sha, source_key):
    state["objects"][key] = {"sha256": sha256_file(path), "bytes": os.path.getsize(path),
                             "source_sha256": source_sha, "source_key": source_key}


def probe_conditional_create(tmp):
    """Ask the store, once, whether it really refuses to replace an object.

    A single successful PUT proves nothing: some stores ignore the conditional
    header and quietly overwrite. So the probe writes the same key twice with the
    condition set. If the second write succeeds, the store does not support it and
    the run records that, instead of claiming immutability it does not have.
    """
    probe_path = os.path.join(tmp, "probe.txt")
    with open(probe_path, "w") as fh:
        fh.write("conditional-create probe\n")
    key = f"{os.environ['PREFIX']}/_probe"
    try:
        first, status = c.put(probe_path, c.DST_BUCKET(), key, "destination", conditional=True)
        if status == "unsupported":
            return False
        second, status2 = c.put(probe_path, c.DST_BUCKET(), key, "destination", conditional=True)
        return status2 == "refused"
    except SystemExit:
        # The store could not answer the probe at all; record "not supported"
        # rather than aborting a backup over a capability question.
        return False

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--expected", required=True)
    a = ap.parse_args()
    doc = json.load(open(a.expected))
    objects = doc["objects"]
    if not objects:
        c.fail("the expected object list is empty")
    state = c.load_state()
    tmp, recipient, prefix = c.TMP(), os.environ["AGE_RECIPIENT"], os.environ["PREFIX"]
    if state.get("conditional_create") is None:
        state["conditional_create"] = probe_conditional_create(tmp)
        print("conditional create probe: "
              + ("the store refused the second write, so it is supported"
                 if state["conditional_create"] else
                 "the store accepted the second write, so it does NOT enforce it"))

    dump = os.path.join(tmp, "database.dump.age")
    dump_key = f"{prefix}/database.dump.age"
    state["dump"] = {"key": dump_key, "sha256": upload(dump, dump_key, state),
                     "bytes": os.path.getsize(dump)}

    # ---- objects whose bytes are on the object store ----
    on_store = [o for o in objects if "s3" in o["sources"]]
    for o in on_store:
        dst_key = f"{prefix}/objects/{o['object_key']}.age"
        if state["conditional_create"] is not True and c.head(c.DST_BUCKET(), dst_key, "destination") == "present":
            c.fail("an object already exists at this run's key; refusing to overwrite")
        src = c.get_stream(c.SRC_BUCKET(), o["object_key"], "source")
        with tempfile.NamedTemporaryFile(suffix=".age", dir=tmp, delete=False) as tf:
            path = tf.name
        got, n = encrypt_stream(src, path, recipient)
        if src.wait() != 0 or got != o["sha256"] or (o["byte_size"] is not None and n != o["byte_size"]):
            c.fail("an object changed or vanished between verification and upload")
        upload(path, dst_key, state)
        record(state, dst_key, path, o["sha256"], o["object_key"])
        os.unlink(path)

    # ---- objects whose bytes live in the database, including legacy aliases ----
    pending = [o for o in objects if "s3" not in o["sources"]]
    by_sha = {}
    for o in pending:
        by_sha.setdefault(o["sha256"], []).append(o)
    done = 0
    if pending:
        p = psql_stream("COPY (SELECT sha256, data_base64 FROM attachment_blobs) "
                        "TO STDOUT WITH (FORMAT csv);")
        for row in csv.reader(p.stdout):
            if len(row) < 2 or row[0].strip() not in by_sha:
                continue
            sha, raw = row[0].strip(), base64.b64decode(row[1])
            if hashlib.sha256(raw).hexdigest() != sha:
                c.fail("an object changed between verification and upload")
            for o in by_sha.pop(sha):
                dst_key = f"{prefix}/objects/{o['object_key']}.age"
                if state["conditional_create"] is not True and c.head(c.DST_BUCKET(), dst_key, "destination") == "present":
                    c.fail("an object already exists at this run's key; refusing to overwrite")
                with tempfile.NamedTemporaryFile(suffix=".age", dir=tmp, delete=False) as tf:
                    path = tf.name
                encrypt_bytes(raw, path, recipient)
                upload(path, dst_key, state)
                record(state, dst_key, path, sha, o["object_key"])
                os.unlink(path)
                done += 1
        if p.wait() != 0:
            c.fail("the database stream failed")
    if by_sha:
        c.fail(f"{len(by_sha)} hash(es) could not be read for upload")

    c.save_state(state)
    claim = ("conditional create supported by the store"
             if state["conditional_create"] else
             "conditional create NOT supported; immutability rests on the unique prefix and the HEAD check only")
    print(f"uploaded: 1 dump + {len(on_store) + done} objects ({len(objects)} keys); {claim}")

if __name__ == "__main__":
    main()
