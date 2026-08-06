/*
 * Fails the BUILD if this module is ever imported from a client component.
 *
 * It reads GOOGLE_OAUTH_REFRESH_TOKEN, which opens the whole Drive account. Nothing imports it from the
 * client today, and the production bundle was checked — but that is a fact
 * about this commit, not a rule. One `'use client'` added to the wrong file
 * and the secret is in a script tag; this turns that into a build error
 * instead of an incident.
 */
import 'server-only';

import { google, type drive_v3 } from 'googleapis';
import { Readable } from 'node:stream';

/**
 * Google Drive document vault (Build Spec Section 8).
 *
 * Server-only. Neither credential ever reaches the browser: uploads go to a
 * Route Handler, which is the only thing that touches this module.
 *
 * ---------------------------------------------------------------------------
 * WHO the app signs in AS, and why it changed.
 *
 * It used to be a service account, writing into a folder in somebody's personal
 * My Drive. That arrangement is not supported by Google and was always going to
 * stop working: a service account has NO storage quota of its own and cannot own
 * files, and in Drive the CREATOR owns the file — ownership is not inherited
 * from the parent folder. So every document uploaded was owned by an identity
 * with zero quota, which ends in 403 storageQuotaExceeded at a moment Google
 * chooses. There are only three arrangements, and only two of them work:
 *
 *   service account -> Shared Drive   works, but Shared Drives are a Google
 *                                     Workspace feature. Not available on a
 *                                     personal Gmail account.
 *   OAuth user      -> My Drive       works on a free Gmail. This is what we do.
 *   service account -> My Drive       unsupported. This is what we had.
 *
 * Under OAuth-user auth the app holds a refresh token belonging to one real
 * Google account — the account that owns the vault — and files are owned by that
 * person and consume their quota. No member of staff ever sees a Google consent
 * screen: one person authorizes once, and the resulting token is a server-side
 * secret exactly as the service-account key was.
 * ---------------------------------------------------------------------------
 *
 * Known, accepted trade-off (Section 8), UNCHANGED by any of the above: both
 * root folders are held by one identity rather than permissioned per property,
 * so a property manager's document access is scoped by what the app shows them,
 * not by native Drive permissions. Anyone with separate direct access to the
 * parent folders could browse across properties. This was a product decision,
 * not an oversight — do not "fix" it by adding per-property Drive ACLs
 * (Section 11).
 */

const DRIVE_SCOPES = ['https://www.googleapis.com/auth/drive'];
const FOLDER_MIME = 'application/vnd.google-apps.folder';

export type EntityKind = 'property' | 'tenant';
export type DriveAuthMode = 'oauth' | 'service_account';

/**
 * Which credential to use.
 *
 * GOOGLE_DRIVE_AUTH_MODE settles it outright when set, so a rollback during
 * cutover is one environment variable in Vercel rather than a redeploy.
 *
 * When it is NOT set, the mode is inferred from which credentials actually
 * exist rather than defaulting to a fixed answer. A fixed default of 'oauth'
 * would mean that deploying this code before finishing the Google Cloud setup
 * breaks every upload; a fixed default of 'service_account' would mean that
 * setting the OAuth variables appears to do nothing. Inference cannot produce
 * either surprise: whatever is configured is what gets used, and the error when
 * NOTHING is configured names both options.
 */
export function driveAuthMode(): DriveAuthMode {
  const explicit = process.env.GOOGLE_DRIVE_AUTH_MODE?.trim().toLowerCase();
  if (explicit === 'oauth' || explicit === 'service_account') return explicit;
  if (explicit) {
    throw new Error(
      `GOOGLE_DRIVE_AUTH_MODE must be 'oauth' or 'service_account', not '${explicit}'.`,
    );
  }

  if (process.env.GOOGLE_OAUTH_REFRESH_TOKEN?.trim()) return 'oauth';
  if (process.env.GOOGLE_SERVICE_ACCOUNT_KEY?.trim()) return 'service_account';

  throw new Error(
    'Google Drive is not configured. Set GOOGLE_OAUTH_CLIENT_ID, ' +
      'GOOGLE_OAUTH_CLIENT_SECRET and GOOGLE_OAUTH_REFRESH_TOKEN (see README section 4), ' +
      'or GOOGLE_SERVICE_ACCOUNT_KEY to keep using the old service account.',
  );
}

