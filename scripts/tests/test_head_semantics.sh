#!/usr/bin/env bash
# Proves the one rule that keeps a backup from overwriting an earlier one:
# only a confirmed 404 means "absent". A 403 or a network error must fail the run.
# A stub `aws` stands in for the store, so nothing real is touched.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

mk_stub() { # mk_stub <exit code> <stderr text>
  cat > "$tmp/bin/aws" <<EOF
#!/usr/bin/env bash
echo "$2" >&2
exit $1
EOF
  chmod +x "$tmp/bin/aws"
}

export PATH="$tmp/bin:$PATH"
export B2_ENDPOINT="https://example.invalid"
export B2_SOURCE_BUCKET="src" B2_BACKUP_BUCKET="dst" B2_REGION="us-east-005"
export B2_SOURCE_KEY_ID="id" B2_SOURCE_APP_KEY="key"
export B2_BACKUP_KEY_ID="id2" B2_BACKUP_APP_KEY="key2"
export TMPDIR_BACKUP="$tmp"

check() { # check <name> <expected> <exit code> <stderr>
  mk_stub "$3" "$4"
  set +e
  out="$(cd "$here" && python3 -c "
import common as c
print(c.head('dst','runs/x/objects/y','destination'))
" 2>&1)"
  rc=$?
  set -e
  if [ "$2" = "absent" ] || [ "$2" = "present" ]; then
    got="$out"; want="$2"
  else
    got="fail"; [ "$rc" -ne 0 ] || got="wrongly-succeeded"
    want="fail"
  fi
  if [ "$got" = "$want" ]; then
    echo "ok   $1 -> $want"
  else
    echo "FAIL $1 -> got '$got' (rc=$rc) want '$want'"; exit 1
  fi
}

check "confirmed 404 means absent"            absent  254 "An error occurred (404) when calling the HeadObject operation: Not Found"
check "403 is not absence"                    fail    254 "An error occurred (403) when calling the HeadObject operation: Forbidden"
check "network error is not absence"          fail    1   "Could not connect to the endpoint URL"
check "present object is present"             present 0   ""
echo "all head-semantics cases passed"
