#!/usr/bin/env node
/**
 * Runs supabase/bench/scale.sql against a throwaway database inside the running
 * Supabase container, then drops it. Same approach as scripts/run-sql-tests.mjs,
 * for the same reason: your development data is never touched, and the timings
 * are measured against a known-empty database rather than whatever happens to be
 * lying around.
 *
 *   npm run bench
 */
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const DB = 'erp_bench';
const projectId = 'real-estate-erp';
const container = `supabase_db_${projectId}`;

function psql(database, sql) {
  return execFileSync(
    'docker',
    ['exec', '-i', container, 'psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', database],
    { input: sql, encoding: 'utf8', stdio: ['pipe', 'inherit', 'inherit'] },
  );
}

try {
  execFileSync('docker', ['inspect', container], { stdio: 'ignore' });
} catch {
  console.error(`Cannot find the Supabase container "${container}". Run \`supabase start\` first.`);
  process.exit(1);
}

console.log(`==> creating ${DB}`);
psql('postgres', `drop database if exists ${DB}; create database ${DB};`);

try {
  const { readdirSync } = await import('node:fs');
  const dir = 'supabase/migrations';
  for (const file of readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()) {
    process.stdout.write(`    ${file}\n`);
    psql(DB, readFileSync(join(dir, file), 'utf8'));
  }
  console.log('==> running the benchmark\n');
  psql(DB, readFileSync('supabase/bench/scale.sql', 'utf8'));
} finally {
  console.log(`\n==> dropping ${DB}`);
  psql('postgres', `drop database if exists ${DB};`);
}
