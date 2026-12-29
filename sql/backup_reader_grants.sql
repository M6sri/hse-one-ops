-- hse-one-ops/sql/backup_reader_grants.sql
-- Run ONCE by the owner, as neondb_owner, in the Neon SQL Editor on the
-- production branch. NOT run by CI. Contains NO password: set the password
-- afterwards from the Neon Console role page ("Reset password"), which shows
-- the connection string once and keeps nothing in SQL history.
--
-- Why SQL and not "Create role" in the Console: a role created in the Neon
-- Console or API (or `neon roles create` without --access) is automatically a
-- member of neon_superuser, which carries CREATEDB, CREATEROLE, BYPASSRLS and
-- pg_write_all_data. That role can never be read-only. A role created with SQL
-- gets only the plain Postgres defaults, and we grant the rest by hand.
-- Source: https://neon.com/docs/manage/roles (read Dec 29, 2026).

CREATE ROLE backup_reader
  LOGIN
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION
  NOBYPASSRLS
  INHERIT;

-- Belt and braces: even if a grant drifts later, this session setting refuses
-- writes before they reach a table.
ALTER ROLE backup_reader SET default_transaction_read_only = on;

-- The role is temporary by construction. Re-create or extend deliberately.
ALTER ROLE backup_reader VALID UNTIL '2027-03-31 00:00:00+00';

GRANT CONNECT ON DATABASE neondb TO backup_reader;

GRANT USAGE ON SCHEMA public TO backup_reader;
GRANT USAGE ON SCHEMA drizzle TO backup_reader;

GRANT SELECT ON ALL TABLES    IN SCHEMA public  TO backup_reader;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public  TO backup_reader;
GRANT SELECT ON ALL TABLES    IN SCHEMA drizzle TO backup_reader;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA drizzle TO backup_reader;

-- Not granted, on purpose: INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES,
-- TRIGGER, CREATE on any schema, TEMPORARY, any role membership, and any
-- default-privilege change for future tables. A table created after this
-- script needs its own GRANT before the backup can read it - the workflow
-- fails closed on an unreadable table rather than dumping a hole.
