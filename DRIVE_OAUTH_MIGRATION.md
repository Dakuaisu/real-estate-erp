# Google Drive: migrating from Service Account to OAuth User

**Project:** real-estate-erp
**Date:** 2 August 2026
**Status:** Plan — no code has been changed
**Reference implementation:** `fenrir` Odoo module (`models/fenrir_drive.py`, `scripts/authorize_drive.py`)

---

## 1. Executive summary

We are changing how the app authenticates to Google Drive: from a **service account** to an **OAuth user** (a real Google account that grants us a long-lived refresh token).

**Why:** service accounts cannot own files in Google Drive. Per Google's own API documentation:

> "Service accounts don't have storage quota and can't own any files."

Our current setup has the service account create files inside a folder in a personal **My Drive**. In Drive, the *creator* owns a file — there is no ownership inheritance from the parent folder — so every document we upload is owned by an entity with zero storage quota. This fails with `403 storageQuotaExceeded`. It may be working today on a legacy quota allocation Google is withdrawing, but it will stop, without warning, at a date we do not control.

**What we're moving to:** uploads performed as a real Google user. Files are owned by that person and consume their Drive quota. This works on a free `@gmail.com` account, which is what we have. It is the default mode in the `fenrir` reference implementation and is one of the two configurations Google supports.

**Effort:** small. All credential construction lives in **one function**. Every folder/upload/delete helper and all five call sites are untouched. The real work is Google Cloud configuration and a one-time authorization, not code.

**Key risk to manage:** the OAuth consent screen must be published to **Production**. Left in "Testing", Google issues refresh tokens that expire in **7 days**, and document uploads would break weekly.

---

## 2. Why we are changing

### 2.1 The three possible configurations

| Configuration | Supported? | Requires |
|---|---|---|
| Service account → **Shared Drive** | Yes | Google Workspace (paid, work/school account) |
| **OAuth user** → My Drive | Yes | Nothing — free Gmail is fine |
| Service account → **My Drive** | **No** | — this is what we have today |

Our `.env.example` documents the current arrangement explicitly:

> "The two existing Drive folders, shared with the service account's email as Editor."

That is a personal My Drive folder shared to a service account — the unsupported third row. Shared Drives, which would make row one viable, are **only available on work or school accounts**, so that path is closed to us without buying Google Workspace and moving to a custom domain.

### 2.2 Corroboration from the reference implementation

`fenrir` reached the same conclusion independently. Its auth selector is literally labelled:

- `oauth` — *"OAuth User (works on personal / free Gmail)"* ← **default**
- `service_account` — *"Service Account (Shared Drives only)"*

and `fenrir_drive.py::upload_task` carries a dedicated `storageQuotaExceeded` handler whose message tells the operator that service accounts have no storage of their own and the parent folder must live in a Shared Drive.

### 2.3 What this does *not* fix

This change is about **storage ownership**, not access control. The limitation documented in `src/lib/drive.ts:10-15` — that both root folders sit under one identity rather than being permissioned per property, so document access is scoped by what the app shows rather than by native Drive ACLs — is **unchanged**. It was a deliberate product decision and remains one. Anyone with direct access to the root folders can still browse across properties.

---

## 3. How OAuth user authentication works

Three artefacts, obtained once:

| Artefact | Where it comes from | Lifetime |
|---|---|---|
| **Client ID** | GCP Console → Credentials → OAuth client | Permanent |
| **Client secret** | Same | Permanent |
| **Refresh token** | One-time browser consent by the vault-owning Google account | Effectively permanent (see §8) |

At runtime the app builds a credential from those three values with **no access token**. The Google client library detects this and transparently exchanges the refresh token for a short-lived access token on first use, then re-refreshes as needed. Fenrir does exactly this in `_oauth_credentials` — note `token=None`:

```python
# fenrir/models/fenrir_drive.py — REFERENCE ONLY, this is the Python original
return Credentials(
    token=None,
    refresh_token=refresh_token,
    token_uri="https://oauth2.googleapis.com/token",
    client_id=client_id,
    client_secret=client_secret,
    scopes=["https://www.googleapis.com/auth/drive"],
)
```

