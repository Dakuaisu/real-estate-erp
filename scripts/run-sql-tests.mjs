#!/usr/bin/env node
/**
 * Cross-platform SQL test runner. Works in PowerShell, cmd, bash and zsh.
 *
 *   npm run test:sql                           # local Supabase stack, isolated
 *   npm run test:sql -- --url <postgres-url>   # an already-prepared database
 *
 * Default mode needs only Docker and a running `supabase start` — no local psql
 * install and no Bash. It creates a throwaway database inside the Supabase
 * Postgres container, applies the shim + every migration + the test helpers into
 * it, runs the suites, and drops it again. Your development data is never
 * touched, and the assertions get a known-empty database to count against.
 *
 * It also runs against the real cluster's roles — genuine anon / authenticated /
 * service_role — which is what makes the RLS suite meaningful.
 *
 * --url mode runs the suites directly against the database you name, and expects
 * it to already have the migrations applied and to hold NO application data (the
 * RLS suite asserts exact row counts). Use it for CI, and point it at staging
 * rather than production. Every test file wraps itself in a transaction and rolls
 * back, but that is not a reason to aim it at live data.
 *
 * scripts/run-sql-tests.sh remains for Linux CI without Docker: it builds its own
 * Postgres cluster from scratch. Same test files either way.
 */

import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const testsDir = join(repoRoot, 'supabase', 'tests');
const migrationsDir = join(repoRoot, 'supabase', 'migrations');
const SCRATCH_DB = 'erp_sql_tests';

const args = process.argv.slice(2);
const flagUrl = (() => {
  const i = args.indexOf('--url');
  if (i >= 0) return args[i + 1];
  return args.find((a) => a.startsWith('--url='))?.slice('--url='.length);
})();
const databaseUrl = flagUrl ?? process.env.DATABASE_URL ?? null;

function fail(message) {
  console.error(`\n${message}`);
  process.exit(1);
}

/** supabase_db_<project_id>, read from config.toml so a rename cannot break it. */
function dbContainerName() {
  const configPath = join(repoRoot, 'supabase', 'config.toml');
  if (!existsSync(configPath)) fail('supabase/config.toml not found.');
  const match = readFileSync(configPath, 'utf8').match(/^\s*project_id\s*=\s*"([^"]+)"/m);
  if (!match) fail('Could not read project_id from supabase/config.toml.');
  return `supabase_db_${match[1]}`;
}

const container = databaseUrl ? null : dbContainerName();

/** `silence` hides psql's output entirely — used for the setup steps. */
function run(command, commandArgs, { input, silence = false } = {}) {
  const result = spawnSync(command, commandArgs, {
    input,
    stdio: ['pipe', silence ? 'pipe' : 'inherit', silence ? 'pipe' : 'inherit'],
  });
  if (result.error?.code === 'ENOENT') {
    fail(
      databaseUrl
        ? `${command} was not found on PATH. Install the Postgres client tools, or drop --url to run through Docker.`
        : `${command} was not found on PATH. Install Docker, or pass --url <postgres-url> to use a local psql.`,
    );
  }
  return result;
}

/** psql against the target: inside the container, or locally with --url. */
function psql(sql, { silence = false, db = SCRATCH_DB } = {}) {
  // -q always: the interesting output is \echo headers and assertion notices.
  const flags = ['-v', 'ON_ERROR_STOP=1', '-q'];

  return databaseUrl
    ? run('psql', [databaseUrl, ...flags], { input: sql, silence })
    : run('docker', ['exec', '-i', container, 'psql', '-U', 'postgres', '-d', db, ...flags], {
        input: sql,
        silence,
      });
}

function psqlFile(filePath, options) {
  return psql(readFileSync(filePath), options).status === 0;
}

function dockerReady() {
  if (run('docker', ['--version'], { silence: true }).status !== 0) {
    fail(
      'Docker is not available.\n' +
        'Start Docker, or run against a prepared database instead:\n' +
        '  npm run test:sql -- --url postgresql://postgres:postgres@127.0.0.1:54322/postgres',
    );
  }
  const ps = run('docker', ['ps', '--filter', `name=^/${container}$`, '--format', '{{.Names}}'], {
    silence: true,
  });
  if (ps.stdout?.toString().trim() !== container) {
    fail(
      `The local Supabase database container (${container}) is not running.\n` +
        'Start it with:  supabase start',
    );
  }
}

function dropScratchDb() {
  run(
    'docker',
    ['exec', '-i', container, 'dropdb', '-U', 'postgres', '--if-exists', '--force', SCRATCH_DB],
    { silence: true },
  );
}

function createScratchDb() {
  dropScratchDb();
  const created = run('docker', ['exec', '-i', container, 'createdb', '-U', 'postgres', SCRATCH_DB], {
    silence: true,
  });
  if (created.status !== 0) {
    fail(`Could not create the ${SCRATCH_DB} database:\n${created.stderr?.toString() ?? ''}`);
  }
}

// -----------------------------------------------------------------------------

let cleanUp = () => {};

if (databaseUrl) {
  console.log(`==> running against ${databaseUrl.replace(/:\/\/[^@]*@/, '://***@')}`);
  console.log('    (expects migrations applied and no application data)');
} else {
  dockerReady();
  console.log(`==> ${container}: building a throwaway ${SCRATCH_DB} database`);
  createScratchDb();
  cleanUp = dropScratchDb;

  // The shim supplies the auth schema for this new database. The anon /
  // authenticated / service_role roles are cluster-wide and already exist, so its
  // guarded CREATE ROLE calls are no-ops.
  if (!psqlFile(join(testsDir, '00_local_shim.sql'), { silence: true })) {
    cleanUp();
    fail('Could not apply supabase/tests/00_local_shim.sql.');
  }

  console.log('==> applying migrations');
  for (const name of readdirSync(migrationsDir).filter((f) => f.endsWith('.sql')).sort()) {
    console.log(`    ${name}`);
    if (!psqlFile(join(migrationsDir, name), { silence: true })) {
      cleanUp();
      fail(`Migration failed: ${name}`);
    }
  }
}

const testFiles = readdirSync(testsDir)
  .filter((name) => name.endsWith('_test.sql'))
  .sort();

if (testFiles.length === 0) {
  cleanUp();
  fail(`No *_test.sql files found in ${testsDir}.`);
}

console.log('==> applying test helpers');
if (!psqlFile(join(testsDir, '00_test_helpers.sql'), { silence: true })) {
  cleanUp();
  fail('Could not apply supabase/tests/00_test_helpers.sql.');
}

let failedFile = null;
for (const name of testFiles) {
  console.log(`\n==> ${name}`);
  if (!psqlFile(join(testsDir, name))) {
    failedFile = name;
    break;
  }
}

if (databaseUrl) {
  // Nothing was created for us to throw away, so tidy the helpers back out.
  console.log('\n==> removing test helpers');
  psqlFile(join(testsDir, '99_drop_test_helpers.sql'), { silence: true });
} else {
  cleanUp();
}

if (failedFile) {
  console.error(`\n!!! FAILED: ${failedFile}`);
  process.exit(1);
}

console.log('\n==> all SQL tests passed');
