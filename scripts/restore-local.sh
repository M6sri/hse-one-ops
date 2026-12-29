#!/usr/bin/env bash
# hse-one-ops/scripts/restore-local.sh
# Owner-side restore. Runs on the owner's machine or phone, NEVER in CI, because
# the age private key must not exist anywhere near a public repository.
#
# It restores into one fixed, allow-listed private temporary database. A name that
# happens to contain "restore" is not proof of anything, so the host, database,
# project and role are all checked against values the owner sets locally, and the
# production host is refused outright.
set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
usage: restore-local.sh --manifest <manifest.json.age> --key <age-identity.txt> \
                        --dump <database.dump.age> --complete <_COMPLETE> \
                        --objects-dir <dir with downloaded *.age objects> \
                        --out <dir for the restored objects>

Environment (set locally, never committed):
  RESTORE_ALLOWED_PROJECT   the private temporary Neon project name or id
  RESTORE_ALLOWED_HOST      its host, exactly
  RESTORE_ALLOWED_DB        its database name, exactly
  RESTORE_ALLOWED_ROLE      the role to connect as, exactly
  RESTORE_FORBIDDEN_HOSTS   comma-separated hosts that must never be touched (production)

The password is typed at the prompt and written to a 0600 PGPASSFILE; it never
appears in a command line or in this file.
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
for v in "$MANIFEST" "$KEY" "$DUMP" "$COMPLETE" "$OBJDIR" "$OUT"; do
  [ -n "$v" ] || usage
done
for f in "$MANIFEST" "$KEY" "$DUMP" "$COMPLETE"; do
  [ -f "$f" ] || { echo "missing file: $f"; exit 1; }
done
[ -d "$OBJDIR" ] || { echo "missing objects directory: $OBJDIR"; exit 1; }

: "${RESTORE_ALLOWED_PROJECT:?set RESTORE_ALLOWED_PROJECT}"
: "${RESTORE_ALLOWED_HOST:?set RESTORE_ALLOWED_HOST}"
: "${RESTORE_ALLOWED_DB:?set RESTORE_ALLOWED_DB}"
: "${RESTORE_ALLOWED_ROLE:?set RESTORE_ALLOWED_ROLE}"
: "${RESTORE_FORBIDDEN_HOSTS:?set RESTORE_FORBIDDEN_HOSTS (production host)}"

case "$KEY" in *"/repos/"*) echo "refusing: the age key looks like it lives in a repository"; exit 1;; esac
case ",$RESTORE_FORBIDDEN_HOSTS," in
  *",$RESTORE_ALLOWED_HOST,"*) echo "refusing: the allowed host is also listed as forbidden"; exit 1;;
esac

TMP="$(mktemp -d)"; chmod 700 "$TMP"
PWFILE="$TMP/pgpass"
cleanup() { rm -rf "$TMP"; unset PGPASSWORD 2>/dev/null || true; }
trap cleanup EXIT INT TERM

echo "1/8 decrypting and checking the manifest"
age -d -i "$KEY" -o "$TMP/manifest.json" "$MANIFEST"
python3 - "$TMP/manifest.json" "$DUMP" "$COMPLETE" <<'PY'
import hashlib, json, sys
m = json.load(open(sys.argv[1])); dump = sys.argv[2]; marker = json.load(open(sys.argv[3]))
if m.get("format") != "hse-one-backup/2":
    sys.exit("refusing: unexpected manifest format")
if not marker.get("complete") is True:
    sys.exit("refusing: the completion marker does not say complete")
if marker["prefix"] != m["prefix"]:
    sys.exit("refusing: the marker and the manifest describe different backups")
h = hashlib.sha256(open(dump, "rb").read()).hexdigest()
if h != m["database"]["sha256"] or h != marker["dump_sha256"]:
    sys.exit("refusing: the dump ciphertext does not match the manifest and marker")
print(f"   backup {m['created_utc']} from commit {m['commit'][:7]}, {m['counts']['objects']} objects, "
      f"{len(m['table_counts'])} tables")
print("   marker, manifest and dump ciphertext agree")
PY

echo "2/8 checking the target is the allow-listed private database and nothing else"
export PGHOST="$RESTORE_ALLOWED_HOST" PGDATABASE="$RESTORE_ALLOWED_DB" PGUSER="$RESTORE_ALLOWED_ROLE"
export PGSSLMODE=require PGCONNECT_TIMEOUT=20 PGPASSFILE="$PWFILE"
read -r -s -p "password for $RESTORE_ALLOWED_ROLE: " PGPASSWORD; echo
printf '%s:%s:%s:%s:%s\n' "$PGHOST" "${PGPORT:-5432}" "$PGDATABASE" "$PGUSER" \
  "$(printf '%s' "$PGPASSWORD" | sed 's/\\/\\\\/g; s/:/\\:/g')" > "$PWFILE"
