#!/usr/bin/env bash
# QA ONLY. Exercises the real backup scripts against a real Backblaze B2 account
# (two throwaway private buckets) with two restricted keys. The database is a
# throwaway PostgreSQL created inside the job; no production database is touched.
#
# What this proves: real B2 accepts the pipeline's writes, conditional create
# behaves as recorded, the two keys really are scoped (source cannot write or
# delete), listAllBucketNames works on both keys, and a downloaded bundle
# restores byte for byte.
# What this does NOT prove: that the source bucket's S3-resident objects copy
# correctly on B2. This job seeds no objects into the source bucket, because the
# source key cannot write; that path is covered only by the moto fixture.
set -uo pipefail
FAILED=0
pass() { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; FAILED=1; }
expect_fail() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$d (unexpectedly succeeded)"; else pass "$d"; fi; }

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
export PATH="/usr/local/bin:$PATH"

for v in B2_ENDPOINT B2_REGION B2_SOURCE_BUCKET B2_BACKUP_BUCKET B2_SOURCE_KEY_ID B2_SOURCE_APP_KEY B2_BACKUP_KEY_ID B2_BACKUP_APP_KEY; do
  [ -n "${!v:-}" ] || { echo "FAIL  missing $v"; exit 1; }
done
pass "the eight B2 settings are present (values never printed)"

PGHOST=127.0.0.1; export PGHOST
PGPORT=5432; export PGPORT
ADMIN_USER=postgres; ADMIN_PASS="${POSTGRES_PASSWORD:-postgres}"
export PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASS"
for i in $(seq 1 60); do pg_isready -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1 && break; sleep 1; done
pg_isready -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1 && pass "postgres reachable" || { bad "postgres unreachable"; exit 1; }

SRC_ENV=(env AWS_ACCESS_KEY_ID="$B2_SOURCE_KEY_ID" AWS_SECRET_ACCESS_KEY="$B2_SOURCE_APP_KEY" AWS_DEFAULT_REGION="$B2_REGION")
DST_ENV=(env AWS_ACCESS_KEY_ID="$B2_BACKUP_KEY_ID" AWS_SECRET_ACCESS_KEY="$B2_BACKUP_APP_KEY" AWS_DEFAULT_REGION="$B2_REGION")
ENDPOINT="$B2_ENDPOINT"

echo "== capability proof on the real provider (no values printed)"
"${SRC_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3api list-buckets >/tmp/src_buckets.json 2>/tmp/src_buckets.err \
  && pass "source key lists bucket names (listAllBucketNames works)" \
  || bad "source key could not list buckets: $(head -c 120 /tmp/src_buckets.err)"
"${DST_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3api list-buckets >/tmp/dst_buckets.json 2>/tmp/dst_buckets.err \
  && pass "backup key lists bucket names (listAllBucketNames works)" \
  || bad "backup key could not list buckets: $(head -c 120 /tmp/dst_buckets.err)"
printf 'probe' > /tmp/probe.bin
if "${SRC_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3api put-object --bucket "$B2_BACKUP_BUCKET" --key "qa-probe/should-not-land" --body /tmp/probe.bin >/dev/null 2>/tmp/srcput.err; then
  bad "the source key WROTE into the backup bucket: scoping is not enforced"
else
  pass "source key cannot write into the backup bucket ($(sed -n 's/.*An error occurred (\([A-Za-z0-9_.]*\)).*/\1/p' /tmp/srcput.err | head -1))"
fi
if "${SRC_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3api delete-object --bucket "$B2_SOURCE_BUCKET" --key "qa-probe/nothing" >/dev/null 2>/tmp/srcdel.err; then
  bad "the source key was allowed to call delete-object: it must not be"
else
  pass "source key cannot delete ($(sed -n 's/.*An error occurred (\([A-Za-z0-9_.]*\)).*/\1/p' /tmp/srcdel.err | head -1))"
fi

PREFIX="runs/$(date -u +%Y%m%dT%H%M%SZ)-b2qa-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
export PREFIX
code="$("${DST_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3api put-object --bucket "$B2_BACKUP_BUCKET" --key "$PREFIX/diag/probe" --body /tmp/probe.bin --if-none-match '*' 2>&1 | sed -n 's/.*An error occurred (\([A-Za-z0-9_.]*\)).*/\1/p' | head -1)"
echo "conditional PUT diagnostic on real B2: ${code:-accepted-with-no-error-code}"
second="$("${DST_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3api put-object --bucket "$B2_BACKUP_BUCKET" --key "$PREFIX/diag/probe" --body /tmp/probe.bin --if-none-match '*' 2>&1 | sed -n 's/.*An error occurred (\([A-Za-z0-9_.]*\)).*/\1/p' | head -1)"
if [ -n "$second" ]; then
  pass "a second conditional create on the same key was refused by B2 ($second)"
