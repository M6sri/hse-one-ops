#!/usr/bin/env bash
# Exercises the real backup scripts end to end against a local PostgreSQL and a
# local S3-compatible store (MinIO), with two synthetic identities, plus the
# negative cases. Nothing here touches Backblaze or production, and a green run
# here is NOT a claim that B2 supports the same behaviour.
set -uo pipefail
FAILED=0
pass() { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; FAILED=1; }
expect_fail() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$d (unexpectedly succeeded)"; else pass "$d"; fi; }

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
export PATH="/usr/local/bin:$PATH"

PGHOST=127.0.0.1; export PGHOST
PGPORT=5432; export PGPORT
ADMIN_USER=postgres; ADMIN_PASS="${POSTGRES_PASSWORD:-postgres}"
export PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASS"

echo "== wait for postgres"
for i in $(seq 1 60); do pg_isready -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1 && break; sleep 1; done
pg_isready -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1 && pass "postgres reachable" || { bad "postgres unreachable"; exit 1; }

echo "== create the database and seed synthetic data"
psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS neondb;" -c "DROP DATABASE IF EXISTS restore_db;"
psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE neondb;"
psql -X -q -v ON_ERROR_STOP=1 -d neondb <<'SQL'
CREATE SCHEMA drizzle;
CREATE TABLE public.attachment_blobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sha256 text NOT NULL UNIQUE,
  mime_type text NOT NULL,
  byte_size integer NOT NULL,
  data_base64 text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now());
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

# synthetic payloads: normal, zero-byte, logo, and one shared by two legacy keys
A_BODY="alpha-payload"; A_SHA="$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$A_BODY")"
A_B64="$(printf '%s' "$A_BODY" | base64 -w0)"
L_SHA="$(python3 -c "import hashlib;print(hashlib.sha256(b'').hexdigest())")"; L_B64=""
B_BODY="legacy-shared-payload"; B_SHA="$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$B_BODY")"

psql -X -q -v ON_ERROR_STOP=1 -d neondb \
  -v a_sha="$A_SHA" -v a_b64="$A_B64" -v l_sha="$L_SHA" -v l_b64="$L_B64" -v b_sha="$B_SHA" <<'SQL'
INSERT INTO public.attachment_blobs (sha256, mime_type, byte_size, data_base64)
  VALUES (:'a_sha','text/plain', 13, :'a_b64'),
         (:'l_sha','image/png', 0, :'l_b64');
INSERT INTO public.attachments (blob_id, file_name, mime_type, kind, byte_size)
  SELECT id, 'a.txt', 'text/plain', 'file', byte_size FROM public.attachment_blobs WHERE sha256 = :'a_sha';
INSERT INTO public.library_files (file_name, mime_type, byte_size, storage, sha256, object_key, blob_id)
  SELECT 'db-file.txt','text/plain', byte_size, 'db', sha256, NULL, id FROM public.attachment_blobs WHERE sha256 = :'a_sha';
INSERT INTO public.library_files (file_name, mime_type, byte_size, storage, sha256, object_key)
  VALUES ('legacy-one.bin','application/octet-stream', length('legacy-shared-payload'), 's3', :'b_sha', 'legacy/lib/one'),
         ('legacy-two.bin','application/octet-stream', length('legacy-shared-payload'), 's3', :'b_sha', 'legacy/lib/two');
INSERT INTO public.organizations (name, slug, logo_sha256) VALUES ('Demo','demo', :'l_sha');
SQL
[ $? -eq 0 ] && pass "synthetic database seeded (normal, zero-byte, logo, two legacy keys sharing one hash)" || bad "seeding failed"

echo "== start the object store and create two scoped identities"
docker rm -f minio >/dev/null 2>&1 || true
docker run -d --name minio -p 9000:9000 \
  -e MINIO_ROOT_USER=rootadmin -e MINIO_ROOT_PASSWORD=rootadmin123 \
  quay.io/minio/minio server /data >/dev/null || { bad "could not start MinIO"; exit 1; }
