-- hse-one-ops/sql/backup_reader_grants.sql
-- Run by the owner, as neondb_owner, in the Neon SQL Editor on the production
-- branch, immediately before a backup run. NOT run by CI. Contains NO password:
-- set it afterwards from the Neon Console role page ("Reset password"), which
-- shows the connection string once and keeps nothing in SQL history.
--
-- Why SQL and not "Create role" in the Console: a role created in the Neon
-- Console or API (or `neon roles create` without --access) is automatically a
-- member of neon_superuser, which carries CREATEDB, CREATEROLE, BYPASSRLS and
-- pg_write_all_data. That role can never be read-only. A role created with SQL
-- gets only the plain Postgres defaults.
-- Source: https://neon.com/docs/manage/roles (read Dec 29, 2026).

CREATE ROLE backup_reader
  LOGIN
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION
  NOBYPASSRLS
  INHERIT;

-- Belt and braces: even if a grant drifts later, this setting refuses writes
-- before they reach a table.
ALTER ROLE backup_reader SET default_transaction_read_only = on;

-- Just-in-time, not a standing door. Re-run this line right before each run and
-- the role closes itself again shortly after. No negative write test is ever run
-- against production: the proof is the catalog check in the workflow.
ALTER ROLE backup_reader VALID UNTIL (now() + interval '1 day');

GRANT CONNECT ON DATABASE neondb TO backup_reader;

GRANT USAGE ON SCHEMA public TO backup_reader;
GRANT USAGE ON SCHEMA drizzle TO backup_reader;

GRANT SELECT ON ALL TABLES    IN SCHEMA public  TO backup_reader;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public  TO backup_reader;
GRANT SELECT ON ALL TABLES    IN SCHEMA drizzle TO backup_reader;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA drizzle TO backup_reader;

-- Not granted, on purpose: INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER,
-- CREATE on any schema, TEMPORARY, any role membership, and any default-privilege
-- change for future tables. A table created after this script needs its own GRANT
-- before the backup can read it; the workflow fails closed on an unreadable table
-- rather than dumping a hole.

-- ---------------------------------------------------------------------------
-- Review, run immediately after the grants. Every count below is expected to be
-- zero except the table/sequence grants, and the workflow re-checks the same
-- facts from the catalog before it dumps anything.
-- ---------------------------------------------------------------------------

-- 1. memberships (must be none, and never neon_superuser)
SELECT r.rolname AS member_of, m.admin_option
  FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid
 WHERE m.member = 'backup_reader'::regrole;

-- 2. inherited and PUBLIC grants that could widen the role
SELECT n.nspname, c.relname, c.relkind, p.perm
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN LATERAL aclexplode(c.relacl) p
 WHERE p.grantee = 0            -- PUBLIC
   AND n.nspname IN ('public','drizzle')
 LIMIT 50;

SELECT count(*) AS public_schema_privileges
  FROM aclexplode((SELECT nspacl FROM pg_namespace WHERE nspname = 'public')) p
 WHERE p.grantee = 0;

-- 3. functions the role can execute (informational: EXECUTE on a function is not
--    a table write, but a SECURITY DEFINER function could be, so this is reviewed
--    by the owner rather than assumed safe)
SELECT count(*) AS executable_functions
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname IN ('public','drizzle')
   AND has_function_privilege('backup_reader', p.oid, 'EXECUTE');

-- 4. row-level security: any table with RLS would silently filter a dump
SELECT count(*) AS rls_enabled_tables
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind = 'r' AND n.nspname IN ('public','drizzle') AND c.relrowsecurity;

-- 5. sequences: SELECT is required to dump them, UPDATE/USAGE must not be held
SELECT count(*) FILTER (WHERE has_sequence_privilege('backup_reader', c.oid, 'UPDATE')) AS writable_sequences,
       count(*) FILTER (WHERE NOT has_sequence_privilege('backup_reader', c.oid, 'SELECT')) AS unreadable_sequences
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind = 'S' AND n.nspname IN ('public','drizzle');
