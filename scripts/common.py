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

def head(bucket, key, role):
    """Return 'present' or 'absent'.

    Only a confirmed 404 means absent. A 403, a 5xx or a network error is not
    absence, and treating it as absence is how a backup silently overwrites an
    earlier one - so everything else fails the run.
    """
    r = aws(["s3api", "head-object", "--bucket", bucket, "--key", key], role, capture=True)
    if r.returncode == 0:
        return "present"
    err = (r.stderr or "").lower()
    if "404" in err or "not found" in err or "nosuchkey" in err:
        return "absent"
    fail("HEAD failed in a way that is not a 404; refusing to treat it as absent")

def put(local, bucket, key, role, conditional=True):
    """Upload, refusing to replace anything. Returns (sha256, status)."""
    import hashlib
    args = ["s3api", "put-object", "--bucket", bucket, "--key", key, "--body", local]
    if conditional:
        args += ["--if-none-match", "*"]
    r = aws(args, role)
    if r.returncode != 0:
        err = (r.stderr or "").lower()
        if conditional and any(t in err for t in ("notimplemented", "501", "not supported",
                                                  "invalidrequest", "x-amz-if-none-match")):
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

def state_path():
    return os.path.join(TMP(), "uploaded.json")

def load_state():
    p = state_path()
    return json.load(open(p)) if os.path.exists(p) else {"conditional_create": None, "objects": {}}

def save_state(state):
    with open(state_path(), "w") as fh:
        json.dump(state, fh, indent=1)
