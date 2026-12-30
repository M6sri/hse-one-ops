#!/usr/bin/env python3
"""Skip an object only when S3 says its bytes exist nowhere.

An attachment_blobs row with empty data_base64 is an index entry: its bytes were
meant to live in the object store. When the object is also absent from the source
bucket, the bytes exist nowhere and no backup can contain them. Only that case is
skipped, with a printed warning, and it is recorded under "skipped" so the
manifest carries it. Every other object still has to be present and hash-verified.
Absence is decided by S3's own error code, never by a timeout or a 403.
"""
import json, os, sys
import common as c


def probe(key):
    r = c.aws(["s3api", "head-object", "--bucket", c.SRC_BUCKET(), "--key", key],
              "source", capture=True)
    if r.returncode == 0:
        return "present"
    m = c.AWS_ERR.search(r.stderr or "")
    code = m.group(1) if m else None
    if code in c.ABSENT_CODES:
        return "absent"
    detail = ""
    lines = [x for x in (r.stderr or "").strip().splitlines() if x.strip()]
    if lines:
        detail = c.redact(lines[-1])[:300]
    c.fail("HEAD %s -> %s: %s" % (key, code or "no-parseable-code", detail))


def main():
    path = sys.argv[1]
    doc = json.load(open(path))
    print("config lengths: bucket=%d endpoint=%d region=%d"
          % (len(os.environ.get("B2_SOURCE_BUCKET") or ""),
             len(os.environ.get("B2_ENDPOINT") or ""),
             len(os.environ.get("B2_REGION") or "")))
    kept, skipped = [], []
    for o in doc["objects"]:
        sources = set(o.get("sources", []))
        store_only = "s3" in sources and not (sources & {"db", "logo"})
        if store_only:
            state = probe(o["object_key"])
            print("store-only object %s (%s bytes): %s"
                  % (o["object_key"], o.get("byte_size"), state))
            if state == "absent":
                skipped.append({"object_key": o["object_key"], "sha256": o["sha256"],
                                "byte_size": o.get("byte_size"),
                                "reason": "bytes exist nowhere: not in the database and absent from the source bucket"})
                print("::warning::skipped, bytes exist nowhere: " + o["object_key"])
                continue
        kept.append(o)
    doc["objects"] = kept
    doc["skipped"] = skipped
    json.dump(doc, open(path, "w"), indent=1)
    print("exception applied: %d required object(s), %d skipped" % (len(kept), len(skipped)))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and skipped:
        with open(summary, "a") as fh:
            fh.write("### skipped objects (bytes exist nowhere)\n")
            for s in skipped:
                fh.write("- `%s` (%s bytes, sha256 %s...)\n"
                         % (s["object_key"], s["byte_size"], s["sha256"][:12]))


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:
        print("::error::exception step failed: %s: %s"
              % (type(exc).__name__, c.redact(str(exc))[:300]))
        sys.exit(1)
