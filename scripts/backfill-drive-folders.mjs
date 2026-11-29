#!/usr/bin/env node
/**
 * One-off: create the Google Drive subfolder for every property and tenant that
 * does not have one yet, and store the folder id on the record.
 *
 * New records get their folder automatically when they are created (Build Spec
 * Section 7.6). This script is for the initial load of an existing portfolio —
 * 700+ properties — which is exactly the case Section 8 says to pace rather than
 * fire all at once.
 *
 * Usage (from the repo root, with .env.local populated):
 *   node --env-file=.env.local scripts/backfill-drive-folders.mjs
 *   node --env-file=.env.local scripts/backfill-drive-folders.mjs --dry-run
 *   node --env-file=.env.local scripts/backfill-drive-folders.mjs --only=tenants
 *
 * Uses SUPABASE_SECRET_KEY because it has to see and update every record
 * regardless of RLS. Run it from a trusted machine, never from the browser.
 */

import { createClient } from '@supabase/supabase-js';
import { google } from 'googleapis';
import { listMissingFolders } from './lib/drive-folder-pages.mjs';

const FOLDER_MIME = 'application/vnd.google-apps.folder';

/** Small enough to stay well inside Drive's per-user write limits. */
const CONCURRENCY = 3;
const PAUSE_MS = 1000;
const RETRIES = 4;

const args = process.argv.slice(2);
const dryRun = args.includes('--dry-run');
const onlyArg = args.find((a) => a.startsWith('--only='));
const only = onlyArg ? onlyArg.split('=')[1] : 'both';

function requireEnv(name) {
  const value = process.env[name];
  if (!value) {
    console.error(`Missing ${name}. Populate .env.local and pass --env-file=.env.local.`);
    process.exit(1);
  }
  return value;
}

const supabase = createClient(
  requireEnv('NEXT_PUBLIC_SUPABASE_URL'),
  requireEnv('SUPABASE_SECRET_KEY'),
  { auth: { autoRefreshToken: false, persistSession: false } },
);

/*
 * The same credential the app uses, resolved the same way — an explicit
 * GOOGLE_DRIVE_AUTH_MODE wins, otherwise whichever is configured. This script
 * cannot import src/lib/drive.ts (it is plain Node, not the Next build), so the
 * resolution is repeated here rather than shared. If one changes, change both.
 */
function driveAuthMode() {
  const explicit = process.env.GOOGLE_DRIVE_AUTH_MODE?.trim().toLowerCase();
  if (explicit === 'oauth' || explicit === 'service_account') return explicit;
  if (explicit) {
    throw new Error(`GOOGLE_DRIVE_AUTH_MODE must be 'oauth' or 'service_account'.`);
  }
  if (process.env.GOOGLE_OAUTH_REFRESH_TOKEN?.trim()) return 'oauth';
  if (process.env.GOOGLE_SERVICE_ACCOUNT_KEY?.trim()) return 'service_account';
  throw new Error(
    'Google Drive is not configured. Set GOOGLE_OAUTH_CLIENT_ID, ' +
      'GOOGLE_OAUTH_CLIENT_SECRET and GOOGLE_OAUTH_REFRESH_TOKEN, or ' +
      'GOOGLE_SERVICE_ACCOUNT_KEY.',
  );
}

function driveClient() {
  if (driveAuthMode() === 'service_account') {
    const raw = requireEnv('GOOGLE_SERVICE_ACCOUNT_KEY').trim();
    const json = raw.startsWith('{') ? raw : Buffer.from(raw, 'base64').toString('utf8');
    const creds = JSON.parse(json);

    const auth = new google.auth.JWT({
      email: creds.client_email,
      key: String(creds.private_key).replace(/\\n/g, '\n'),
      scopes: ['https://www.googleapis.com/auth/drive'],
    });
    return google.drive({ version: 'v3', auth });
  }

  // No access token, only a refresh token: the client exchanges one for the
  // other on the first call and re-exchanges as needed.
  const auth = new google.auth.OAuth2({
    clientId: requireEnv('GOOGLE_OAUTH_CLIENT_ID'),
    clientSecret: requireEnv('GOOGLE_OAUTH_CLIENT_SECRET'),
  });
  auth.setCredentials({ refresh_token: requireEnv('GOOGLE_OAUTH_REFRESH_TOKEN') });
  return google.drive({ version: 'v3', auth });
}

