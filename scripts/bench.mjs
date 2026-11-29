#!/usr/bin/env node
/**
 * Runs supabase/bench/scale.sql against a throwaway database inside a running
 * local Postgres container, then drops it. Same approach as run-sql-tests.mjs,
 * for the same reason: your development data is never touched, and the timings
 * are measured against a known-empty database rather than whatever happens to be
 * lying around.
 *
 *   npm run bench                              # local Supabase stack
 *   npm run bench -- --container <name>        # local Postgres 17 fixture
 */
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const DB = `erp_bench_${randomBytes(8).toString('hex')}`;
const args = process.argv.slice(2);
if (args.length !== 0 && (args.length !== 2 || args[0] !== '--container' || !/^[\w][\w.-]*$/.test(args[1]))) {
  console.error('Usage: npm run bench -- [--container <local Postgres container name>]');
  process.exit(1);
}
const projectId = readFileSync(join(root, 'supabase/config.toml'), 'utf8').match(/^\s*project_id\s*=\s*"([^"]+)"/m)?.[1];
if (!args[1] && !projectId) throw new Error('Could not read project_id from supabase/config.toml.');
const container = args[1] ?? `supabase_db_${projectId}`;

function psql(database, sql) {
  return execFileSync(
    'docker',
    ['exec', '-i', container, 'psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', database],
    { input: sql, encoding: 'utf8', stdio: ['pipe', 'inherit', 'inherit'] },
  );
}

try {
  const running = execFileSync('docker', ['container', 'inspect', '--format', '{{.State.Running}}', container], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  if (running.trim() !== 'true') throw new Error('Container is stopped.');
} catch {
  console.error(`Local PostgreSQL container "${container}" is not running. For the default Supabase container, run \`supabase start\` first.`);
  process.exit(1);
}

console.log(`==> creating ${DB}`);
psql('postgres', `create database ${DB};`);

try {
  // Supabase's auth schema lives in its main database, not this scratch one.
  psql(DB, readFileSync(join(root, 'supabase/tests/00_local_shim.sql'), 'utf8'));
  const dir = join(root, 'supabase/migrations');
  for (const file of readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()) {
    process.stdout.write(`    ${file}\n`);
    psql(DB, readFileSync(join(dir, file), 'utf8'));
  }
  console.log('==> running the benchmark\n');
  psql(DB, readFileSync(join(root, 'supabase/bench/scale.sql'), 'utf8'));
} finally {
  console.log(`\n==> dropping ${DB}`);
  psql('postgres', `drop database if exists ${DB};`);
}