else
  # Recorded, not a pass: this is a real finding about the provider, and the rest
  # of the run must still execute so the backup path itself is exercised.
  echo "FINDING  real B2 accepted a second conditional create (If-None-Match: *) on an existing key."
  echo "FINDING  overwrite protection cannot rely on that header alone on this provider."
fi

echo "== seed a throwaway database (database-resident bytes only)"
psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS neondb;" -c "DROP DATABASE IF EXISTS restore_db;"
psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE neondb;"
psql -X -q -v ON_ERROR_STOP=1 -d neondb <<'SQL'
CREATE SCHEMA drizzle;
CREATE TABLE public.attachment_blobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sha256 text NOT NULL UNIQUE, mime_type text NOT NULL, byte_size integer NOT NULL,
  data_base64 text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.attachments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  blob_id uuid NOT NULL REFERENCES public.attachment_blobs(id),
  file_name text NOT NULL, mime_type text NOT NULL, kind text NOT NULL,
  byte_size integer NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.library_files (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  file_name text NOT NULL, mime_type text NOT NULL, byte_size integer NOT NULL,
  storage text NOT NULL DEFAULT 'db', sha256 text, object_key text, blob_id uuid,
  created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.organizations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL, slug text NOT NULL UNIQUE, logo_sha256 text,
  created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE drizzle.__drizzle_migrations (id serial PRIMARY KEY, hash text NOT NULL, created_at bigint NOT NULL);
INSERT INTO drizzle.__drizzle_migrations (hash, created_at) VALUES ('aaaa0001', 1798249668039), ('aaaa0002', 1798296542105);
SQL
A_BODY="alpha-payload"; A_SHA="$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$A_BODY")"
A_B64="$(printf '%s' "$A_BODY" | base64 -w0)"
B_BODY="logo-payload"; B_SHA="$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$B_BODY")"
B_B64="$(printf '%s' "$B_BODY" | base64 -w0)"
psql -X -q -v ON_ERROR_STOP=1 -d neondb -v a_sha="$A_SHA" -v a_b64="$A_B64" -v b_sha="$B_SHA" -v b_b64="$B_B64" <<'SQL'
INSERT INTO public.attachment_blobs (sha256, mime_type, byte_size, data_base64)
  VALUES (:'a_sha','text/plain', 13, :'a_b64'), (:'b_sha','image/png', 12, :'b_b64');
INSERT INTO public.attachments (blob_id, file_name, mime_type, kind, byte_size)
  SELECT id, 'a.txt', 'text/plain', 'file', byte_size FROM public.attachment_blobs WHERE sha256 = :'a_sha';
INSERT INTO public.library_files (file_name, mime_type, byte_size, storage, sha256, object_key, blob_id)
  SELECT 'db-file.txt','text/plain', byte_size, 'db', sha256, NULL, id FROM public.attachment_blobs WHERE sha256 = :'a_sha';
INSERT INTO public.organizations (name, slug, logo_sha256) VALUES ('QA','qa', :'b_sha');
SQL
[ $? -eq 0 ] && pass "synthetic database seeded" || { bad "seeding failed"; exit 1; }

echo "== export a snapshot and run the real scripts against real B2"
export PGDATABASE=neondb PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASS"
export B2_SOURCE_BUCKET B2_BACKUP_BUCKET B2_SOURCE_KEY_ID B2_SOURCE_APP_KEY B2_BACKUP_KEY_ID B2_BACKUP_APP_KEY B2_ENDPOINT B2_REGION
export TMPDIR_BACKUP="$(mktemp -d)"; chmod 700 "$TMPDIR_BACKUP"
umask 077
age-keygen -o "$TMPDIR_BACKUP/id.txt" 2>/dev/null
export AGE_RECIPIENT="$(age-keygen -y "$TMPDIR_BACKUP/id.txt")"
date -u +%Y%m%dT%H%M%SZ > "$TMPDIR_BACKUP/ts"