function oauthCredentials(): { clientId: string; clientSecret: string; refreshToken: string } {
  const clientId = process.env.GOOGLE_OAUTH_CLIENT_ID?.trim();
  const clientSecret = process.env.GOOGLE_OAUTH_CLIENT_SECRET?.trim();
  const refreshToken = process.env.GOOGLE_OAUTH_REFRESH_TOKEN?.trim();

  const missing = [
    clientId ? null : 'GOOGLE_OAUTH_CLIENT_ID',
    clientSecret ? null : 'GOOGLE_OAUTH_CLIENT_SECRET',
    refreshToken ? null : 'GOOGLE_OAUTH_REFRESH_TOKEN',
  ].filter(Boolean);

  if (missing.length) {
    throw new Error(`Google Drive OAuth is missing ${missing.join(', ')}.`);
  }

  return { clientId: clientId!, clientSecret: clientSecret!, refreshToken: refreshToken! };
}

function serviceAccountCredentials(): { client_email: string; private_key: string } {
  const raw = process.env.GOOGLE_SERVICE_ACCOUNT_KEY;
  if (!raw) {
    throw new Error('GOOGLE_SERVICE_ACCOUNT_KEY is not set.');
  }

  // Accept the raw JSON key or a base64-encoded copy of it; base64 is easier to
  // paste into Vercel's environment variable UI without newline mangling.
  const trimmed = raw.trim();
  const json = trimmed.startsWith('{') ? trimmed : Buffer.from(trimmed, 'base64').toString('utf8');

  const parsed = JSON.parse(json) as { client_email?: string; private_key?: string };
  if (!parsed.client_email || !parsed.private_key) {
    throw new Error('GOOGLE_SERVICE_ACCOUNT_KEY is missing client_email or private_key.');
  }

  return {
    client_email: parsed.client_email,
    // Survives being stored with literal \n escapes.
    private_key: parsed.private_key.replace(/\\n/g, '\n'),
  };
}

/**
 * The credential itself.
 *
 * Note what is NOT set on the OAuth path: an access token. Handing the client a
 * refresh token and nothing else is the whole trick — google-auth-library sees
 * that it has no usable token, exchanges the refresh token for one on the first
 * request, and re-exchanges it whenever it expires. There is no access token to
 * store, rotate or leak, and nothing in this codebase ever has to think about
 * expiry.
 *
 * `options.endpoints` exists for one reason: the test in drive.test.ts points
 * the token endpoint at a stub so the refresh handshake can be exercised for
 * real — a request goes out with a refresh token and a request comes back with
 * a Bearer header — rather than asserting that the right constructor was called.
 * Production calls this with no arguments.
 */
/*
 * Named off the constructor rather than imported. googleapis carries its own
 * nested copy of google-auth-library, so the `OAuth2Client` reachable through a
 * direct import is a DIFFERENT class from the one `google.auth.OAuth2` builds,
 * and TypeScript is right to refuse to unify them. Deriving the types from the
 * factory that is actually used cannot drift.
 */
type OAuth2Options = Extract<ConstructorParameters<typeof google.auth.OAuth2>[0], object>;
type DriveAuthClient = InstanceType<typeof google.auth.OAuth2> | InstanceType<typeof google.auth.JWT>;

export function buildDriveAuth(
  options: { endpoints?: OAuth2Options['endpoints'] } = {},
): DriveAuthClient {
  if (driveAuthMode() === 'service_account') {
    const creds = serviceAccountCredentials();
    return new google.auth.JWT({
      email: creds.client_email,
      key: creds.private_key,
      scopes: DRIVE_SCOPES,
    });
  }

  const { clientId, clientSecret, refreshToken } = oauthCredentials();
  const auth = new google.auth.OAuth2({
    clientId,
    clientSecret,
    ...(options.endpoints ? { endpoints: options.endpoints } : {}),
  });
  auth.setCredentials({ refresh_token: refreshToken });
  return auth;
}

