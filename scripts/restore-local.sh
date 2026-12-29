#!/usr/bin/env bash
# hse-one-ops/scripts/restore-local.sh
# Owner-side restore. Runs on the owner's machine or phone, NEVER in CI, because
# the age private key must not exist anywhere near a public repository.
#
# It restores into one fixed, allow-listed private temporary database. A name that
# happens to contain "restore" is not proof of anything, so host, database, project
# and role are checked against values the owner sets locally, the production host
# is refused, and the target must be empty.
set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
usage: restore-local.sh --manifest <manifest.json.age> --key <age-identity.txt> \
                        --dump <database.dump.age> --complete <_COMPLETE> \
                        --objects-dir <dir of downloaded *.age objects> --out <dir>

Environment, set locally and never committed:
  RESTORE_ALLOWED_PROJECT   the private temporary project name or id
  RESTORE_ALLOWED_HOST      its host, exactly
  RESTORE_ALLOWED_DB        its database name, exactly
  RESTORE_ALLOWED_ROLE      the role to connect as, exactly
  RESTORE_FORBIDDEN_HOSTS   comma-separated hosts never to touch (production, the app)
  RESTORE_SSL_MODE          defaults to verify-full

The password is typed at the prompt and written to a 0600 PGPASSFILE. It never
appears in a command line, in this file, or in any log.
EOF
  exit 2
}

MANIFEST=""; KEY=""; DUMP=""; COMPLETE=""; OBJDIR=""; OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --manifest) MANIFEST="$2"; shift 2;;
    --key) KEY="$2"; shift 2;;
    --dump) DUMP="$2"; shift 2;;
    --complete) COMPLETE="$2"; shift 2;;
    --objects-dir) OBJDIR="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    -h|--help) usage;;
    *) echo "unknown argument: $1"; usage;;
  esac
done
for v in "$MANIFEST" "$KEY" "$DUMP" "$COMPLETE" "$OBJDIR" "$OUT"; do [ -n "$v" ] || usage; done
for f in "$MANIFEST" "$KEY" "$DUMP" "$COMPLETE"; do [ -f "$f" ] || { echo "missing file: $f"; exit 1; }; done
[ -d "$OBJDIR" ] || { echo "missing objects directory: $OBJDIR"; exit 1; }

: "${RESTORE_ALLOWED_PROJECT:?set RESTORE_ALLOWED_PROJECT}"
: "${RESTORE_ALLOWED_HOST:?set RESTORE_ALLOWED_HOST}"
: "${RESTORE_ALLOWED_DB:?set RESTORE_ALLOWED_DB}"
: "${RESTORE_ALLOWED_ROLE:?set RESTORE_ALLOWED_ROLE}"
: "${RESTORE_FORBIDDEN_HOSTS:?set RESTORE_FORBIDDEN_HOSTS}"
case "$KEY" in *"/repos/"*) echo "refusing: the age key looks like it lives in a repository"; exit 1;; esac
case ",$RESTORE_FORBIDDEN_HOSTS," in
  *",$RESTORE_ALLOWED_HOST,"*) echo "refusing: the allowed host is also listed as forbidden"; exit 1;;
esac

TMP="$(mktemp -d)"; chmod 700 "$TMP"
cleanup() { rm -rf "$TMP"; unset PGPASSWORD 2>/dev/null || true; }
trap cleanup EXIT INT TERM
mkdir -p "$OUT"

echo "1/9 verifying the marker, the manifest and the dump ciphertext"
python3 - "$MANIFEST" "$DUMP" "$COMPLETE" <<'PY'
import hashlib, json, sys
man, dump, comp = sys.argv[1:4]
h = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
marker = json.load(open(comp))
if marker.get("complete") is not True:
    sys.exit("refusing: the completion marker does not say complete")
if h(man) != marker["manifest_sha256"] or len(open(man, "rb").read()) != marker["manifest_bytes"]:
    sys.exit("refusing: the manifest file does not match the marker")
if h(dump) != marker["dump_sha256"] or len(open(dump, "rb").read()) != marker["dump_bytes"]:
    sys.exit("refusing: the dump file does not match the marker")
print("   marker matches the manifest and the dump (sha256 and size)")
PY

echo "2/9 decrypting the manifest"
age -d -i "$KEY" -o "$TMP/manifest.json" "$MANIFEST"
python3 - "$TMP/manifest.json" "$COMPLETE" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); marker = json.load(open(sys.argv[2]))
if m.get("format") != "hse-one-backup/3":
    sys.exit("refusing: unexpected manifest format")
if m["prefix"] != marker["prefix"]:
    sys.exit("refusing: the manifest and the marker describe different backups")
if not m.get("table_facts"):
    sys.exit("refusing: the manifest carries no snapshot facts")
print(f"   backup {m['created_utc']} commit {m['commit'][:7]}: {m['counts']['objects']} objects, "
      f"{m['counts']['tables']} tables, {m['counts']['rows']} rows")
PY