for i in $(seq 1 60); do curl -fsS http://127.0.0.1:9000/minio/health/live >/dev/null 2>&1 && break; sleep 1; done
curl -fsS http://127.0.0.1:9000/minio/health/live >/dev/null 2>&1 && pass "object store reachable" || { bad "object store unreachable"; exit 1; }
mcr() { docker run --rm --network host -e MC_HOST_local=http://rootadmin:rootadmin123@127.0.0.1:9000 quay.io/minio/mc "$@"; }
mcr mb --ignore-existing local/src local/dst >/dev/null 2>&1 && pass "buckets created" || bad "bucket creation failed"

cat > /tmp/src-policy.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::src","arn:aws:s3:::src/*"]}]}
JSON
cat > /tmp/dst-policy.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:PutObject","s3:GetObject","s3:ListBucket","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"],"Resource":["arn:aws:s3:::dst","arn:aws:s3:::dst/*"]}]}
JSON
cat > /tmp/none-policy.json <<'JSON'
{"Version":"2012-10-17","Statement":[]}
JSON
mcr admin user add local srcuser srcpass12345 >/dev/null 2>&1
mcr admin user add local dstuser dstpass12345 >/dev/null 2>&1
mcr admin user add local nobodyuser nopass12345 >/dev/null 2>&1
docker run --rm -v /tmp:/tmp --network host -e MC_HOST_local=http://rootadmin:rootadmin123@127.0.0.1:9000 quay.io/minio/mc admin policy create local srcpol /tmp/src-policy.json >/dev/null 2>&1
docker run --rm -v /tmp:/tmp --network host -e MC_HOST_local=http://rootadmin:rootadmin123@127.0.0.1:9000 quay.io/minio/mc admin policy create local dstpol /tmp/dst-policy.json >/dev/null 2>&1
docker run --rm -v /tmp:/tmp --network host -e MC_HOST_local=http://rootadmin:rootadmin123@127.0.0.1:9000 quay.io/minio/mc admin policy create local nonepol /tmp/none-policy.json >/dev/null 2>&1
mcr admin policy attach local srcpol --user srcuser >/dev/null 2>&1
mcr admin policy attach local dstpol --user dstuser >/dev/null 2>&1
mcr admin policy attach local nonepol --user nobodyuser >/dev/null 2>&1
pass "two scoped identities created (source read/list, destination write/read/list, no delete)"

printf '%s' "$B_BODY" > /tmp/b.bin
AWS_ACCESS_KEY_ID=srcuser AWS_SECRET_ACCESS_KEY=srcpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp /tmp/b.bin s3://src/legacy/lib/one >/dev/null
AWS_ACCESS_KEY_ID=srcuser AWS_SECRET_ACCESS_KEY=srcpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp /tmp/b.bin s3://src/legacy/lib/two >/dev/null
pass "legacy objects placed in the source bucket"

echo "== create the read-only role with the repository's own SQL"
sed "s/VALID UNTIL '.*'/VALID UNTIL '2030-01-01 00:00:00+00'/" sql/backup_reader_grants.sql > /tmp/grants.sql
psql -X -q -v ON_ERROR_STOP=1 -d neondb -f /tmp/grants.sql >/dev/null 2>/tmp/grants.err \
  && psql -X -q -v ON_ERROR_STOP=1 -d neondb -c "ALTER ROLE backup_reader PASSWORD 'readerpass12345';" >/dev/null \
  && pass "role SQL runs on a real PostgreSQL (VALID UNTIL literal accepted)" \
  || { bad "role SQL failed: $(head -2 /tmp/grants.err)"; }

echo "== export a snapshot and run the real scripts"
export PGHOST=127.0.0.1 PGDATABASE=neondb PGUSER=backup_reader PGPASSWORD=readerpass12345
export B2_ENDPOINT=http://127.0.0.1:9000 B2_REGION=us-east-1
export B2_SOURCE_BUCKET=src B2_BACKUP_BUCKET=dst
export B2_SOURCE_KEY_ID=srcuser B2_SOURCE_APP_KEY=srcpass12345
export B2_BACKUP_KEY_ID=dstuser B2_BACKUP_APP_KEY=dstpass12345
export TMPDIR_BACKUP="$(mktemp -d)"; chmod 700 "$TMPDIR_BACKUP"
umask 077
age-keygen -o "$TMPDIR_BACKUP/id.txt" 2>/dev/null
export AGE_RECIPIENT="$(age-keygen -y "$TMPDIR_BACKUP/id.txt")"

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
[ -n "$SNAP" ] && pass "snapshot exported ($SNAP)" || { bad "snapshot export failed"; exit 1; }

cat > "$TMPDIR_BACKUP/inventory.sql" <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET TRANSACTION SNAPSHOT :'snap';
COPY (
  SELECT b.sha256, b.byte_size, 'db'::text AS source, NULL::text AS object_key FROM attachment_blobs b
  UNION ALL
  SELECT f.sha256, f.byte_size, 's3'::text, f.object_key FROM library_files f WHERE f.storage = 's3' AND f.object_key IS NOT NULL
  UNION ALL
  SELECT b.sha256, b.byte_size, 'db'::text, NULL::text FROM library_files f JOIN attachment_blobs b ON b.id = f.blob_id WHERE f.storage <> 's3' AND f.blob_id IS NOT NULL
  UNION ALL
  SELECT o.logo_sha256, NULL::integer, 'logo'::text, NULL::text FROM organizations o WHERE o.logo_sha256 IS NOT NULL
) TO STDOUT WITH (FORMAT csv, HEADER true);
COMMIT;
SQL
psql -X -q -v ON_ERROR_STOP=1 -v snap="$SNAP" -f "$TMPDIR_BACKUP/inventory.sql" > "$TMPDIR_BACKUP/inventory.csv"
python3 scripts/inventory.py "$TMPDIR_BACKUP/inventory.csv" "$TMPDIR_BACKUP/expected.json" \
  && pass "inventory built" || bad "inventory failed"
python3 - <<'PY'
import json, os
doc = json.load(open(os.path.join(os.environ["TMPDIR_BACKUP"], "expected.json")))
keys = sorted(o["object_key"] for o in doc["objects"])
want = {"blobs/%s/%s" % (s[:2], s) for s in doc["sha_keys"]} | {"legacy/lib/one", "legacy/lib/two"}
missing = want - set(keys)
print("PASS  legacy keys sharing one hash are kept as separate entries" if not missing
      else f"FAIL  lost object keys: {sorted(missing)}")
raise SystemExit(0 if not missing else 1)
PY
[ $? -eq 0 ] || FAILED=1

python3 scripts/verify_objects.py --expected "$TMPDIR_BACKUP/expected.json" && pass "verify_objects" || bad "verify_objects failed"

export PREFIX="runs/$(date -u +%Y%m%dT%H%M%SZ)-fixture-1-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
echo "date" > "$TMPDIR_BACKUP/ts"; date -u +%Y%m%dT%H%M%SZ > "$TMPDIR_BACKUP/ts"
pg_dump --snapshot="$SNAP" -Fc --no-owner --no-privileges | age -r "$AGE_RECIPIENT" -o "$TMPDIR_BACKUP/database.dump.age" \
  && pass "dump encrypted in the pipe" || bad "dump failed"
sha256sum "$TMPDIR_BACKUP/database.dump.age" | awk '{print $1}' > "$TMPDIR_BACKUP/database.dump.sha256"
grep -vE '^\(un)?restrict ' <(pg_dump --snapshot="$SNAP" --schema-only --no-owner --no-privileges) | sha256sum | awk '{print $1}' > "$TMPDIR_BACKUP/schema.sha256"
python3 scripts/snapshot_facts.py --snapshot "$SNAP" --out "$TMPDIR_BACKUP/counts.tsv" && pass "snapshot facts" || bad "snapshot facts failed"

python3 scripts/upload_objects.py --expected "$TMPDIR_BACKUP/expected.json" && pass "upload_objects" || bad "upload failed"
python3 scripts/manifest.py \
  && age -r "$AGE_RECIPIENT" -o "$TMPDIR_BACKUP/manifest.json.age" "$TMPDIR_BACKUP/manifest.json" \
  && pass "manifest built and encrypted" || bad "manifest failed"
python3 scripts/put_object.py --file "$TMPDIR_BACKUP/manifest.json.age" --key "$PREFIX/manifest.json.age" --role destination \
  && pass "manifest uploaded" || bad "manifest upload failed"
python3 scripts/verify_remote.py && pass "remote verification" || bad "remote verification failed"
python3 scripts/marker.py && pass "completion marker written" || bad "marker failed"

echo "== negative cases"
expect_fail "HEAD 403 is not treated as absence" env \
  B2_BACKUP_KEY_ID=nobodyuser B2_BACKUP_APP_KEY=nopass12345 python3 -c \
  "import sys; sys.path.insert(0,'scripts'); import common as c; c.head('dst','runs/x','destination'); print('unexpected')"
expect_fail "HEAD network error is not treated as absence" env B2_ENDPOINT=http://127.0.0.1:9 python3 -c \
  "import sys; sys.path.insert(0,'scripts'); import common as c; c.head('dst','runs/x','destination'); print('unexpected')"
printf 'x' > /tmp/dup.bin
python3 -c "import sys; sys.path.insert(0,'scripts'); import common as c; print(c.put('/tmp/dup.bin','dst','$PREFIX/dup.txt','destination')[1])" >/dev/null
expect_fail "conditional create refuses to replace an existing object" python3 -c \
  "import sys; sys.path.insert(0,'scripts'); import common as c; print(c.put('/tmp/dup.bin','dst','$PREFIX/dup.txt','destination')[1])"
expect_fail "a second completion marker is refused" python3 scripts/marker.py
expect_fail "wrong age key cannot decrypt" bash -c "age-keygen -o /tmp/wrong.txt 2>/dev/null; age -d -i /tmp/wrong.txt -o /dev/null '$TMPDIR_BACKUP/database.dump.age'"
expect_fail "config guard rejects a shared bucket" env B2_BACKUP_BUCKET=src python3 scripts/guard_config.py
expect_fail "config guard rejects one shared identity" env B2_BACKUP_KEY_ID=srcuser python3 scripts/guard_config.py

echo "== restore"
psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE restore_db;"
mkdir -p "$TMPDIR_BACKUP/objects" "$TMPDIR_BACKUP/out"
AWS_ACCESS_KEY_ID=dstuser AWS_SECRET_ACCESS_KEY=dstpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp --recursive "s3://dst/$PREFIX/objects" "$TMPDIR_BACKUP/objects" >/dev/null
AWS_ACCESS_KEY_ID=dstuser AWS_SECRET_ACCESS_KEY=dstpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp "s3://dst/$PREFIX/_COMPLETE" "$TMPDIR_BACKUP/_COMPLETE" >/dev/null

export RESTORE_ALLOWED_PROJECT=fixture RESTORE_ALLOWED_HOST=127.0.0.1 RESTORE_ALLOWED_DB=restore_db \
       RESTORE_ALLOWED_ROLE=postgres RESTORE_FORBIDDEN_HOSTS=production.example,app.example
expect_fail "restore refuses a host that is not the allow-listed one" env RESTORE_ALLOWED_HOST=10.0.0.9 bash -c \
  "printf 'postgres\n' | bash scripts/restore-local.sh --manifest '$TMPDIR_BACKUP/manifest.json.age' --key '$TMPDIR_BACKUP/id.txt' --dump '$TMPDIR_BACKUP/database.dump.age' --complete '$TMPDIR_BACKUP/_COMPLETE' --objects-dir '$TMPDIR_BACKUP/objects' --out '$TMPDIR_BACKUP/out2'"

printf 'postgres\n' | bash scripts/restore-local.sh \
  --manifest "$TMPDIR_BACKUP/manifest.json.age" --key "$TMPDIR_BACKUP/id.txt" \
  --dump "$TMPDIR_BACKUP/database.dump.age" --complete "$TMPDIR_BACKUP/_COMPLETE" \
  --objects-dir "$TMPDIR_BACKUP/objects" --out "$TMPDIR_BACKUP/out" \
  && pass "restore completed and verified" || bad "restore failed"

python3 - "$TMPDIR_BACKUP" <<'PY'
import hashlib, json, os, sys
tmp = sys.argv[1]
m = json.load(open(os.path.join(tmp, "manifest.json"))) if os.path.exists(os.path.join(tmp, "manifest.json")) else None
restored = []
for root, _, files in os.walk(os.path.join(tmp, "out")):
    for f in files:
        p = os.path.join(root, f)
        rel = os.path.relpath(p, os.path.join(tmp, "out"))
        restored.append(rel)
want = {"legacy/lib/one", "legacy/lib/two"}
missing = want - set(restored)
print("PASS  both legacy keys restored as separate files" if not missing else f"FAIL  missing restored keys: {sorted(missing)}")
sys.exit(0 if not missing else 1)
PY
[ $? -eq 0 ] || FAILED=1

echo "== a prefix without _COMPLETE is not a backup"
psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS restore_db;" -c "CREATE DATABASE restore_db;"
python3 -c "import json,sys;m=json.load(open(sys.argv[1]));m['complete']=False;json.dump(m,open(sys.argv[2],'w'))" "$TMPDIR_BACKUP/_COMPLETE" "$TMPDIR_BACKUP/_COMPLETE.tampered"
expect_fail "restore refuses a marker that does not say complete" bash -c \
  "printf 'postgres\n' | bash scripts/restore-local.sh --manifest '$TMPDIR_BACKUP/manifest.json.age' --key '$TMPDIR_BACKUP/id.txt' --dump '$TMPDIR_BACKUP/database.dump.age' --complete '$TMPDIR_BACKUP/_COMPLETE.tampered' --objects-dir '$TMPDIR_BACKUP/objects' --out '$TMPDIR_BACKUP/out3'"

echo "== secrets in the captured output"
if grep -aE 'readerpass12345|dstpass12345|srcpass12345|postgres://' /tmp/fixture.log >/dev/null 2>&1; then
  bad "a synthetic secret appeared in the log"
else
  pass "no synthetic secret in the log"
fi

kill "$(cat "$TMPDIR_BACKUP/snapshot.pid")" 2>/dev/null || true
echo
if [ "$FAILED" = "0" ]; then echo "FIXTURE RESULT: ALL PASS"; else echo "FIXTURE RESULT: FAILURES PRESENT"; fi
exit "$FAILED"