export function getDriveClient(): drive_v3.Drive {
  /*
   * Bounded. gaxios applies a timeout only when one is given and retries three
   * times by default, so an unresponsive Drive turned one call into four
   * open-ended attempts — inside Server Actions whose platform timeout is
   * shorter than that. The caller got a dead request with no response, and
   * because the property row is inserted BEFORE the Drive call, a re-tap created
   * a second property.
   *
   * totalTimeout as well as timeout: ensureEntityFolder makes up to three
   * calls, so the ceiling that matters is the one on the whole operation.
   */
  return google.drive({
    version: 'v3',
    auth: buildDriveAuth(),
    timeout: 10_000,
    retryConfig: { retry: 2, totalTimeout: 20_000 },
  });
}

/**
 * Who the app is signed in as, and how much room is left.
 *
 * The one call that answers "is the vault actually working" — it needs a live
 * token, so it fails exactly when uploads would. A service account answers with
 * no quota limit at all, which is the whole reason for the migration and is
 * reported here rather than left to be discovered by a failed upload.
 */
export async function driveHealth(
  drive: drive_v3.Drive = getDriveClient(),
): Promise<{
  mode: DriveAuthMode;
  emailAddress: string | null;
  limitBytes: number | null;
  usageBytes: number | null;
}> {
  const { data } = await drive.about.get({
    fields: 'user(emailAddress),storageQuota(limit,usage)',
  });

  const limit = data.storageQuota?.limit;
  const usage = data.storageQuota?.usage;

  return {
    mode: driveAuthMode(),
    emailAddress: data.user?.emailAddress ?? null,
    // Absent limit means unlimited on a Workspace account, and zero means a
    // service account with no storage of its own. Both come back as null here;
    // the caller decides what to say about them.
    limitBytes: limit != null ? Number(limit) : null,
    usageBytes: usage != null ? Number(usage) : null,
  };
}

/**
 * Google Drive failures, in words somebody can act on.
 *
 * Two of these matter enough to name. `invalid_grant` means the refresh token is
 * dead — revoked, or minted while the OAuth consent screen was still in Testing,
 * which gives it a seven-day life — and no amount of retrying will change it;
 * somebody has to re-authorize. `storageQuotaExceeded` is the failure this whole
 * migration exists to prevent, and if it appears the app is still signing in as
 * the service account.
 *
 * Everything else stays generic. Drive error text can carry the service-account
 * identity and root folder ids, and means nothing to the person who was trying
 * to upload a scan of an agreement.
 */
export function friendlyDriveError(message: string | null | undefined): string | null {
  if (!message) return null;
  const m = message.toLowerCase();

  if (m.includes('invalid_grant')) {
    return 'Google Drive needs to be reconnected. Ask an administrator to re-authorize it — until then, documents cannot be uploaded.';
  }
  if (m.includes('storagequotaexceeded')) {
    return 'The Google Drive account holding the documents is out of space, or is not able to own files. Ask an administrator to check it.';
  }
  if (m.includes('insufficientfilepermissions') || m.includes('insufficient permissions')) {
    return 'The Google account connected to this app cannot write to the document folder. Ask an administrator to check its access.';
  }
  if (m.includes('notfound') || m.includes('file not found')) {
    return 'That Google Drive folder could not be found. Ask an administrator to check the folder settings.';
  }
  return null;
}

export function rootFolderIdFor(kind: EntityKind): string {
  const id =
    kind === 'property'
      ? process.env.GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID
      : process.env.GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID;

  if (!id) {
    throw new Error(
      `Missing ${
        kind === 'property'
          ? 'GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID'
          : 'GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID'
      }.`,
    );
  }
  return id;
}

/**
 * Folder name for an entity. The short id suffix keeps two properties with the
 * same name apart, and makes the folder findable again without storing anything
 * extra.
 */
export function entityFolderName(name: string, entityId: string): string {
  const clean = name.replace(/[\\/]/g, '-').trim() || 'Unnamed';
  return `${clean} [${entityId.slice(0, 8)}]`;
}

