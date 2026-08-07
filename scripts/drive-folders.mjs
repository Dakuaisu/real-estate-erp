#!/usr/bin/env node
/**
 * Find or create the two root folders, and print the two lines to paste.
 *
 *   npm run drive:folders              list what is already in the Drive
 *   npm run drive:folders -- --create  find or create them, print the env lines
 *
 * The alternative is opening Drive, making two folders by hand, and copying an
 * id out of each URL — which works, but is exactly the sort of step where a
 * character goes missing and the failure arrives later as "folder not found".
 *
 * LOOK AT THE LIST BEFORE CREATING. If this portfolio already has a document
 * vault — folders from an earlier service-account setup, or from another Google
 * account — those are the folders to use, and creating a second empty pair would
 * quietly strand every document already uploaded. The listing shows the owner of
 * each folder for exactly that reason.
 *
 * --create is idempotent: a folder with the same name is reused, never
 * duplicated.
 */
import { google } from 'googleapis';

const FOLDER_MIME = 'application/vnd.google-apps.folder';
const args = process.argv.slice(2);
const has = (flag) => args.includes(flag);
const valueOf = (flag, fallback) => {
  const hit = args.find((a) => a.startsWith(`${flag}=`));
  return hit ? hit.slice(flag.length + 1) : fallback;
};

const PROPERTIES_NAME = valueOf('--properties-name', 'Rent Collections - Properties');
const TENANTS_NAME = valueOf('--tenants-name', 'Rent Collections - Tenants');
const STUB_ROOT = process.env.GOOGLE_DRIVE_API_ROOT;

function auth() {
  const refreshToken = process.env.GOOGLE_OAUTH_REFRESH_TOKEN?.trim();
  if (!refreshToken) {
    console.error(
      '\nGOOGLE_OAUTH_REFRESH_TOKEN is not set. Run `npm run drive:authorize` first.\n',
    );
    process.exit(1);
  }
  const client = new google.auth.OAuth2({
    clientId: process.env.GOOGLE_OAUTH_CLIENT_ID,
    clientSecret: process.env.GOOGLE_OAUTH_CLIENT_SECRET,
    ...(STUB_ROOT ? { endpoints: { oauth2TokenUrl: new URL('token', STUB_ROOT).toString() } } : {}),
  });
  client.setCredentials({ refresh_token: refreshToken });
  return client;
}

const drive = google.drive({
  version: 'v3',
  auth: auth(),
  ...(STUB_ROOT ? { rootUrl: STUB_ROOT } : {}),
});

const escape = (v) => v.replace(/\\/g, '\\\\').replace(/'/g, "\\'");

async function findByName(name) {
  const { data } = await drive.files.list({
    q: `name = '${escape(name)}' and mimeType = '${FOLDER_MIME}' and trashed = false`,
    fields: 'files(id, name, owners(emailAddress))',
    orderBy: 'createdTime',
    pageSize: 10,
    supportsAllDrives: true,
    includeItemsFromAllDrives: true,
  });
  return data.files ?? [];
}

async function listFolders() {
  const PAGE = 100;
  const { data } = await drive.files.list({
    q: `mimeType = '${FOLDER_MIME}' and trashed = false and 'root' in parents`,
    fields: 'files(id, name, owners(emailAddress))',
    orderBy: 'name',
    pageSize: PAGE,
    supportsAllDrives: true,
    includeItemsFromAllDrives: true,
  });
  const files = data.files ?? [];
  // Say so rather than let a full page read as the whole Drive.
  return { files, truncated: files.length >= PAGE };
}

async function findOrCreate(name) {
  const existing = await findByName(name);
  if (existing[0]?.id) {
    return { id: existing[0].id, name: existing[0].name, created: false };
  }

  const { data } = await drive.files.create({
    requestBody: { name, mimeType: FOLDER_MIME },
    fields: 'id, name',
    supportsAllDrives: true,
  });
  if (!data.id) throw new Error(`Drive did not return an id for "${name}".`);
  return { id: data.id, name: data.name ?? name, created: true };
}

if (!has('--create')) {
  const { files: folders, truncated } = await listFolders();
  console.log('\nTop-level folders in this Drive:\n');
  if (folders.length === 0) {
    console.log('  (none)');
  }
  for (const f of folders) {
    console.log(`  ${f.id}   ${f.name}`);
    console.log(`  ${' '.repeat(f.id.length)}   owned by ${f.owners?.[0]?.emailAddress ?? '(shared drive)'}`);
  }
  if (truncated) {
    console.log('\n  …and more. Only the first 100 top-level folders are shown.');
  }
  console.log(
    '\nIf two of these are already the document vault, put their ids in .env.local:\n' +
      '\n  GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID=<id>' +
      '\n  GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID=<id>\n' +
      '\nIf there is no vault yet, create one:\n' +
      '\n  npm run drive:folders -- --create\n',
  );
  process.exit(0);
}

console.log('\nLooking for the two root folders, and creating whichever is missing…\n');

const properties = await findOrCreate(PROPERTIES_NAME);
const tenants = await findOrCreate(TENANTS_NAME);

for (const f of [properties, tenants]) {
  console.log(`  ${f.created ? 'created ' : 'reusing '} ${f.name}`);
}

console.log('\n----------------------------------------------------------------');
console.log('Add these two lines to .env.local, and set the same pair in Vercel:\n');
console.log(`GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID=${properties.id}`);
console.log(`GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID=${tenants.id}`);
console.log('----------------------------------------------------------------\n');
console.log('Then confirm the whole thing:  npm run drive:check\n');
