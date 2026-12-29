// Database release helper for the manual, approval-gated workflows.
//
// It is the only place that reads DATABASE_URL. It never prints the URL, and it
// redacts anything that looks like one from an error message before exiting.
//
// Required environment:
//   DATABASE_URL          the connection string (a GitHub environment secret)
//   EXPECTED_DB_HOST      the hostname this run is allowed to reach
//   EXPECTED_DB_NAME      the database name this run is allowed to use
//   MODE                  journal | migrate
//   EXPECTED_BEFORE       "<rows> <digest>" the journal must show before anything
//   EXPECTED_AFTER        "<rows> <digest>" the journal must show after a migration
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';

const redact = (s) => String(s).replace(/postgres(ql)?:\/\/\S+/gi, '[redacted-uri]');

function die(message) {
  console.error(`FAIL  ${redact(message)}`);
  process.exit(1);
}

const url = process.env.DATABASE_URL;
if (!url) die('DATABASE_URL is not set in this environment');
const expectedHost = process.env.EXPECTED_DB_HOST || '';
const expectedDb = process.env.EXPECTED_DB_NAME || '';
const expectedBefore = process.env.EXPECTED_BEFORE || '';
const expectedAfter = process.env.EXPECTED_AFTER || '';
const mode = process.env.MODE || 'journal';
if (!expectedHost) die('EXPECTED_DB_HOST is not set');
if (!expectedDb) die('EXPECTED_DB_NAME is not set');
if (!['journal', 'migrate'].includes(mode)) die(`unknown mode ${mode}`);

let parsed;
try {
  parsed = new URL(url);
} catch {
  die('DATABASE_URL is not a valid URI');
}
const host = parsed.hostname;
if (host !== expectedHost) die(`refusing to connect: host does not match EXPECTED_DB_HOST`);
if (host.includes('-pooler')) die('refusing to connect through a pooled endpoint; use the direct URL');
const dbName = parsed.pathname.replace(/^\//, '');
if (dbName !== expectedDb) die('refusing to connect: database name does not match EXPECTED_DB_NAME');
console.log('target host and database name match the expected values');

// Resolve pg from the app checkout (the workflow runs with working-directory: app),
// not from this file's directory, so the ops repo needs no node_modules of its own.
const requireFromApp = createRequire(`${process.cwd()}/package.json`);
const pg = requireFromApp('pg');
const client = new pg.Client({ connectionString: url, ssl: { rejectUnauthorized: true } });

const JOURNAL = `SELECT count(*)::int AS n,
  md5(string_agg(created_at::text || chr(58) || hash, chr(10) ORDER BY created_at)) AS digest
  FROM drizzle.__drizzle_migrations`;

const MULTISITE = `SELECT
  count(*) FILTER (WHERE a > 1) AS multi_site_scope_needed,
  count(*) FILTER (WHERE a = 0) AS no_active_site,
  count(*) AS scoped_memberships
  FROM (SELECT (SELECT count(*) FROM sites s
                WHERE s.organization_id = m.organization_id AND s.active) AS a
        FROM memberships m WHERE m.role IN ('member', 'supervisor')) t`;

async function journal() {
  const r = await client.query(JOURNAL);
  const row = r.rows[0];
  return `${row.n} ${row.digest}`;
}

try {
  await client.connect();
  const who = await client.query('SELECT current_database() AS db');
  if (who.rows[0].db !== expectedDb) die('connected database is not the expected one');
  console.log(`connected database name verified`);

  const before = await journal();
  console.log(`journal_before: ${before}`);
  if (expectedBefore && before !== expectedBefore) {
    die(`journal_before does not match the expected value (expected ${expectedBefore})`);
  }
  if (expectedBefore) console.log('journal_before matches the expected value');

  try {
    const m = await client.query(MULTISITE);
    const row = m.rows[0];
    console.log(
      `multisite: scoped_memberships=${row.scoped_memberships} ` +
        `multi_site_scope_needed=${row.multi_site_scope_needed} no_active_site=${row.no_active_site}`,
    );
  } catch (e) {
    console.log(`multisite: not measurable on this schema (${redact(e.message).slice(0, 120)})`);
  }

  if (mode === 'migrate') {
    await client.end();
    console.log('running the official migration CLI');
    const code = await new Promise((resolve) => {
      const child = spawn('npm', ['run', 'db:migrate'], {
        stdio: 'inherit',
        env: { ...process.env, HSE_ALLOW_MANAGED_MIGRATION: '1' },
      });
      child.on('exit', (c) => resolve(c ?? 1));
    });
    if (code !== 0) die(`the migration CLI exited ${code}`);
    const after = new pg.Client({ connectionString: url, ssl: { rejectUnauthorized: true } });
    await after.connect();
    const r = await after.query(JOURNAL);
    const value = `${r.rows[0].n} ${r.rows[0].digest}`;
    console.log(`journal_after: ${value}`);
    await after.end();
    if (expectedAfter && value !== expectedAfter) {
      die(`journal_after does not match the expected value (expected ${expectedAfter})`);
    }
    if (expectedAfter) console.log('journal_after matches the expected value');
  } else {
    await client.end();
    console.log('journal-only run, nothing was written');
  }
} catch (error) {
  die(error && error.message ? error.message : 'unexpected failure');
}