function escapeForQuery(value: string): string {
  return value.replace(/\\/g, '\\\\').replace(/'/g, "\\'");
}

/**
 * Finds or creates the entity's own subfolder under the relevant root folder
 * (subfolder-per-entity, Section 8 / Section 13). Idempotent: if a folder with
 * the expected name already exists it is reused, so retries never duplicate.
 */
export async function ensureEntityFolder(
  kind: EntityKind,
  entityId: string,
  entityName: string,
  drive: drive_v3.Drive = getDriveClient(),
): Promise<string> {
  const parent = rootFolderIdFor(kind);
  const folderName = entityFolderName(entityName, entityId);

  const query =
    `'${parent}' in parents and name = '${escapeForQuery(folderName)}' ` +
    `and mimeType = '${FOLDER_MIME}' and trashed = false`;

  const listFolders = async () =>
    (
      await drive.files.list({
        q: query,
        // Ordering by creation time makes the winner deterministic below.
        fields: 'files(id, name, createdTime)',
        orderBy: 'createdTime',
        pageSize: 10,
        supportsAllDrives: true,
        includeItemsFromAllDrives: true,
      })
    ).data.files ?? [];

  const existing = await listFolders();
  if (existing[0]?.id) return existing[0].id;

  const created = await drive.files.create({
    requestBody: { name: folderName, mimeType: FOLDER_MIME, parents: [parent] },
    fields: 'id',
    supportsAllDrives: true,
  });

  if (!created.data.id) throw new Error('Drive did not return a folder id.');

  // Drive has no unique-name constraint, so two first-uploads for the same entity
  // arriving at once can both miss the lookup above and both create a folder.
  // Re-read and let the oldest win: every caller then converges on the same id,
  // and the loser trashes the folder it just made rather than leaving a duplicate
  // sitting in the vault. Trashing is best-effort — if it fails, the worst case is
  // a stray empty folder, never a lost document.
  const after = await listFolders();
  const winner = after[0]?.id ?? created.data.id;

  if (winner !== created.data.id) {
    try {
      await drive.files.update({
        fileId: created.data.id,
        requestBody: { trashed: true },
        supportsAllDrives: true,
      });
    } catch {
      // Ignore: a duplicate empty folder is cosmetic.
    }
  }

  return winner;
}

/**
 * Best-effort delete, used to undo an upload whose database row could not be
 * written. Never throws: the caller is already on an error path and the real
 * failure is the one worth reporting.
 */
export async function deleteDriveFile(
  fileId: string,
  drive: drive_v3.Drive = getDriveClient(),
): Promise<boolean> {
  try {
    await drive.files.delete({ fileId, supportsAllDrives: true });
    return true;
  } catch {
    return false;
  }
}

export async function uploadFileToFolder(
  folderId: string,
  fileName: string,
  mimeType: string,
  content: Buffer,
  drive: drive_v3.Drive = getDriveClient(),
): Promise<{ id: string; name: string }> {
  const created = await drive.files.create({
    requestBody: { name: fileName, parents: [folderId] },
    media: { mimeType: mimeType || 'application/octet-stream', body: Readable.from(content) },
    fields: 'id, name',
    supportsAllDrives: true,
  });

  if (!created.data.id) throw new Error('Drive did not return a file id.');
  return { id: created.data.id, name: created.data.name ?? fileName };
}

/** "Open in Drive" is a plain link to a stored id — no API call (Section 8). */
export function driveFolderUrl(folderId: string): string {
  return `https://drive.google.com/drive/folders/${folderId}`;
}

export function driveFileUrl(fileId: string): string {
  return `https://drive.google.com/file/d/${fileId}/view`;
}

/**
 * Runs an async task over many items with a small concurrency limit and a pause
 * between batches, so bulk subfolder creation for 700+ properties stays inside
 * Drive's rate limits instead of firing everything at once (Section 8).
 */
export async function pacedMap<T, R>(
  items: T[],
  task: (item: T, index: number) => Promise<R>,
  options: { concurrency?: number; pauseMs?: number; onProgress?: (done: number, total: number) => void } = {},
): Promise<R[]> {
  const concurrency = options.concurrency ?? 3;
  const pauseMs = options.pauseMs ?? 1000;
  const results: R[] = [];

  for (let i = 0; i < items.length; i += concurrency) {
    const batch = items.slice(i, i + concurrency);
    const settled = await Promise.all(batch.map((item, j) => task(item, i + j)));
    results.push(...settled);
    options.onProgress?.(Math.min(i + concurrency, items.length), items.length);
    if (i + concurrency < items.length) {
      await new Promise((resolve) => setTimeout(resolve, pauseMs));
    }
  }

  return results;
}
