// Database release helper for the manual, approval-gated workflows.
//
// It is the only place that reads DATABASE_URL. It never prints the URL, and it
// reports only fixed diagnostics and safe SQLSTATEs, never raw errors.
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
import path from 'node:path';

function die(message) {
  console.error(`FAIL  ${message}`);
  process.exit(1);
}

const url = process.env.DATABASE_URL;
if (!url) die('DATABASE_URL is not set in this environment');
const expectedHost = process.env.EXPECTED_DB_HOST || '';
const expectedDb = process.env.EXPECTED_DB_NAME || '';
const expectedBefore = '20 0d98f5d7160fe4ecb2bee13f5b88266c';
const expectedAfter = '28 5a805297d2e8e188150e334bf4a0fd7c';
if (process.env.EXPECTED_BEFORE && process.env.EXPECTED_BEFORE !== expectedBefore) die('unexpected configured baseline');
if (process.env.EXPECTED_AFTER && process.env.EXPECTED_AFTER !== expectedAfter) die('unexpected configured target');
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
if (!['postgres:', 'postgresql:'].includes(parsed.protocol)) die('invalid database protocol');
if (parsed.port && parsed.port !== '5432') die('unexpected database port');
for (const key of parsed.searchParams.keys()) {
  if (!['sslmode', 'channel_binding'].includes(key)) die('unexpected connection parameter');
}
if (!['require','verify-full'].includes(parsed.searchParams.get('sslmode'))) die('a TLS-required direct Neon URL is required');
const host = parsed.hostname;
if (host !== expectedHost) die(`refusing to connect: host does not match EXPECTED_DB_HOST`);
if (host.includes('-pooler')) die('refusing to connect through a pooled endpoint; use the direct URL');
const dbName = parsed.pathname.replace(/^\//, '');
if (dbName !== expectedDb) die('refusing to connect: database name does not match EXPECTED_DB_NAME');
console.log('target host and database name match the expected values');

// Resolve dependencies relative to the checked-out app (working-directory), not ops/scripts.
const requireApp = createRequire(path.join(process.cwd(), 'package.json'));
const pg = requireApp('pg');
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
  if (before !== expectedBefore && !(mode === 'journal' && before === expectedAfter)) {
    die('journal does not match an allowed exact release state');
  }
  console.log('journal matches an allowed exact release state');

  try {
    const m = await client.query(MULTISITE);
    const row = m.rows[0];
    console.log(
      `multisite: scoped_memberships=${row.scoped_memberships} ` +
        `multi_site_scope_needed=${row.multi_site_scope_needed} no_active_site=${row.no_active_site}`,
    );
    if (mode === 'migrate' && (Number(row.multi_site_scope_needed) > 0 || Number(row.no_active_site) > 0)) die('site assignments require review before migration');
  } catch (e) {
    die('multi-site readiness query failed');
  }

  if (mode === 'migrate') {
    await client.end();
    console.log('running the official migration CLI');
    const code = await new Promise((resolve) => {
      const child = spawn('npm', ['run', 'db:migrate'], {
        // The CLI may emit errors containing connection context; never forward raw child output.
        stdio: 'ignore',
        env: { ...process.env, HSE_ALLOW_MANAGED_MIGRATION: '1' },
      });
      child.on('error', () => resolve(1));
      child.on('exit', (c) => resolve(c ?? 1));
    });
    if (code !== 0) die(`the migration CLI exited ${code}`);
    const after = new pg.Client({ connectionString: url, ssl: { rejectUnauthorized: true } });
    await after.connect();
    const r = await after.query(JOURNAL);
    const value = `${r.rows[0].n} ${r.rows[0].digest}`;
    console.log(`journal_after: ${value}`);
    await after.end();
    if (value !== expectedAfter) {
      die(`journal_after does not match the expected value (expected ${expectedAfter})`);
    }
    console.log('journal_after matches the expected value');
  } else {
    await client.end();
    console.log('journal-only run, nothing was written');
  }
} catch (error) {
  const code = typeof error?.code === 'string' && /^[A-Z0-9]{5}$/.test(error.code) ? ` (SQLSTATE ${error.code})` : '';
  die(`database release failed${code}`);
}