The Node equivalent in `googleapis` is an `OAuth2` client with `setCredentials({ refresh_token })`. Same semantics, same auto-refresh.

**Nothing about this flow involves the end user.** Our staff never see a Google consent screen. One person authorizes once, and the resulting token is a server-side secret the app uses on everyone's behalf — structurally identical to how the service account key is used today.

---

## 4. Blast radius — what changes and what does not

This is the important section. The change is contained because `getDriveClient()` is the single point where credentials are constructed.

### 4.1 Changes

| File | Change |
|---|---|
| `src/lib/drive.ts:23-44` | `serviceAccountCredentials()` — replaced by reading three OAuth env vars instead of parsing a JSON key |
| `src/lib/drive.ts:46-54` | `getDriveClient()` — build an `OAuth2` client and set the refresh token, instead of `new google.auth.JWT(...)` |
| `scripts/backfill-drive-folders.mjs:51-60` | Builds its own client independently of `drive.ts`; needs the same swap |
| `src/lib/errors.ts` | Map `invalid_grant` to a legible message (see §8.2) |
| `.env.example` | Replace the Drive credential block |
| `README.md` §4 | Rewrite "Google Drive service account" setup instructions |

### 4.2 Explicitly unchanged

Every one of these takes a `drive_v3.Drive` client as a parameter and does not care how it was authenticated. `google.drive({ version: 'v3', auth })` accepts either credential type identically.

- `rootFolderIdFor()` — `drive.ts:56`
- `entityFolderName()` — `drive.ts:79`
- `escapeForQuery()` — `drive.ts:84`
- `ensureEntityFolder()` — `drive.ts:93`, including its duplicate-folder convergence logic
- `deleteDriveFile()` — `drive.ts:159`
- `uploadFileToFolder()` — `drive.ts:171`
- `driveFolderUrl()` / `driveFileUrl()` — `drive.ts:190-196`
- `pacedMap()` — `drive.ts:203`

And all five call sites:

- `src/app/api/documents/upload/route.ts:91, 95, 115`
- `src/app/(app)/properties/actions.ts:69`
- `src/app/(app)/tenants/actions.ts:43`

The three helpers take `drive: drive_v3.Drive = getDriveClient()` as a **default parameter**, so swapping the factory propagates automatically with no signature changes.

### 4.3 Recommended: keep both modes for one release

Mirror Fenrir's `auth_method` selector with an env var — `GOOGLE_DRIVE_AUTH_MODE` of `oauth` (default) or `service_account`. This makes rollback a Vercel environment-variable change rather than a redeploy, which matters during cutover. Remove the service-account branch in the release after we're confident.

---

## 5. Part 1 — Google Cloud Console setup

Same GCP project as today; the Drive API is already enabled.

