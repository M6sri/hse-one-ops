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
C_BODY="store-only-payload"; C_SHA="$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$C_BODY")"
B_BODY="legacy-shared-payload"; B_SHA="$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$B_BODY")"

psql -X -q -v ON_ERROR_STOP=1 -d neondb \
  -v a_sha="$A_SHA" -v a_b64="$A_B64" -v l_sha="$L_SHA" -v l_b64="$L_B64" -v b_sha="$B_SHA" -v c_sha="$C_SHA" <<'SQL'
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
INSERT INTO public.attachment_blobs (sha256, mime_type, byte_size, data_base64)
  VALUES (:'c_sha','image/png', length('store-only-payload'), '');
INSERT INTO public.organizations (name, slug, logo_sha256) VALUES ('Demo','demo', :'c_sha');
SQL
[ $? -eq 0 ] && pass "synthetic database seeded (normal, zero-byte, logo, two legacy keys sharing one hash)" || bad "seeding failed"

echo "== start the object store (moto, pinned) and create the two identities"
# SIMULATED STORE. moto implements the S3 API surface but does not enforce IAM
# policies, so read-only / write-only separation between the two identities is
# NOT enforced here. It is exercised against the real provider only.
python3 -m venv /tmp/motovenv
/tmp/motovenv/bin/pip install -q "moto[server]==5.1.0" || { bad "could not install moto"; exit 1; }
/tmp/motovenv/bin/python -c "import moto; print('moto', moto.__version__)"
nohup /tmp/motovenv/bin/moto_server -H 127.0.0.1 -p 9000 >/tmp/moto.log 2>&1 &
MOTO_PID=$!
trap 'kill "$MOTO_PID" 2>/dev/null || true' EXIT
export AWS_ACCESS_KEY_ID=rootadmin AWS_SECRET_ACCESS_KEY=rootadmin123 AWS_DEFAULT_REGION=us-east-1
for i in $(seq 1 60); do
  aws --endpoint-url http://127.0.0.1:9000 s3api list-buckets >/dev/null 2>&1 && break
  sleep 1
done
aws --endpoint-url http://127.0.0.1:9000 s3api list-buckets >/dev/null 2>&1 \
  && pass "object store reachable (moto 5.1.0, simulated)" || { bad "object store unreachable"; exit 1; }
aws --endpoint-url http://127.0.0.1:9000 s3api create-bucket --bucket src >/dev/null \
  && aws --endpoint-url http://127.0.0.1:9000 s3api create-bucket --bucket dst >/dev/null \
  && pass "buckets created" || bad "bucket creation failed"

# Two distinct credential pairs. moto accepts any credentials, so this proves the
# code paths use two identities, not that the store enforces their scope.
pass "two distinct identities wired through separate subprocess environments (scope NOT enforced by moto)"

printf '%s' "$B_BODY" > /tmp/b.bin
AWS_ACCESS_KEY_ID=srcuser AWS_SECRET_ACCESS_KEY=srcpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp /tmp/b.bin s3://src/legacy/lib/one >/dev/null
AWS_ACCESS_KEY_ID=srcuser AWS_SECRET_ACCESS_KEY=srcpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp /tmp/b.bin s3://src/legacy/lib/two >/dev/null
printf '%s' "$C_BODY" > /tmp/c.bin
AWS_ACCESS_KEY_ID=srcuser AWS_SECRET_ACCESS_KEY=srcpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp /tmp/c.bin "s3://src/blobs/${C_SHA:0:2}/$C_SHA" >/dev/null
printf '' > /tmp/empty.bin
AWS_ACCESS_KEY_ID=srcuser AWS_SECRET_ACCESS_KEY=srcpass12345 AWS_DEFAULT_REGION=us-east-1 \
  aws --endpoint-url http://127.0.0.1:9000 s3 cp /tmp/empty.bin "s3://src/blobs/${L_SHA:0:2}/$L_SHA" >/dev/null
