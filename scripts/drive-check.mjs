#!/usr/bin/env node
/**
 * Is the document vault actually working, and who is it working as?
 *
 *   npm run drive:check
 *
 * Run it BEFORE the cutover, against the service account, to find out what is
 * really there — if the quota limit comes back absent or zero, uploads are
 * already failing and the vault may hold less than the documents table claims.
 * Run it AFTER, against the OAuth user, to confirm the handshake works and the
 * account has room.
 *
 * It signs in the same way the app does — same env vars, same mode resolution —
 * so a pass here means the app will work, not that something similar will.
 */
import { google } from 'googleapis';

const gb = (n) => `${(Number(n) / 1024 ** 3).toFixed(2)} GB`;

function mode() {
  const explicit = process.env.GOOGLE_DRIVE_AUTH_MODE?.trim().toLowerCase();
  if (explicit === 'oauth' || explicit === 'service_account') return explicit;
  if (explicit) throw new Error(`GOOGLE_DRIVE_AUTH_MODE must be 'oauth' or 'service_account'.`);
  if (process.env.GOOGLE_OAUTH_REFRESH_TOKEN?.trim()) return 'oauth';
  if (process.env.GOOGLE_SERVICE_ACCOUNT_KEY?.trim()) return 'service_account';
  throw new Error(
    'Google Drive is not configured. Set the three GOOGLE_OAUTH_* variables, or ' +
      'GOOGLE_SERVICE_ACCOUNT_KEY.',
  );
}

/*
 * GOOGLE_DRIVE_API_ROOT points this diagnostic at something other than Google —
 * both the token exchange and the Drive API. Unset in every normal run; it
 * exists so this script can be exercised against a stub, and so a dry run is
 * possible without touching the real vault. Nothing in the application reads it.
 */
const STUB_ROOT = process.env.GOOGLE_DRIVE_API_ROOT;

function authFor(chosen) {
  if (chosen === 'service_account') {
    const raw = process.env.GOOGLE_SERVICE_ACCOUNT_KEY.trim();
    const json = raw.startsWith('{') ? raw : Buffer.from(raw, 'base64').toString('utf8');
    const creds = JSON.parse(json);
    return new google.auth.JWT({
      email: creds.client_email,
      key: String(creds.private_key).replace(/\\n/g, '\n'),
      scopes: ['https://www.googleapis.com/auth/drive'],
    });
  }

  const auth = new google.auth.OAuth2({
    clientId: process.env.GOOGLE_OAUTH_CLIENT_ID,
    clientSecret: process.env.GOOGLE_OAUTH_CLIENT_SECRET,
    ...(STUB_ROOT ? { endpoints: { oauth2TokenUrl: new URL('token', STUB_ROOT).toString() } } : {}),
  });
  // No access token, only the refresh token: the client exchanges one for the
  // other on the first call. Same shape as src/lib/drive.ts.
  auth.setCredentials({ refresh_token: process.env.GOOGLE_OAUTH_REFRESH_TOKEN });
  return auth;
}

const chosen = mode();

const drive = google.drive({
  version: 'v3',
  auth: authFor(chosen),
  ...(STUB_ROOT ? { rootUrl: STUB_ROOT } : {}),
});

console.log(`\nSigning in as: ${chosen === 'oauth' ? 'OAuth user' : 'service account'}\n`);

let about;
try {
  about = (
    await drive.about.get({ fields: 'user(emailAddress,displayName),storageQuota(limit,usage)' })
  ).data;
} catch (cause) {
  const message = cause?.message ?? String(cause);
  console.error(`Could not reach Google Drive: ${message}\n`);
  if (/invalid_grant/i.test(message)) {
    console.error(
      'invalid_grant means the refresh token is dead — revoked, or minted while the\n' +
        'OAuth consent screen was still in Testing, which gives it a seven-day life.\n' +
        'Re-run: node scripts/authorize-drive.mjs\n',
    );
  }
  process.exit(1);
}

const limit = about.storageQuota?.limit;
const usage = about.storageQuota?.usage;

console.log(`  Account:  ${about.user?.emailAddress ?? '(unknown)'}`);
console.log(
  `  Storage:  ${limit ? `${gb(usage ?? 0)} of ${gb(limit)} used` : 'NO QUOTA LIMIT REPORTED'}`,
);

let failed = false;

if (!limit || Number(limit) === 0) {
  failed = chosen === 'oauth';
  console.log(
    `\n  ${chosen === 'oauth' ? 'PROBLEM' : 'EXPECTED'}: this identity has no storage of its own.\n` +
      (chosen === 'service_account'
        ? '  Service accounts cannot own files. Every document uploaded so far is owned by\n' +
          '  an identity with zero quota, which is what the move to OAuth-user auth fixes.\n' +
          '  Do NOT delete the service account after cutting over — deleting it destroys\n' +
          '  every file it owns.\n'
        : '  An OAuth user should have a real quota. Check that consent was given as a\n' +
          '  genuine Google account.\n'),
  );
}

// The two root folders have to be reachable and writable, which is a different
// question from being signed in.
for (const [label, envName] of [
  ['Properties', 'GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID'],
  ['Tenants', 'GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID'],
]) {
  const id = process.env[envName];
  if (!id) {
    console.log(`\n  ${label} root folder: ${envName} is not set.`);
    failed = true;
    continue;
  }

  try {
    const { data } = await drive.files.get({
      fileId: id,
      fields: 'id, name, capabilities(canAddChildren), owners(emailAddress)',
      supportsAllDrives: true,
    });
    const canWrite = data.capabilities?.canAddChildren ?? false;
    console.log(
      `\n  ${label} root folder: "${data.name}"` +
        `\n      owner:    ${data.owners?.[0]?.emailAddress ?? '(shared drive)'}` +
        `\n      writable: ${canWrite ? 'yes' : 'NO'}`,
    );
    if (!canWrite) failed = true;
  } catch (cause) {
    console.log(`\n  ${label} root folder: could not be read — ${cause?.message ?? cause}`);
    failed = true;
  }
}

console.log('');
process.exit(failed ? 1 : 0);