1. **APIs & Services → OAuth consent screen**
   - User type: **External** (required — we are not a Workspace org)
   - App name, support email, developer contact: fill in
   - **Scopes:** add `https://www.googleapis.com/auth/drive` (see §5.1 on why the narrower scope won't work)
   - **Test users:** add the Google account that will own the vault
2. **PUBLISH THE APP.** On the consent screen, change publishing status from *Testing* to **In production**. This is the single most important step — see §8.1. You will get an "unverified app" warning at consent time; that is expected and acceptable (see §5.2).
3. **APIs & Services → Credentials → Create credentials → OAuth client ID**
   - Application type: **Desktop app** if using the Fenrir-style local script, **or** **Web application** with `https://developers.google.com/oauthplayground` as an authorized redirect URI if using the Playground method
   - Download the JSON. You need `client_id` and `client_secret` from it.

### 5.1 Why we must use the full `drive` scope

The narrower `drive.file` scope is *not* classed as restricted and would avoid the verification conversation entirely — but it only grants access to files **the app itself created**. Our design is incompatible with it:

- `rootFolderIdFor()` returns folder IDs for two folders **created manually in the Drive UI**. Under `drive.file` those folders are invisible to the app.
- `ensureEntityFolder()` finds existing entity subfolders with a `'<parent>' in parents` query. Under `drive.file` that query cannot see folders the app didn't create.

Adopting `drive.file` would mean the app creating and owning its own root folders and abandoning manual folder management. That is a larger redesign; out of scope here. Fenrir also uses full `drive`.

### 5.2 Why we do not need Google verification

`auth/drive` is a **restricted** scope, and restricted scopes normally trigger a CASA security assessment. Google exempts our case explicitly:

> "if you are the only user of your app or if your app is used by only a few users"

Only **one** Google account will ever complete this consent flow — the account that owns the document vault. Our staff authenticate to the ERP through Supabase, not through Google. An unverified app published to production shows a "Google hasn't verified this app" interstitial (click *Advanced → Go to …*) and is capped at 100 consenting users. We will have one.

---

## 6. Part 2 — One-time authorization

Two options. Both produce the same refresh token.

**Option A — Fenrir's approach (a local one-shot script).** Fenrir's `scripts/authorize_drive.py` uses a Desktop-app client, opens the browser, runs a throwaway localhost server to capture the callback, and prints the three values. A Node equivalent would live at `scripts/authorize-drive.mjs` and follow our existing script conventions. Repeatable and self-documenting; worth having in the repo for when the token is eventually revoked.

**Option B — OAuth 2.0 Playground (no script).** At `developers.google.com/oauthplayground`, open settings, tick *Use your own OAuth credentials*, paste client ID and secret, authorize `https://www.googleapis.com/auth/drive`, then exchange the authorization code for tokens. Requires a Web-application client with the Playground redirect URI registered. Faster for a one-off.

### 6.1 The critical parameters

The authorization request **must** include both:

- `access_type=offline` — without it, no refresh token is issued at all
- `prompt=consent` — without it, Google returns a refresh token only on the *very first* consent for that client; every subsequent authorization returns an access token and nothing else

Fenrir handles the failure explicitly and we should copy the behaviour: if the response has no refresh token, fail loudly with instructions to revoke at `https://myaccount.google.com/permissions` and re-run. This is the single most common way people lose an hour on this.

### 6.2 Which Google account to use

**Not a personal account belonging to an individual employee.** Use an account that represents the business and whose credentials the owner controls, because:

- It will own every document in the vault
- Its Drive quota caps the vault (15 GB free; Google One raises it)
- If it is deleted or its access revoked, uploads stop for everyone

If the two root folders are currently owned by someone's personal account, this is the moment to decide whether that is the right long-term home.

---

## 7. Part 3 — Environment variables

**Remove (after the dual-mode period):**
```
GOOGLE_SERVICE_ACCOUNT_KEY
```

**Add:**
```
GOOGLE_OAUTH_CLIENT_ID
GOOGLE_OAUTH_CLIENT_SECRET
GOOGLE_OAUTH_REFRESH_TOKEN
GOOGLE_DRIVE_AUTH_MODE          # optional: oauth | service_account
```

**Unchanged:**
```
GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID
GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID
```

All server-side. **No `NEXT_PUBLIC_` prefix on any of them.** The refresh token is as sensitive as the service-account key was — it grants full Drive access to the owning account. `.gitignore` already covers `.env*`; Fenrir's `.gitignore` additionally excludes `client_secrets.json` and `token.json`, which we should copy since the downloaded OAuth client JSON will land in the working directory during setup.

Set all three in Vercel for Production, Preview and Development. Note that a Preview deployment sharing the same token writes into the same live vault — consider a separate folder pair for non-production if that matters.

---

## 8. Part 4 — Token lifetime and failure modes

### 8.1 The 7-day trap

Google's OAuth documentation:

> "A Google Cloud Platform project with an OAuth consent screen configured for an external user type and a publishing status of 'Testing' is issued a refresh token expiring in 7 days, unless the only OAuth scopes requested are a subset of name, email address, and user profile"

**Publishing to Production removes this.** If we skip that step, document uploads will fail every seventh day with an error nobody will connect to OAuth. Verify the consent screen reads "In production" before generating the token that goes to Vercel — a token minted while the app was in Testing carries the 7-day expiry regardless of what you do afterwards.

### 8.2 What can still invalidate the token

Google documents eight causes. Filtered to what can actually reach us:

**Applies:**
- Someone revokes access at `myaccount.google.com/permissions`
- *"The refresh token has not been used for six months"* — irrelevant in production, but it will quietly kill an idle Preview deployment
- *"100 refresh tokens per Google Account per OAuth 2.0 client ID"* — the oldest is silently invalidated past that. Only reachable by re-running authorization obsessively

**Does not apply:**
- Password changes only invalidate tokens *"if the refresh token contains Gmail scopes"*. We request `auth/drive` only, so the owner can change their Google password freely
- Time-based access expiry, `admin_policy_enforced`, and GCP session-length limits are Workspace-admin features; we are on personal Gmail

### 8.3 Required error handling

When the token does die, Google returns **`invalid_grant`**. Today that would reach the user through `friendlyDbError`'s raw passthrough (`src/lib/errors.ts:52`) as unintelligible text, mid-upload. Map it to something actionable — *"Google Drive needs to be reconnected. Ask an administrator to re-authorize."* — and log the real error server-side. This is the same class of issue as MED-14 in the audit.

Worth adding alongside: a Drive health indicator on the admin screen, in the same spirit as the rent-generation notice, so a dead token is visible before a manager discovers it while trying to upload an agreement.

---

## 9. Part 5 — Existing documents (do not skip this)

This is the part a naive migration gets wrong.

**Current ownership:**

| Object | Created by | Owned by |
|---|---|---|
| The two root folders | A human, in the Drive UI | That human |
| Entity subfolders (`ensureEntityFolder`) | Service account | **Service account** |
| Uploaded document files | Service account | **Service account** |

**After the switch:**

- **Reads keep working.** The OAuth user owns the root folders, and items placed inside a folder are visible to anyone with access to it. Existing `driveFileUrl()` / `driveFolderUrl()` links continue to resolve, and `documents.drive_file_id` values stay valid. **No database migration is required.**
- **New uploads** are owned by the OAuth user and consume their quota.
- **Old files stay owned by the service account.** This is the catch.

**Consequences and the decision to make:**

1. **Do not delete the service account** after cutover. Deleting it destroys every file it owns — i.e. every document uploaded before the switch. Leave it in place with its key rotated out of the environment.
2. Optionally, migrate ownership properly. Ownership *transfer* is not usable here: service accounts cannot hold ownership to hand over cleanly, and consumer-account transfers require the recipient to accept per file. The practical route is a one-off script that, authenticated **as the OAuth user**, copies each file (`files.copy`), writes the new ID back to `documents.drive_file_id`, and trashes the original. That is a real migration with a real failure mode and should be planned separately if we want it.

**Recommendation:** cut over first, leave existing files where they are, keep the service account alive. Revisit ownership migration only if we later need to decommission the service account entirely.

**Also verify before cutover:** run a quota check against the current service account (`drive.about.get` with `fields: 'user(emailAddress),storageQuota'`). If `storageQuota.limit` is absent or `0`, uploads are *already* failing and there may be less historical data in the vault than the `documents` table claims. That is worth knowing before we assume anything about the existing corpus.

---

## 10. Part 6 — Cutover plan

1. Run the service-account quota check; record the result.
2. Complete GCP setup (§5), **including publishing to Production**.
3. Obtain the refresh token (§6) using the business-owned Google account.
4. Confirm that account has at least Editor access to both root folders. If it *owns* them, nothing to do.
5. Implement the code changes (§4) behind `GOOGLE_DRIVE_AUTH_MODE`, defaulting to `oauth`.
6. Test locally against the real vault (§11).
7. Set the three variables in Vercel; deploy.
8. Smoke-test in production: upload one document against a property and one against a tenant.
9. Verify in the Drive UI that the new files show the OAuth user as owner, not the service account.
10. Leave `GOOGLE_SERVICE_ACCOUNT_KEY` set for one release as the rollback path.
11. Update `README.md` §4 and `.env.example`.

---

## 11. Testing and verification checklist

Nothing here requires new test infrastructure; these are manual checks plus one script.

- [ ] `drive.about.get` as the **OAuth user** returns the expected `user.emailAddress` and a non-zero `storageQuota.limit`
- [ ] Creating a **property** creates its Drive subfolder (`properties/actions.ts:69`)
- [ ] Creating a **tenant** creates its Drive subfolder (`tenants/actions.ts:43`)
- [ ] Uploading a document succeeds and the file appears in the correct entity subfolder
- [ ] The uploaded file's **owner** in the Drive UI is the OAuth user
- [ ] `deleteDriveFile` still works — force a `documents` insert failure and confirm the orphan is removed
- [ ] An existing pre-migration document still opens via its stored `drive_file_id`
- [ ] `npm run backfill:drive` runs against the new credentials
- [ ] Deliberately corrupt `GOOGLE_OAUTH_REFRESH_TOKEN` and confirm the user sees the mapped `invalid_grant` message, not raw Google text
- [ ] `npx tsc --noEmit`, `npm run lint`, `npm run build` all clean
- [ ] Confirm the consent screen still reads **"In production"** after setup

---

## 12. Risks and open decisions

| Risk | Severity | Mitigation |
|---|---|---|
| Consent screen left in Testing → uploads break weekly | **High** | Explicit checklist item; verify after token generation |
| Vault tied to one Google account | Medium | Use a business-owned account, not an individual's; document who holds the credentials |
| Storage capped by that account's quota (15 GB free) | Medium | Monitor usage; Google One if needed. ID scans are small, but plan for growth |
| Deleting the service account destroys pre-migration files | Medium | Documented in §9; do not delete |
| Refresh token is a high-value secret | Medium | Server-only env var; rotate if leaked by revoking at `myaccount.google.com/permissions` |
| Preview deployments write into the live vault | Low | Optionally use separate root folders for non-production |

**Open decisions for you:**

1. **Which Google account owns the vault?** Ideally a business account whose credentials the owner controls, not an employee's personal Gmail.
2. **Migrate existing file ownership, or leave it?** Recommendation: leave it, keep the service account alive.
3. **Keep the dual-mode toggle, or hard-swap?** Recommendation: dual mode for one release.
4. **Separate Drive folders for Preview/Development?** Recommendation: yes if anyone tests uploads against Preview.

---

## 13. Worth adopting from Fenrir while we're here

Two patterns in the reference implementation address problems already logged against our code:

1. **Resumable chunked upload.** `fenrir_drive.py::_upload_bytes` uses `MediaIoBaseUpload(..., resumable=True, chunksize=10MB)`. Our `uploadFileToFolder` streams a `Buffer` held entirely in memory, and `route.ts` buffers the whole request body before checking size. Resumable upload removes the memory ceiling. Related to MED-18 in the audit.
2. **Idempotent folder resolution by name.** Fenrir looks folders up by name before creating, then *trashes* same-named duplicates. Our `ensureEntityFolder` already has convergence logic, but Fenrir additionally cleans up ghost folders left by an upload that failed after folder creation — the orphan-folder case flagged in the audit as MED-13's second half.

Neither is required for this migration. Both are cheap to fold in while the file is open.

---

## 14. Sources

- [Resolve errors — Google Drive API](https://developers.google.com/workspace/drive/api/guides/handle-errors) — "Service accounts don't have storage quota and can't own any files."
- [Using OAuth 2.0 to Access Google APIs](https://developers.google.com/identity/protocols/oauth2) — 7-day Testing expiry; refresh-token invalidation causes
- [Restricted scope verification](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification) — personal-use exemption
- [Transfer file ownership — Google Drive API](https://developers.google.com/workspace/drive/api/guides/transfer-file) — why ownership transfer is not a migration route
- [Create a shared drive](https://support.google.com/a/users/answer/9310249) — Shared Drives are work/school accounts only
- `fenrir` module: `models/fenrir_drive.py`, `models/fenrir_drive_config.py`, `scripts/authorize_drive.py`