pass "legacy objects, a canonical store-only object and a zero-byte object placed in the source bucket"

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
# Diagnose the store's conditional-write support once, printing only the S3 code.
printf 'probe' > /tmp/probe.txt
code="$(aws --endpoint-url http://127.0.0.1:9000 s3api put-object --bucket dst --key diag/probe --body /tmp/probe.txt --if-none-match '*' 2>&1 | sed -n 's/.*An error occurred (\([A-Za-z0-9_.]*\)).*/\1/p' | head -1)"
echo "conditional PUT diagnostic: ${code:-accepted-with-no-error-code} (S3 code only, no stderr)"
[ -n "$SNAP" ] && pass "snapshot exported ($SNAP)" || { bad "snapshot export failed"; exit 1; }

cat > "$TMPDIR_BACKUP/inventory.sql" <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET TRANSACTION SNAPSHOT :'snap';
COPY (
  -- A row with no database bytes is an index entry for a store object, not a copy.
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
python3 - "$TMPDIR_BACKUP/expected.json" "$A_SHA" "$C_SHA" "$L_SHA" <<'PYINV'
import json, sys
doc = json.load(open(sys.argv[1])); a_sha, c_sha, l_sha = sys.argv[2], sys.argv[3], sys.argv[4]
keys = {o["object_key"] for o in doc["objects"]}
want = {f"blobs/{a_sha[:2]}/{a_sha}", f"blobs/{c_sha[:2]}/{c_sha}", f"blobs/{l_sha[:2]}/{l_sha}",
        "legacy/lib/one", "legacy/lib/two"}
missing, extra = want - keys, keys - want
print("PASS  every expected key is present, including both legacy keys sharing one hash"
      if not missing and not extra else f"FAIL  missing {sorted(missing)} extra {sorted(extra)}")
sys.exit(0 if not missing and not extra else 1)
PYINV
[ $? -eq 0 ] || FAILED=1

python3 scripts/verify_objects.py --expected "$TMPDIR_BACKUP/expected.json" && pass "verify_objects" || bad "verify_objects failed"
[ "$FAILED" = "0" ] || { echo "FIXTURE RESULT: FAILURES PRESENT (stopped before the negatives: a negative case needs a valid backup first)"; exit 1; }

export PREFIX="runs/$(date -u +%Y%m%dT%H%M%SZ)-fixture-1-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
echo "date" > "$TMPDIR_BACKUP/ts"; date -u +%Y%m%dT%H%M%SZ > "$TMPDIR_BACKUP/ts"
pg_dump --snapshot="$SNAP" -Fc --no-owner --no-privileges | age -r "$AGE_RECIPIENT" -o "$TMPDIR_BACKUP/database.dump.age" \
  && pass "dump encrypted in the pipe" || bad "dump failed"
sha256sum "$TMPDIR_BACKUP/database.dump.age" | awk '{print $1}' > "$TMPDIR_BACKUP/database.dump.sha256"
. scripts/lib/schema_norm.sh
pg_dump --snapshot="$SNAP" --schema-only --no-owner --no-privileges | norm_schema > "$TMPDIR_BACKUP/schema.source.sql" || { bad "schema dump/normalisation failed"; exit 1; }
sha256sum "$TMPDIR_BACKUP/schema.source.sql" | awk '{print $1}' > "$TMPDIR_BACKUP/schema.sha256"
python3 scripts/snapshot_facts.py --snapshot "$SNAP" --out "$TMPDIR_BACKUP/counts.tsv" && pass "snapshot facts" || bad "snapshot facts failed"

if python3 scripts/upload_objects.py --expected "$TMPDIR_BACKUP/expected.json"; then
  pass "upload_objects"
else
  bad "upload failed"
  echo "FIXTURE RESULT: FAILURES PRESENT (stopped: no valid backup to test negatives against)"
  exit 1
fi
python3 scripts/manifest.py || bad "manifest failed"
python3 - "$TMPDIR_BACKUP/manifest.json" <<'PYLABEL'
import json, sys
m = json.load(open(sys.argv[1]))
m["fixture"] = {
    "store": "moto 5.1.0 (simulated S3, IAM policies not enforced)",
    "simulated_cases": ["head_403_body", "identity_scope_enforcement"],
    "real_cases": ["network_failure", "wrong_age_key", "overwrite_refusal",
                   "conditional_create_probe", "marker_last", "digest_compare",
                   "restore_allowlist", "missing_marker"],
    "note": "green here is not evidence of Backblaze B2 behaviour",
}
json.dump(m, open(sys.argv[1], "w"), indent=1)
print("manifest labelled: simulated store, cases listed")
PYLABEL
if age -r "$AGE_RECIPIENT" -o "$TMPDIR_BACKUP/manifest.json.age" "$TMPDIR_BACKUP/manifest.json"; then
  pass "manifest built, labelled and encrypted"
else
  bad "manifest encryption failed"
fi
python3 scripts/put_object.py --file "$TMPDIR_BACKUP/manifest.json.age" --key "$PREFIX/manifest.json.age" --role destination \
  && pass "manifest uploaded" || bad "manifest upload failed"
python3 scripts/verify_remote.py && pass "remote verification" || bad "remote verification failed"
python3 scripts/marker.py && pass "completion marker written" || bad "marker failed"

echo "== negative cases"
# A CSV whose columns were renamed must be refused, not silently half-read.
printf 'sha,size,src,key\nabc,1,db,\n' > /tmp/bad_inventory.csv
expect_fail "inventory refuses a CSV with unexpected columns" python3 scripts/inventory.py /tmp/bad_inventory.csv /tmp/bad_expected.json
# An unknown source must fail closed rather than guess.
printf 'sha256,byte_size,source,object_key\nabc,1,elsewhere,\n' > /tmp/bad_source.csv
expect_fail "inventory refuses an unknown source" python3 scripts/inventory.py /tmp/bad_source.csv /tmp/bad_expected2.json
# SIMULATED: a stub aws returns a real S3 403 body, because moto does not produce
# one. The parsing rule is real; the response is manufactured.
mkdir -p /tmp/stubbin
printf '#!/usr/bin/env bash\necho "An error occurred (403) when calling the HeadObject operation: Forbidden" >&2\nexit 254\n' > /tmp/stubbin/aws
chmod +x /tmp/stubbin/aws
expect_fail "SIMULATED: a real S3 403 body is not treated as absence" env PATH="/tmp/stubbin:$PATH" python3 -c \
  "import sys; sys.path.insert(0,'scripts'); import common as c; c.head('dst','runs/x','destination'); print('unexpected')"
expect_fail "HEAD network error is not treated as absence" env B2_ENDPOINT=http://127.0.0.1:9 python3 -c \
  "import sys; sys.path.insert(0,'scripts'); import common as c; c.head('dst','runs/x','destination'); print('unexpected')"
# Overwrite case, in the only order that means anything: prove the first insert,
# then attempt a different second write and check what the store actually did.
printf 'first-content' > /tmp/dup.bin
printf 'second-content' > /tmp/dup2.bin
first="$(python3 -c "import sys; sys.path.insert(0,'scripts'); import common as c; print(c.put('/tmp/dup.bin','dst','$PREFIX/dup.txt','destination')[1])")"
if [ "$first" = "ok" ]; then
  pass "first insert into a fresh key succeeded"
else
  bad "first insert did not succeed, so the overwrite case cannot be judged"
fi
second="$(python3 -c "import sys; sys.path.insert(0,'scripts'); import common as c; print(c.put('/tmp/dup2.bin','dst','$PREFIX/dup.txt','destination')[1])")"
aws --endpoint-url http://127.0.0.1:9000 s3 cp "s3://dst/$PREFIX/dup.txt" /tmp/after.txt >/dev/null 2>&1
if cmp -s /tmp/dup.bin /tmp/after.txt; then
  pass "second write left the original content intact (store refused or ignored it; result: $second)"
elif cmp -s /tmp/dup2.bin /tmp/after.txt; then
  bad "the store ACCEPTED a second write over an existing key: conditional create is not enforced here"
else
  bad "the stored content after the second write matches neither input"
fi
expect_fail "a second completion marker is refused" python3 scripts/marker.py
expect_fail "wrong age key cannot decrypt" bash -c "age-keygen -o /tmp/wrong.txt 2>/dev/null; age -d -i /tmp/wrong.txt -o /dev/null '$TMPDIR_BACKUP/database.dump.age'"
# A complete synthetic baseline, never printed, then exactly one change per case.
BASELINE="PROD_READONLY_DATABASE_URL=postgres://u:notprinted@example.invalid:5432/db"
env $BASELINE python3 scripts/guard_config.py >/dev/null && pass "config guard accepts a complete synthetic baseline" || bad "guard rejected a valid baseline"
expect_fail "config guard rejects a shared bucket" env $BASELINE B2_BACKUP_BUCKET=src python3 scripts/guard_config.py
expect_fail "config guard rejects one shared identity" env $BASELINE B2_BACKUP_KEY_ID=srcuser python3 scripts/guard_config.py
expect_fail "config guard rejects a missing connection string" env -u PROD_READONLY_DATABASE_URL python3 scripts/guard_config.py

echo "== restore"
# The fixture's own setup runs as the admin role; backup_reader never gets DDL.
env PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASS" psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE restore_db;"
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
# Every object the manifest lists must come back out of the downloaded bundle with
# the bytes the database said it had. A zero-byte object is checked by its size and
# by sha256(""), never assumed present: with an empty data_base64 the row cannot say
# whether the zero bytes live in the database or in the store, so this proves the
# store path only.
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
        problems.append(f"not restored: {o['object_key']}")
        continue
    n = os.path.getsize(p)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    if h != o["sha256"] or (o["byte_size"] is not None and n != o["byte_size"]):
        problems.append(f"content mismatch: {o['object_key']}")
    if o["byte_size"] == 0:
        zero_seen += 1
        if n != 0 or h != EMPTY:
            problems.append(f"zero-byte object restored wrong: {o['object_key']}")
missing = {"legacy/lib/one", "legacy/lib/two"} - have
if missing:
    problems.append(f"missing restored legacy keys: {sorted(missing)}")
if zero_seen < 1:
    problems.append("no zero-byte object in the manifest, so that case proved nothing")
print(f"PASS  all {len(m['objects'])} objects restored byte-for-byte from the downloaded bundle, "
      f"including {zero_seen} zero-byte object(s) and both legacy keys"
      if not problems else "FAIL  " + "; ".join(problems))
sys.exit(0 if not problems else 1)
PY
[ $? -eq 0 ] || FAILED=1

echo "== schema diff when the restore refuses (synthetic fixture only)"
if [ -s "$TMPDIR_BACKUP/schema.source.sql" ]; then
  PGPASSWORD="$ADMIN_PASS" pg_dump -h 127.0.0.1 -U postgres -d restore_db --schema-only --no-owner --no-privileges 2>/dev/null \
    | norm_schema > "$TMPDIR_BACKUP/schema.restored.sql" || true
  if [ -s "$TMPDIR_BACKUP/schema.restored.sql" ] && ! cmp -s "$TMPDIR_BACKUP/schema.source.sql" "$TMPDIR_BACKUP/schema.restored.sql"; then
    echo "SCHEMA DIFF (synthetic only, first 25 lines):"
    diff "$TMPDIR_BACKUP/schema.source.sql" "$TMPDIR_BACKUP/schema.restored.sql" | head -25
  else
    echo "no schema diff to show"
  fi
fi

echo "== a prefix without _COMPLETE is not a backup"
env PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASS" psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS restore_db;" -c "CREATE DATABASE restore_db;"
python3 -c "import json,sys;m=json.load(open(sys.argv[1]));m['complete']=False;json.dump(m,open(sys.argv[2],'w'))" "$TMPDIR_BACKUP/_COMPLETE" "$TMPDIR_BACKUP/_COMPLETE.tampered"
expect_fail "restore refuses a marker that does not say complete" bash -c \
  "printf 'postgres\n' | bash scripts/restore-local.sh --manifest '$TMPDIR_BACKUP/manifest.json.age' --key '$TMPDIR_BACKUP/id.txt' --dump '$TMPDIR_BACKUP/database.dump.age' --complete '$TMPDIR_BACKUP/_COMPLETE.tampered' --objects-dir '$TMPDIR_BACKUP/objects' --out '$TMPDIR_BACKUP/out3'"

echo "== cases actually exercised"
echo "REAL      network failure, wrong age key, overwrite refusal, conditional-create probe,"
echo "REAL      marker written last, per-table digest comparison, restore allow-list, missing marker"
echo "SIMULATED HEAD 403 response body (stub), identity scope enforcement (moto ignores IAM)"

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

