#!/usr/bin/env bash
# Static checks for this repository: YAML parses, shell parses, Python compiles,
# and no file in the tree contains something that looks like a live secret.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0

echo "== YAML"
for f in .github/workflows/*.yml; do
  python3 -c "import sys,yaml; yaml.safe_load(open(sys.argv[1])); print('ok', sys.argv[1])" "$f" || fail=1
done

echo "== shell"
for f in scripts/*.sh; do bash -n "$f" && echo "ok $f" || fail=1; done

echo "== python"
for f in scripts/*.py; do python3 -m py_compile "$f" && echo "ok $f" || fail=1; done

echo "== secret-shaped strings (should be none)"
if grep -rnE '(age1[0-9a-z]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|postgres(ql)?://[^ "]+:[^ "@]+@)' \
     --include='*.yml' --include='*.py' --include='*.sh' --include='*.sql' --include='*.md' . ; then
  echo "::error::a secret-shaped string is present"; fail=1
else
  echo "ok none found"
fi

echo "== python unit checks"
python3 - <<'PY' || fail=1
import csv, json, os, subprocess, sys, tempfile
sys.path.insert(0, "scripts")
import inventory
d = tempfile.mkdtemp()
csvp = os.path.join(d, "inv.csv"); outp = os.path.join(d, "out.json")
rows = [
    {"sha256": "aa"*32, "byte_size": "10", "source": "db",   "object_key": ""},
    {"sha256": "aa"*32, "byte_size": "10", "source": "s3",   "object_key": "blobs/aa/" + "aa"*32},
    {"sha256": "bb"*32, "byte_size": "",   "source": "logo", "object_key": ""},
]
with open(csvp, "w", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=["sha256","byte_size","source","object_key"]); w.writeheader()
    [w.writerow(r) for r in rows]
subprocess.run([sys.executable, "scripts/inventory.py", csvp, outp], check=True)
got = json.load(open(outp))["objects"]
assert len(got) == 2, got
aa = [o for o in got if o["sha256"] == "aa"*32][0]
assert aa["sources"] == ["db","s3"] and aa["object_key"].startswith("blobs/aa/"), aa
print("ok inventory merges sources and keeps the content-addressed key")
PY

echo "== done"
exit $fail
