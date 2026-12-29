#!/usr/bin/env python3
"""Record what the snapshot actually contains, in a form a restore can be checked against.

A row count alone does not prove a restore: two different datasets can have the
same count. So every table gets a deterministic content digest as well, and the
set of tables is recorded whole - a restore that is missing a table is a failure,
not a subset that happens to match.
"""
import argparse, os, subprocess, sys
import common as c

FACT_SQL = """SELECT n.nspname || '.' || c.relname
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind = 'r' AND n.nspname IN ('public','drizzle')
 ORDER BY 1;"""

COUNT_SQL = ("SELECT count(*) FROM {t};")
DIGEST_SQL = ("SELECT coalesce(md5(string_agg(md5(t::text), '' ORDER BY md5(t::text))), 'empty') FROM {t} t;")

def psql(sql, snapshot=None, check=True):
    args = ["psql", "-X", "-Atq", "-v", "ON_ERROR_STOP=1"]
    if snapshot:
        sql = f"BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSET TRANSACTION SNAPSHOT '{snapshot}';\n{sql}\nCOMMIT;\n"
        args += ["-f", "-"]
        r = subprocess.run(args, input=sql, capture_output=True, text=True)
    else:
        r = subprocess.run(args + ["-c", sql], capture_output=True, text=True)
    if check and r.returncode != 0:
        c.fail("a catalog query failed: " + c.redact((r.stderr or "")[:200]))
    return r.stdout.strip()

def facts(snapshot=None):
    tables = [t for t in psql(FACT_SQL, snapshot).splitlines() if t.strip()]
    if not tables:
        c.fail("no tables found; refusing to treat an empty database as a backup source")
    rows = []
    for t in tables:
        n = int(psql(COUNT_SQL.format(t=t), snapshot))
        d = psql(DIGEST_SQL.format(t=t), snapshot)
        rows.append((t, n, d))
    return rows

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--snapshot", default=None)
    a = ap.parse_args()
    rows = facts(a.snapshot)
    with open(a.out, "w") as fh:
        fh.write("table\tcount\tdigest\n")
        for t, n, d in rows:
            fh.write(f"{t}\t{n}\t{d}\n")
    print(f"snapshot facts: {len(rows)} tables, {sum(r[1] for r in rows)} rows, digests recorded")

if __name__ == "__main__":
    main()