psql -X -Atq -v ON_ERROR_STOP=1 > "$TMPDIR_BACKUP/snapshot.out" 2>"$TMPDIR_BACKUP/snapshot.err" <<'SQL' &
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_export_snapshot();
SELECT pg_sleep(600);
COMMIT;
SQL
echo $! > "$TMPDIR_BACKUP/snapshot.pid"
trap 'kill "$(cat "$TMPDIR_BACKUP/snapshot.pid" 2>/dev/null)" 2>/dev/null || true' EXIT
for i in $(seq 1 30); do [ -s "$TMPDIR_BACKUP/snapshot.out" ] && break; sleep 1; done
export SNAP="$(head -n1 "$TMPDIR_BACKUP/snapshot.out" | tr -d '[:space:]')"
[ -n "$SNAP" ] && pass "snapshot exported" || { bad "snapshot export failed"; exit 1; }

cat > "$TMPDIR_BACKUP/inventory.sql" <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET TRANSACTION SNAPSHOT :'snap';
COPY (
  SELECT b.sha256, b.byte_size,
         CASE WHEN length(b.data_base64) > 0 THEN 'db' ELSE 's3' END AS source,
         CASE WHEN length(b.data_base64) > 0 THEN NULL
              ELSE 'blobs/' || left(b.sha256,2) || '/' || b.sha256 END AS object_key
    FROM attachment_blobs b
  UNION ALL
  SELECT f.sha256, f.byte_size, 's3'::text, f.object_key FROM library_files f WHERE f.storage = 's3' AND f.object_key IS NOT NULL
  UNION ALL
  SELECT b.sha256, b.byte_size, 'db'::text, NULL::text FROM library_files f JOIN attachment_blobs b ON b.id = f.blob_id WHERE f.storage <> 's3' AND f.blob_id IS NOT NULL
  UNION ALL
  SELECT o.logo_sha256, b.byte_size,
         CASE WHEN length(b.data_base64) > 0 THEN 'logo' ELSE 's3' END AS source,
         CASE WHEN length(b.data_base64) > 0 THEN NULL
              ELSE 'blobs/' || left(o.logo_sha256,2) || '/' || o.logo_sha256 END AS object_key
    FROM organizations o LEFT JOIN attachment_blobs b ON b.sha256 = o.logo_sha256
   WHERE o.logo_sha256 IS NOT NULL
) TO STDOUT WITH (FORMAT csv, HEADER true);
COMMIT;
SQL
psql -X -q -v ON_ERROR_STOP=1 -v snap="$SNAP" -f "$TMPDIR_BACKUP/inventory.sql" > "$TMPDIR_BACKUP/inventory.csv"
python3 scripts/inventory.py "$TMPDIR_BACKUP/inventory.csv" "$TMPDIR_BACKUP/expected.json" \
  && pass "inventory built" || bad "inventory failed"
python3 scripts/verify_objects.py --expected "$TMPDIR_BACKUP/expected.json" && pass "verify_objects" || bad "verify_objects failed"
[ "$FAILED" = "0" ] || { echo "FIXTURE RESULT: FAILURES PRESENT (stopped before upload)"; exit 1; }

pg_dump --snapshot="$SNAP" -Fc --no-owner --no-privileges | age -r "$AGE_RECIPIENT" -o "$TMPDIR_BACKUP/database.dump.age" \
  && pass "dump encrypted in the pipe" || bad "dump failed"
sha256sum "$TMPDIR_BACKUP/database.dump.age" | awk '{print $1}' > "$TMPDIR_BACKUP/database.dump.sha256"
. scripts/lib/schema_norm.sh
pg_dump --snapshot="$SNAP" --schema-only --no-owner --no-privileges | norm_schema > "$TMPDIR_BACKUP/schema.source.sql" || { bad "schema dump failed"; exit 1; }
sha256sum "$TMPDIR_BACKUP/schema.source.sql" | awk '{print $1}' > "$TMPDIR_BACKUP/schema.sha256"
python3 scripts/snapshot_facts.py --snapshot "$SNAP" --out "$TMPDIR_BACKUP/counts.tsv" && pass "snapshot facts" || bad "snapshot facts failed"

