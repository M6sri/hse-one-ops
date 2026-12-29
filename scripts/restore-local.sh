#!/usr/bin/env bash
# hse-one-ops/scripts/restore-local.sh
# Owner-side restore. Runs on the owner's machine or phone, NEVER in CI, because
# the age private key must not exist anywhere near a public repository.
#
# It restores into a throwaway database you name, and refuses anything that looks
# like production. It never writes to the app database and never talks to Vercel.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: restore-local.sh --manifest <manifest.json.age> --key <age-identity.txt> \
                        --dump <database.dump.age> --target <postgres-url> \
                        --i-understand

  --manifest      encrypted manifest downloaded from the backup prefix
  --key           your age private key file (never committed, never in CI)
  --dump          encrypted database dump from the same prefix
  --target        connection URL of a NEW empty database, e.g.
                  postgres://user:pass@host/restore_20261229
  --i-understand  required: acknowledges this writes into the target database

Refuses to run when the target database is named neondb or does not contain
"restore". Create the target first (a Neon branch or a local Postgres), keep it
private, and drop it when you are done.
EOF
  exit 2
}

MANIFEST=""; KEY=""; DUMP=""; TARGET=""; ACK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --manifest) MANIFEST="$2"; shift 2;;
    --key) KEY="$2"; shift 2;;
    --dump) DUMP="$2"; shift 2;;
    --target) TARGET="$2"; shift 2;;
    --i-understand) ACK=1; shift;;
    -h|--help) usage;;
    *) echo "unknown argument: $1"; usage;;
  esac
done
[ -n "$MANIFEST" ] && [ -n "$KEY" ] && [ -n "$DUMP" ] && [ -n "$TARGET" ] && [ -n "$ACK" ] || usage
for f in "$MANIFEST" "$KEY" "$DUMP"; do [ -f "$f" ] || { echo "missing file: $f"; exit 1; }; done
case "$KEY" in *"/repos/"*) echo "refusing: the key looks like it lives in a repository"; exit 1;; esac

DBNAME="${TARGET##*/}"; DBNAME="${DBNAME%%\?*}"
case "$DBNAME" in
  neondb|*prod*) echo "refusing: '$DBNAME' looks like production. Restore goes into a throwaway database."; exit 1;;
  *restore*) ;;
  *) echo "refusing: the target database name must contain 'restore' (got '$DBNAME')"; exit 1;;
esac

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

echo "1/4 decrypting the manifest"
age -d -i "$KEY" -o "$TMP/manifest.json" "$MANIFEST"
python3 - "$TMP/manifest.json" "$DUMP" <<'PY'
import hashlib, json, sys
m = json.load(open(sys.argv[1]))
d = sys.argv[2]
h = hashlib.sha256(open(d, "rb").read()).hexdigest()
print(f"   backup created {m['created_utc']} from commit {m['commit'][:7]}")
print(f"   objects in manifest: {m['counts']['objects']}")
if h != m["database"]["sha256"]:
    print("   ciphertext hash does not match the manifest - refusing to restore"); sys.exit(1)
print("   dump ciphertext matches the manifest")
PY

echo "2/4 restoring into $DBNAME (single transaction; nothing partial is left behind)"
age -d -i "$KEY" "$DUMP" | pg_restore --dbname "$TARGET" --no-owner --no-privileges \
  --exit-on-error --single-transaction

echo "3/4 checking the restored data is the data the manifest describes"
psql "$TARGET" -Atq -F'|' -c "select count(*) from attachment_blobs" > "$TMP/count.txt"
python3 - "$TMP/manifest.json" "$TMP/count.txt" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); n = int(open(sys.argv[2]).read().strip())
want = len([o for o in m["objects"] if "db" in o["sources"] or "logo" in o["sources"]])
print(f"   attachment_blobs rows restored: {n} (manifest expected at least {want})")
if n < want:
    print("   fewer rows than the manifest names - the restore is incomplete"); sys.exit(1)
PY

echo "4/4 done. The restored database is '$DBNAME'."
echo "   It has no connection to the app and no connection to Vercel."
echo "   When you have finished checking, drop it, and delete $TMP (already removed)."