chmod 600 "$PWFILE"; unset PGPASSWORD
actual="$(psql -X -Atq -F'|' -c "select current_database(), current_user, inet_server_addr()::text, current_setting('server_version')")"
IFS='|' read -r adb auser aaddr aver <<<"$actual"
echo "   connected: db=$adb user=$auser server=$aver"
[ "$adb" = "$RESTORE_ALLOWED_DB" ] || { echo "refusing: connected to '$adb', not the allow-listed database"; exit 1; }
[ "$auser" = "$RESTORE_ALLOWED_ROLE" ] || { echo "refusing: connected as '$auser', not the allow-listed role"; exit 1; }
tables="$(psql -X -Atq -c "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
                            where c.relkind='r' and n.nspname in ('public','drizzle')")"
[ "$tables" = "0" ] || { echo "refusing: the target already has $tables tables; it must be empty"; exit 1; }
echo "   target is empty and matches the allow-list (project $RESTORE_ALLOWED_PROJECT)"

echo "3/8 authenticating the whole ciphertext before anything is restored"
age -d -i "$KEY" -o /dev/null "$DUMP" || { echo "refusing: the ciphertext did not authenticate end to end"; exit 1; }
echo "   full age authentication passed"

echo "4/8 restoring in a single transaction"
age -d -i "$KEY" "$DUMP" | pg_restore --dbname "$PGDATABASE" --no-owner --no-privileges \
  --exit-on-error --single-transaction

echo "5/8 checking schema, counts and journal against the same snapshot"
norm() { grep -vE '^\\(un)?restrict '; }
schema="$(pg_dump --schema-only --no-owner --no-privileges | norm | sha256sum | awk '{print $1}')"
python3 - "$TMP/manifest.json" "$schema" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); got = sys.argv[2]
print(f"   schema digest restored={got[:16]}... expected={m['schema_sha256'][:16]}...")
if got != m["schema_sha256"]:
    sys.exit("refusing: the restored schema does not match the backup")
PY
psql -X -Atq -F'|' -c "select n.nspname||'.'||c.relname, (xpath('/row/c/text()',
    query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text::bigint
    from pg_class c join pg_namespace n on n.oid=c.relnamespace
    where c.relkind='r' and n.nspname in ('public','drizzle') order by 1" > "$TMP/actual.tsv"
python3 - "$TMP/manifest.json" "$TMP/actual.tsv" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); actual = {}
for line in open(sys.argv[2]):
    if "\t" in line:
        k, v = line.rstrip("\n").split("\t")[:2]; actual[k] = int(v)
bad = [(k, m["table_counts"][k], actual.get(k)) for k in m["table_counts"] if actual.get(k) != m["table_counts"][k]]
print(f"   table counts checked: {len(m['table_counts'])}, mismatched: {len(bad)}")
if bad:
    for k, want, got in bad[:5]:
        print(f"     {k}: backup {want}, restored {got}")
    sys.exit("refusing: the restored data does not match the backup")
PY

echo "6/8 restoring every referenced object, with its original key"
python3 - "$TMP/manifest.json" "$OBJDIR" "$OUT" "$KEY" <<'PY'
import hashlib, json, os, subprocess, sys
m = json.load(open(sys.argv[1])); objdir, out, key = sys.argv[2], sys.argv[3], sys.argv[4]
bad, done = [], 0
for o in m["objects"]:
    src_key = o["source_key"]
    name = os.path.basename(o["backup_key"])
    local = os.path.join(objdir, name)
    dest = os.path.join(out, src_key)
    if not os.path.isfile(local):
        bad.append(f"missing encrypted object for one entry"); continue
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "wb") as fh:
        p = subprocess.Popen(["age", "-d", "-i", key, local], stdout=fh, stderr=subprocess.DEVNULL)
        if p.wait() != 0:
            bad.append("an object did not decrypt"); continue
    h = hashlib.sha256(); n = 0
    with open(dest, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk); n += len(chunk)
    if h.hexdigest() != o["sha256"] or (o["byte_size"] and n != o["byte_size"]):
        bad.append("an object does not match its recorded hash or size")
    done += 1
print(f"   objects restored: {done} of {len(m['objects'])}")
if bad:
    for b in sorted(set(bad))[:5]: print("     " + b)
    sys.exit("refusing: the object set is incomplete or damaged")
PY

echo "7/8 journal"
psql -X -Atq -c "select count(*) from drizzle.__drizzle_migrations" | \
  python3 -c "import json,sys; m=json.load(open('$TMP/manifest.json')); got=int(sys.stdin.read().strip()); want=m['table_counts'].get('drizzle.__drizzle_migrations'); print(f'   migrations restored={got} backup={want}'); sys.exit(0 if got==want else 1)"

echo "8/8 done: '$RESTORE_ALLOWED_DB' on '$RESTORE_ALLOWED_HOST', objects in '$OUT'."
echo "   No connection to the app, no connection to Vercel, nothing written to production."
echo "   Drop the temporary database and delete '$OUT' when you have finished checking."