echo "3/9 staging and verifying every object before anything touches the database"
python3 - "$TMP/manifest.json" "$OBJDIR" "$OUT" "$KEY" <<'PY'
import hashlib, json, os, subprocess, sys
m = json.load(open(sys.argv[1])); objdir, out, key = sys.argv[2], sys.argv[3], sys.argv[4]
out_root = os.path.realpath(out)
bad, staged, seen_paths = [], 0, set()
for o in m["objects"]:
    # The object keeps its path inside the backup prefix, so a downloaded tree can
    # be used as-is; a flat directory of files still works as a fallback.
    rel = o["backup_key"].split("/objects/", 1)[-1]
    if rel.startswith("/") or ".." in rel.split("/"):
        bad.append("an object path in the manifest escapes the objects directory"); continue
    local = os.path.join(objdir, rel)
    if not os.path.isfile(local):
        local = os.path.join(objdir, os.path.basename(o["backup_key"]))
    if not os.path.isfile(local):
        bad.append("missing encrypted object for one entry"); continue
    if os.path.getsize(local) != o["ciphertext_bytes"]:
        bad.append("ciphertext size does not match the manifest"); continue
    h = hashlib.sha256()
    with open(local, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    if h.hexdigest() != o["ciphertext_sha256"]:
        bad.append("ciphertext hash does not match the manifest"); continue
    dest = os.path.realpath(os.path.join(out_root, o["object_key"]))
    if os.path.commonpath([out_root, dest]) != out_root:
        bad.append("an object key would write outside the restore directory"); continue
    if dest in seen_paths:
        bad.append("two objects collide on one destination path"); continue
    seen_paths.add(dest)
    if os.path.exists(dest):
        bad.append("a destination file already exists; refusing to overwrite"); continue
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "wb") as fh:
        p = subprocess.Popen(["age", "-d", "-i", key, local], stdout=fh, stderr=subprocess.DEVNULL)
        if p.wait() != 0:
            bad.append("an object did not decrypt"); continue
    h = hashlib.sha256(); n = 0
    with open(dest, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk); n += len(chunk)
    if h.hexdigest() != o["sha256"] or (o["byte_size"] is not None and n != o["byte_size"]):
        bad.append("an object does not match its recorded hash or size")
    staged += 1
print(f"   objects staged: {staged} of {len(m['objects'])}")
if bad:
    for b in sorted(set(bad))[:6]:
        print("     " + b)
    sys.exit("refusing: the object set is incomplete or damaged")
PY

echo "4/9 checking the target is the allow-listed private database and nothing else"
for v in $(env | sed -n 's/^\(PG[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
export PGHOST="$RESTORE_ALLOWED_HOST" PGDATABASE="$RESTORE_ALLOWED_DB" PGUSER="$RESTORE_ALLOWED_ROLE"
export PGSSLMODE="${RESTORE_SSL_MODE:-verify-full}" PGCONNECT_TIMEOUT=20 PGAPPNAME=restore-local
case "$RESTORE_ALLOWED_HOST" in
  127.0.0.1|localhost|::1) [ "$PGSSLMODE" = "verify-full" ] && { PGSSLMODE=disable; echo "   note: loopback target, TLS disabled"; };;
esac
export PGSSLMODE PGPASSFILE="$TMP/pgpass"
read -r -s -p "password for $RESTORE_ALLOWED_ROLE: " PGPASSWORD; echo
printf '%s:%s:%s:%s:%s\n' "$PGHOST" "${PGPORT:-5432}" "$PGDATABASE" "$PGUSER" \
  "$(printf '%s' "$PGPASSWORD" | sed 's/\\/\\\\/g; s/:/\\:/g')" > "$PGPASSFILE"
chmod 600 "$PGPASSFILE"; unset PGPASSWORD
actual="$(psql -X -Atq -F'|' -c "select current_database(), current_user, current_setting('server_version')")"
IFS='|' read -r adb auser aver <<<"$actual"
echo "   connected: db=$adb user=$auser server=$aver (project $RESTORE_ALLOWED_PROJECT)"
[ "$adb" = "$RESTORE_ALLOWED_DB" ] || { echo "refusing: connected to '$adb', not the allow-listed database"; exit 1; }
[ "$auser" = "$RESTORE_ALLOWED_ROLE" ] || { echo "refusing: connected as '$auser', not the allow-listed role"; exit 1; }
tables="$(psql -X -Atq -c "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
                            where c.relkind='r' and n.nspname in ('public','drizzle')")"
[ "$tables" = "0" ] || { echo "refusing: the target already has $tables tables; it must be empty"; exit 1; }
echo "   target is empty and allow-listed"

echo "5/9 authenticating the whole dump ciphertext before anything is restored"
age -d -i "$KEY" -o /dev/null "$DUMP" || { echo "refusing: the ciphertext did not authenticate end to end"; exit 1; }
echo "   full age authentication passed"

echo "6/9 restoring in a single transaction"
age -d -i "$KEY" "$DUMP" | pg_restore --dbname "$PGDATABASE" --no-owner --no-privileges \
  --exit-on-error --single-transaction

echo "7/9 comparing schema, table set, counts and content digests"
# shellcheck source=lib/schema_norm.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/schema_norm.sh"
schema="$(pg_dump --schema-only --no-owner --no-privileges | norm_schema | sha256sum | awk '{print $1}')"
python3 - "$TMP/manifest.json" "$schema" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
print(f"   schema digest restored={sys.argv[2][:16]}... expected={m['schema_sha256'][:16]}...")
if sys.argv[2] != m["schema_sha256"]:
    sys.exit("refusing: the restored schema does not match the backup")
PY

echo "8/9 verifying every table against the snapshot facts"
python3 scripts/verify_restored.py --manifest "$TMP/manifest.json"

echo "9/9 done: '$RESTORE_ALLOWED_DB' on '$RESTORE_ALLOWED_HOST', objects in '$OUT'."
echo "   No connection to the app, no connection to Vercel, nothing written to production."
echo "   Drop the temporary database and delete '$OUT' when you have finished checking."

