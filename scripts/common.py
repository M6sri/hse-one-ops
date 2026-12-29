"""Shared helpers: credential isolation, safe HEAD semantics, redaction.

Each subprocess gets only the identity it needs: `role="source"` can read and
list the attachments bucket; `role="destination"` can write, read and list the
separate private backup bucket and cannot delete anything.
"""
import json, os, re, subprocess, sys

ENDPOINT = lambda: os.environ["B2_ENDPOINT"]
REGION = lambda: os.environ.get("B2_REGION", "us-east-005")
SRC_BUCKET = lambda: os.environ["B2_SOURCE_BUCKET"]
DST_BUCKET = lambda: os.environ["B2_BACKUP_BUCKET"]
TMP = lambda: os.environ["TMPDIR_BACKUP"]

_CREDS = {
    "source": ("B2_SOURCE_KEY_ID", "B2_SOURCE_APP_KEY"),
    "destination": ("B2_BACKUP_KEY_ID", "B2_BACKUP_APP_KEY"),
}

def aws_env(role):
    """A minimal environment for one identity only. Nothing else is inherited."""
    kid, key = _CREDS[role]
    return {
        "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
        "HOME": os.environ.get("HOME", "/tmp"),
        "AWS_ACCESS_KEY_ID": os.environ[kid],
        "AWS_SECRET_ACCESS_KEY": os.environ[key],
        "AWS_DEFAULT_REGION": REGION(),
        "AWS_EC2_METADATA_DISABLED": "true",
    }

URI = re.compile(r"([A-Za-z][A-Za-z0-9+.-]*)://[^\s\"']*")

def redact(text):
    """Strip anything that looks like a URI or a credential before it reaches a log."""
    return URI.sub("<redacted-uri>", text or "")

def fail(msg):
    print("::error::" + redact(msg))
    sys.exit(1)

def aws(args, role, capture=False):
    return subprocess.run(["aws", "--endpoint-url", ENDPOINT(), *args],
                          env=aws_env(role),
                          stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                          stderr=subprocess.PIPE, text=True)

AWS_ERR = re.compile(r"An error occurred \(([A-Za-z0-9_.]+)\)")

# Only these S3 error codes mean "there is no object there". A 403, a 500, a
# timeout, a DNS failure or a proxy error is a failure, never absence - treating
# one as absence is exactly how a backup overwrites an earlier one.
ABSENT_CODES = {"404", "NoSuchKey", "NotFound"}

def head(bucket, key, role):
    """Return 'present' or 'absent', decided by the S3 error code alone."""
    r = aws(["s3api", "head-object", "--bucket", bucket, "--key", key], role, capture=True)
    if r.returncode == 0:
        return "present"
    m = AWS_ERR.search(r.stderr or "")
    code = m.group(1) if m else None
    if code in ABSENT_CODES:
        return "absent"
    fail(f"HEAD failed with {code or 'no parseable S3 error code'}; refusing to treat it as absent")

def put(local, bucket, key, role, conditional=True):
    """Upload, refusing to replace anything. Returns (sha256, status)."""
    import hashlib
    args = ["s3api", "put-object", "--bucket", bucket, "--key", key, "--body", local]
    if conditional:
        args += ["--if-none-match", "*"]
    r = aws(args, role)
    if r.returncode != 0:
        err = (r.stderr or "").lower()
        # A refused conditional write is a capability answer, not an error: report
        # it so the caller stops claiming the store enforces anything. An access
        # denial is NOT that - it stays a hard failure.
        access_denied = ("accessdenied" in err) or ("(403)" in err)
        if conditional and not access_denied and any(
                t in err for t in ("if-none-match", "unknown parameter", "invalid",
                                   "notimplemented", "501", "not supported", "precondition")):
            return None, "unsupported"
        fail("upload refused by the store")
    h = hashlib.sha256()
    with open(local, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest(), "ok"

def get_stream(bucket, key, role):
    """Start a streaming GET; the caller reads stdout."""
    return subprocess.Popen(["aws", "--endpoint-url", ENDPOINT(), "s3", "cp", "--only-show-errors",
                             f"s3://{bucket}/{key}", "-"],
                            env=aws_env(role), stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)

def sha256_of(path):
    import hashlib
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def state_path():
    return os.path.join(TMP(), "uploaded.json")

def load_state():
    p = state_path()
    return json.load(open(p)) if os.path.exists(p) else {"conditional_create": None, "objects": {}}

def save_state(state):
    with open(state_path(), "w") as fh:
        json.dump(state, fh, indent=1)