const drive = driveClient();

function folderName(name, id) {
  const clean = String(name).replace(/[\\/]/g, '-').trim() || 'Unnamed';
  return `${clean} [${id.slice(0, 8)}]`;
}

function escapeForQuery(value) {
  return value.replace(/\\/g, '\\\\').replace(/'/g, "\\'");
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Retries with exponential backoff on 429 / 5xx, which is how Drive signals throttling. */
async function withRetry(label, fn) {
  let lastError;
  for (let attempt = 0; attempt <= RETRIES; attempt += 1) {
    try {
      return await fn();
    } catch (error) {
      lastError = error;
      const status = error?.code ?? error?.response?.status;
      const retryable = status === 429 || (typeof status === 'number' && status >= 500);
      if (!retryable || attempt === RETRIES) break;

      const backoff = 2 ** attempt * 1000 + Math.floor(Math.random() * 500);
      console.warn(`  retrying ${label} in ${backoff}ms (status ${status})`);
      await sleep(backoff);
    }
  }
  throw lastError;
}

async function ensureFolder(parentId, name) {
  const found = await withRetry('files.list', () =>
    drive.files.list({
      q: `'${parentId}' in parents and name = '${escapeForQuery(name)}' and mimeType = '${FOLDER_MIME}' and trashed = false`,
      fields: 'files(id)',
      pageSize: 1,
      supportsAllDrives: true,
      includeItemsFromAllDrives: true,
    }),
  );

  const existing = found.data.files?.[0]?.id;
  if (existing) return { id: existing, reused: true };

  const created = await withRetry('files.create', () =>
    drive.files.create({
      requestBody: { name, mimeType: FOLDER_MIME, parents: [parentId] },
      fields: 'id',
      supportsAllDrives: true,
    }),
  );

  return { id: created.data.id, reused: false };
}

async function backfill(kind) {
  const table = kind === 'property' ? 'properties' : 'tenants';
  const rootId = requireEnv(
    kind === 'property'
      ? 'GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID'
      : 'GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID',
  );

  let rows;
  try {
    rows = await listMissingFolders(supabase, table);
  } catch (error) {
    console.error(`Could not list all ${table} without Drive folders: ${error.message}`);
    process.exitCode = 1;
    return;
  }

  console.log(`\n${table}: ${rows.length} record(s) without a Drive folder`);
  if (rows.length === 0) return;

  if (dryRun) {
    for (const row of rows) console.log(`  would create "${folderName(row.name, row.id)}"`);
    return;
  }

  let created = 0;
  let reused = 0;
  let failed = 0;

  for (let i = 0; i < rows.length; i += CONCURRENCY) {
    const batch = rows.slice(i, i + CONCURRENCY);

    await Promise.all(
      batch.map(async (row) => {
        try {
          const result = await ensureFolder(rootId, folderName(row.name, row.id));
          const { error: updateError } = await supabase
            .from(table)
            .update({ drive_folder_id: result.id })
            .eq('id', row.id);

          if (updateError) throw new Error(updateError.message);
          if (result.reused) reused += 1;
          else created += 1;
        } catch (cause) {
          failed += 1;
          console.error(`  FAILED ${row.name} (${row.id}): ${cause?.message ?? cause}`);
        }
      }),
    );

    console.log(`  ${Math.min(i + CONCURRENCY, rows.length)}/${rows.length}`);
    if (i + CONCURRENCY < rows.length) await sleep(PAUSE_MS);
  }

  console.log(`${table}: ${created} created, ${reused} already existed, ${failed} failed`);
  if (failed > 0) process.exitCode = 1;
}

if (only === 'both' || only === 'properties') await backfill('property');
if (only === 'both' || only === 'tenants') await backfill('tenant');

console.log('\nDone. Re-run safely at any time — records that already have a folder are skipped.');