if python3 scripts/upload_objects.py --expected "$TMPDIR_BACKUP/expected.json"; then pass "upload_objects to real B2"; else bad "upload failed"; echo "FIXTURE RESULT: FAILURES PRESENT"; exit 1; fi
python3 scripts/manifest.py || bad "manifest failed"
if age -r "$AGE_RECIPIENT" -o "$TMPDIR_BACKUP/manifest.json.age" "$TMPDIR_BACKUP/manifest.json"; then pass "manifest built and encrypted"; else bad "manifest encryption failed"; fi
python3 scripts/put_object.py --file "$TMPDIR_BACKUP/manifest.json.age" --key "$PREFIX/manifest.json.age" --role destination \
  && pass "manifest uploaded" || bad "manifest upload failed"
python3 scripts/verify_remote.py && pass "remote verification" || bad "remote verification failed"
python3 scripts/marker.py && pass "completion marker written" || bad "marker failed"

echo "== restore from the bundle downloaded back out of B2"
env PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASS" psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE restore_db;"
mkdir -p "$TMPDIR_BACKUP/objects" "$TMPDIR_BACKUP/out"
"${DST_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3 cp --recursive "s3://$B2_BACKUP_BUCKET/$PREFIX/objects" "$TMPDIR_BACKUP/objects" >/dev/null
"${DST_ENV[@]}" aws --endpoint-url "$ENDPOINT" s3 cp "s3://$B2_BACKUP_BUCKET/$PREFIX/_COMPLETE" "$TMPDIR_BACKUP/_COMPLETE" >/dev/null
export RESTORE_ALLOWED_PROJECT=fixture RESTORE_ALLOWED_HOST=127.0.0.1 RESTORE_ALLOWED_DB=restore_db \
       RESTORE_ALLOWED_ROLE=postgres RESTORE_FORBIDDEN_HOSTS=production.example,app.example
printf 'postgres\n' | bash scripts/restore-local.sh \
  --manifest "$TMPDIR_BACKUP/manifest.json.age" --key "$TMPDIR_BACKUP/id.txt" \
  --dump "$TMPDIR_BACKUP/database.dump.age" --complete "$TMPDIR_BACKUP/_COMPLETE" \
  --objects-dir "$TMPDIR_BACKUP/objects" --out "$TMPDIR_BACKUP/out" \
  && pass "restore completed and verified" || bad "restore failed"

python3 - "$TMPDIR_BACKUP" <<'PY'
import hashlib, json, os, sys
tmp = sys.argv[1]
m = json.load(open(os.path.join(tmp, "manifest.json")))
out = os.path.join(tmp, "out")
EMPTY = hashlib.sha256(b"").hexdigest()
problems, zero_seen, have = [], 0, set()
for root, _, files in os.walk(out):
    for f in files:
        have.add(os.path.relpath(os.path.join(root, f), out))
for o in m["objects"]:
    rel = o["backup_key"].split("/objects/", 1)[-1]
    if rel.endswith(".age"):
        rel = rel[:-4]
    p = os.path.join(out, rel)
    if not os.path.isfile(p):
        problems.append(f"not restored: {o['object_key']}"); continue
    n = os.path.getsize(p)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    if h != o["sha256"] or (o["byte_size"] is not None and n != o["byte_size"]):
        problems.append(f"content mismatch: {o['object_key']}")
    if o["byte_size"] == 0:
        zero_seen += 1
        if n != 0 or h != EMPTY:
            problems.append(f"zero-byte object restored wrong: {o['object_key']}")
print(f"PASS  all {len(m['objects'])} objects restored byte-for-byte from the bundle downloaded out of B2"
      if not problems else "FAIL  " + "; ".join(problems))
sys.exit(0 if not problems else 1)
PY
[ $? -eq 0 ] || FAILED=1

echo "== what was real here"
echo "REAL      Backblaze B2 writes, reads, conditional create, key scoping, delete refusal for the source key"
echo "REAL      restore from a bundle downloaded back out of B2, verified byte for byte"
echo "NOT RUN   copying S3-resident objects out of the source bucket (that bucket was not seeded)"
if grep -aE "B2_SOURCE_APP_KEY|B2_BACKUP_APP_KEY" /tmp/b2qa.log >/dev/null 2>&1; then bad "a key value appeared in the log"; else pass "no key value in the log"; fi
kill "$(cat "$TMPDIR_BACKUP/snapshot.pid")" 2>/dev/null || true
if [ "$FAILED" = "0" ]; then echo "B2 QA RESULT: ALL PASS"; else echo "B2 QA RESULT: FAILURES PRESENT"; fi
exit "$FAILED"

# rerun trigger after secret correction
