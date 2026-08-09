# Rent Collections

Day-to-day rent collections for a 700+ property portfolio. Next.js on Vercel,
Supabase (managed Postgres) as the only backend, Google Drive for documents,
WhatsApp click-to-chat for reminders.

Built to `real_estate_erp_build_spec.md` v1.0. That document is the source of
truth; this README is setup instructions. **`ASSUMPTIONS.md` lists every place a
default was applied or a judgment call made — read it before signing off.**

There is no separate API service. The browser talks to Supabase directly with the
publishable key, and Row-Level Security is the only authorization layer. A small
number of Server Actions and one Route Handler exist solely to hold secrets
server-side.

---

## Quick start — run it locally, with no cloud account

Everything in this app reads from Postgres, so it needs a database to do anything
at all — but it does not need a *hosted* one. `supabase start` runs the whole
stack in Docker on your machine (Postgres, Auth, PostgREST and Studio), applies
the migrations, and loads demo data. The numbered sections after this one are for
the hosted deployment; none of them are needed yet.

Needs Docker running, and the Supabase CLI — `brew install supabase/tap/supabase`
on macOS or Linux, `scoop install supabase` on Windows. If you would rather not
install it, prefix every `supabase` command below with `npx supabase@latest`.

```bash
npm install
supabase start        # prints the local API URL and keys
```

Copy the printed values into `.env.local`:

```bash
NEXT_PUBLIC_SUPABASE_URL=http://127.0.0.1:54321
NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=<the "anon key" it printed>
SUPABASE_SECRET_KEY=<the "service_role key" it printed>
```

Then create the demo staff accounts and start the app:

```bash
npm run seed:local
npm run dev
```

Sign in at http://localhost:3000:

Everyone signs in with email and password. The password for all four is
`localdev123`.

| Email | Role | Sees |
|---|---|---|
| `owner@demo.local` | Priya, owner/admin | Everything, plus Staff |
| `accounts@demo.local` | Sanjay, accountant | Whole portfolio, read-only |
| `nikhil@demo.local` | Nikhil, manager | Andheri Residency only |
| `farah@demo.local` | Farah, manager | BKC and Bhiwandi only |

Sign in as each of them in turn — watching the same portfolio shrink to one
property for Nikhil is the quickest way to see RLS doing its job.

The demo portfolio has four tenants to chase and roughly ₹4.5 lakh outstanding,
arranged to put every state on one screen: badly overdue with no date on file,
part paid and still overdue, an expected date falling today, an expected date
already missed, a tenant fully paid up (correctly absent from the list), and one
carrying a credit from an overpayment.

Two things differ from the hosted setup, both harmless:

- **Google Drive is not configured.** Creating a property or tenant still saves
  and just warns that the folder could not be made; uploads will fail. Everything
  else works. Wire Drive up whenever you like (section 4) — nothing else depends
  on it.
- **pg_cron is not running**, so new rent periods do not appear on their own.
  Generate them by hand in Studio (http://127.0.0.1:54323) whenever you want:

  ```sql
  select public.generate_rent_dues();
  ```

To wipe and start again: `supabase db reset` re-applies the migrations and the
seed, then re-run `npm run seed:local`.

`db reset` empties `auth.users` too, so any browser you were already signed into
is holding a session for an account that no longer exists. The app notices on the
next page load and returns you to the login screen, clearing the dead cookie on
the way — sign in again with the accounts `npm run seed:local` has just
recreated. (Before ASSUMPTIONS 5.16 this bounced between `/` and `/login` until
the browser gave up; if you ever see `ERR_TOO_MANY_REDIRECTS`, that is the shape
of it.)

`supabase/config.toml` and `supabase/seed.sql` are local-development only. The
seed refuses to run against a database that already holds properties or leases,
and `npm run seed:local` refuses to run against anything but localhost.

---

## 1. Prerequisites

- Node.js 20 or newer
- Docker, and the [Supabase CLI](https://supabase.com/docs/guides/cli), to run the
  stack locally (see Quick start above)
- A Supabase account — only when you are ready to deploy
- A Google Cloud project, and a Google account to own the document vault
- A Vercel account, for deployment

```bash
npm install
```

---

## 2. Supabase project setup

### 2.1 Create the project in Mumbai

Create a new project at [supabase.com/dashboard](https://supabase.com/dashboard)
and set **Region** to **South Asia (Mumbai) `ap-south-1`**. This matters — the
region cannot be changed later without recreating the project, and everyone using
this system is in India.

### 2.2 Apply the migrations

Files in `supabase/migrations/` run in filename order:

| File | What it does |
|---|---|
| `20260730000050_settings.sql` | Database timezone `Asia/Kolkata`, so "today" means the Indian date |
| `20260730000100_schema.sql` | Every table in spec Section 5 |
| `20260730000200_rls.sql` | Access helper functions and all RLS policies (Section 4) |
| `20260730000300_functions.sql` | `get_lease_balance`, `get_follow_up_today`, the scheduled job bodies |
| `20260730000400_triggers.sql` | Audit-log triggers, lease column guard, expected-date resolution on payment |
| `20260730000500_cron.sql` | `pg_cron` schedules (no-op with a notice if pg_cron is off) |
| `20260730000600_integrity.sql` | Value constraints the forms enforce, held at the table too |
| `20260730000700_lease_visibility…` | Lease creation fix; property managers may write master data |
| `20260730000800_electricity.sql` | Meter readings, billed as a second kind of rent due |
| `20260730000900_tenant_directory.sql` | The tenant list as one query |
| `20260731000050_due_kind_charge.sql` | Adds `charge` to the `due_kind` enum — alone, on purpose |
| `20260731000100_lease_lifecycle.sql` | Dates, notice, lock-in, renewal status, unit availability |
| `20260731000200_lease_parties.sql` | Occupants, guarantors, co-owners, contacts |
| `20260731000300_deposits.sql` | The deposit ledger, kept out of the rent pool |
| `20260731000400_charges.sql` | Recurring and one-off charges; FIFO settles rent first |
| `20260731000500_lifecycle_views.sql` | `renew_lease`, the unit directory, expiries |
| `20260801000100_rls_performance.sql` | Set-based RLS. The 18.9 s → 0.13 s one |
| `20260801000200_query_shapes.sql` | Correlated subqueries in the list functions, removed |
| `20260801000300_lease_page.sql` | The lease screen as a single call |
| `20260802000100_payload_limits.sql` | Bounds on what those calls send |
| `20260802000200_function_privileges.sql` | Revoke EXECUTE from PUBLIC, grant back a named list |
| `20260803000100_one_active_lease_per_unit.sql` | One live agreement per unit, enforced |
| `20260803000200_balance_one_pass.sql` | The FIFO walk without the quadratic term |
| `20260803000300_function_default_privileges.sql` | New functions arrive closed |
| `20260803000400_property_visibility.sql` | A manager sees the properties they are assigned, and only those |
| `20260803000500_tenant_reach.sql` | A manager may reach a tenant they have just created, before the lease exists |
| `20260803000600_month_sheet_and_bill.sql` | One property's month on one sheet, and a tenant's bill for it |
| `20260803000700_tenant_statement.sql` | A statement across every agreement a tenant holds |
| `20260803000800_one_statement.sql` | That statement as a single call |
| `20260804000100_rent_generation_catchup.sql` | Generation catches up on a missed night instead of skipping the month |
| `20260804000200_deposit_continuity.sql` | A deposit follows the tenancy through a renewal, not the paperwork |
| `20260804000300_documents_update.sql` | An UPDATE policy for documents, with the columns pinned |
| `20260804000400_rls_short_circuit.sql` | A portfolio-wide reader stops building id sets it never needs |
| `20260804000500_integrity.sql` | Constraints, IST dates, and the payment trigger tightened |
| `20260804000600_audit_and_indexes.sql` | Audit coverage on seven more tables; every foreign key indexed |
| `20260804000700_revocation_and_grants.sql` | Revoked access dies at the next statement, not at token expiry |
| `20260805000100_no_lock_in_reminder.sql` | A lock-in ending is not something anybody has to act on |
| `20260805000200_generation_guard_service_role.sql` | The service key may run generation by hand — the "Raise it now" fix |
| `20260808000100_hot_paths.sql` | The nightly job, the payment lock, and the lease page, made cheaper |
| `20260808000200_polish.sql` | The nightly job survives a repeated date; duplicate payments refused |

> This table is generated from `supabase/migrations/`, and it had drifted badly
> once: it stopped at `20260803000300` while fourteen later files existed, so
> anybody following section 2.2 literally would have deployed a database missing
> every fix from 3 August onwards. **`supabase db push` is the path that cannot
> go stale — prefer it, and treat the table as a reading aid rather than a
> checklist.** If you do apply files by hand, apply everything in
> `supabase/migrations/`, in filename order, and check the count against the
> directory rather than against this page.

With the CLI:

```bash
supabase link --project-ref <your-project-ref>
supabase db push
```

Or paste each file into **SQL Editor** in the dashboard, in the order above.

The timezone change takes effect on new connections. Restart the project
(**Settings → General → Restart project**) after the first run.

### 2.2b Changing the schema once there is real data in it

**`supabase db reset` is a local-development command. Never point it at the
hosted project.** It drops the database and rebuilds it from the migrations and
`seed.sql`; every property, tenant, lease and payment goes with it, and so does
`auth.users`. That is exactly what you want on your own machine and never what you
want in production.

The production path is `supabase db push`. It reads
`supabase_migrations.schema_migrations` in the target database, works out which
files that database has not seen, and applies only those. Migrations already
applied are skipped. Your data is not touched, because a migration is a
description of a schema change, not a rebuild.

So the workflow is: write a NEW migration file with the next timestamp, test it
locally with `supabase db reset` (safe there — the local data is disposable), then
`supabase db push` against the hosted project. Never edit a migration that has
already been pushed; the database has recorded it as applied and will not run it
again, so your edit reaches your machine and nobody else's. Correct it with
another migration on top.

Verified rather than assumed. A database was built with every migration up to 2
August, loaded with two properties, two tenants, two leases, 39 rent dues, 19
payments, a deposit and a guarantor, and then the three 3 August migrations were
applied on top of it:

```
before: leases=2 dues=39 payments=19 deposits=1 outstanding=44400.00 held=64000.00
after:  leases=2 dues=39 payments=19 deposits=1 outstanding=44400.00 held=64000.00
```

Every count and every rupee figure identical, and the new constraint live on the
existing rows.

**One migration can refuse, and it is the one that should.**
`20260803000100_one_active_lease_per_unit.sql` will not create its constraint on a
database that already breaks it, because choosing which of two live agreements is
the real one is not a decision the database should make for you. Run this first:

```sql
select u.label, p.name as property, count(*) as active_agreements
from public.leases l
join public.units u on u.id = l.unit_id
join public.properties p on p.id = u.property_id
where l.status = 'active'
group by u.label, p.name
having count(*) > 1;
```

No rows means the migration applies cleanly. If it returns anything, end the
agreements that are no longer live first. Should you push without checking, the
migration names the units and stops:

```
ERROR:  Cannot enforce one active agreement per unit: Flat 101 (2 active
agreements) already has more than one. End the agreements that are no longer
live, then re-run this migration.
```

That was tested too, on a database deliberately holding two live agreements for
one flat: the migration refused, the whole file rolled back, the index was not
created, and every row was exactly as it had been. A refused migration leaves
nothing half-applied — provided each file runs in a transaction, which `db push`
does and which is worth wrapping by hand (`begin; … commit;`) if you are pasting
into the SQL editor instead.

### 2.3 Enable pg_cron

**Database → Extensions → pg_cron → Enable**, then re-run
`20260730000500_cron.sql`. It installs two jobs:

| Job | UTC | IST | Purpose |
|---|---|---|---|
| `expected-dates-resolve-daily` | 19:00 | 00:30 | Logs kept/missed outcomes for elapsed expected payment dates (optional, Section 7.4) |
| `rent-dues-daily` | 19:30 | 01:00 | Creates each active lease's rent period on its due day (required, Section 6) |

Resolution runs *before* generation on purpose: if the next month's rent were
created first, a tenant who had actually cleared their balance by the expected
date would be recorded as having missed it.

Without pg_cron the app still works — the follow-up list is computed live — but
rent periods have to be created by hand:

```sql
select public.generate_rent_dues();
```

Check the jobs are installed:

```sql
select jobname, schedule, active from cron.job;
select * from cron.job_run_details order by start_time desc limit 10;
```

### 2.4 Create the first Owner/Admin

RLS only lets an existing `owner_admin` create profiles, so the first one is
seeded by hand. Create the auth user in **Authentication → Users → Add user**
(email + password, "Auto Confirm User" on), copy its UUID, then in the SQL editor:

```sql
insert into public.profiles (id, role, name, email)
values ('<uuid-from-the-dashboard>', 'owner_admin', 'Your Name', 'you@example.com');
```

From then on everything is done in the app, under **Staff**.

---

## 3. Environment variables

Copy `.env.example` to `.env.local` and fill it in. Set the same variables in
Vercel (**Project Settings → Environment Variables**).

| Variable | Where | Notes |
|---|---|---|
| `NEXT_PUBLIC_SUPABASE_URL` | client + server | Safe to expose |
| `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | client + server | Safe to expose. RLS is what protects data — this key alone must never grant more than RLS allows |
| `SUPABASE_SECRET_KEY` | server only | Bypasses RLS. Used only for creating/banning staff accounts and writing back a lazily created Drive folder id. Never commit |
| `GOOGLE_OAUTH_CLIENT_ID` | server only | Drive OAuth client id (README §4) |
| `GOOGLE_OAUTH_CLIENT_SECRET` | server only | Drive OAuth client secret |
| `GOOGLE_OAUTH_REFRESH_TOKEN` | server only | Drive refresh token — opens the vault owner's whole Drive |
| `GOOGLE_DRIVE_AUTH_MODE` | server only | optional; `oauth` or `service_account`. Unset = whichever is configured |
| `GOOGLE_SERVICE_ACCOUNT_KEY` | server only | legacy, rollback only. Drive service account JSON, raw or base64 |
| `GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID` | server only | Parent folder for property documents |
| `GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID` | server only | Parent folder for tenant documents |

Both Supabase keys are under **Project Settings → API**.

---

## 4. Google Drive document vault

The app signs in to Drive as a **real Google user**, not as a service account.

That is not a style choice. A service account has no storage quota of its own
and cannot own files, and in Drive the *creator* owns the file — ownership is
not inherited from the parent folder. So a service account uploading into a
folder in somebody's personal My Drive is creating files owned by an identity
with zero quota, which ends in `403 storageQuotaExceeded` at a moment Google
chooses. There are three possible arrangements and only two of them work:

| | Works? | Needs |
|---|---|---|
| Service account → Shared Drive | yes | Google Workspace (a paid work/school account) |
| **OAuth user → My Drive** | **yes** | nothing — a free Gmail account is fine |
| Service account → My Drive | **no** | — |

Nobody on the staff ever sees a Google consent screen. One person authorizes
once, and the resulting refresh token is a server-side secret the app uses on
everyone's behalf, exactly as the service-account key was.

### 4.1 Google Cloud setup

Google replaced the old "OAuth consent screen" page with **Google Auth
Platform**, so the navigation below will not match older guides — including
Google's own, in places. If you land on a page saying *"Google Auth Platform not
configured yet"*, that is the right page and the **Get started** button is the
first step.

**Before you begin: check which Google account you are signed in as.** If you
have more than one, the console URL will carry `?authuser=1` or similar. It is
easy to create the project under one account and then consent as another, and
the result is a vault owned by the wrong person with no obvious sign anything is
wrong. Sign out of the others, or do this in a fresh incognito window signed in
only as the account that should own the documents.

1. In the [Google Cloud console](https://console.cloud.google.com/), select or
   create a project, and enable **APIs & Services → Library → Google Drive API**.

2. **Google Auth Platform → Get started.** A short wizard:

   - **App information** — App name is what the consent screen will say. Use
     the business name; Google rejects anything containing "Google", "YouTube"
     or another of its product names. User support email is a dropdown of the
     addresses you own — pick your own.
   - **Audience** — **External**. Internal only exists for a Google Workspace
     organization, so on a personal Gmail it will be unavailable anyway.
   - **Contact information** — an email address for Google's notices about the
     project. Your own is fine.
   - **Finish** — agree and create.

3. **Google Auth Platform → Data access → Add or remove scopes.** Add
   `https://www.googleapis.com/auth/drive` — it is in the *restricted* group, so
   you may need to filter or page down to it, or paste it into the manual box at
   the bottom. **Update**, then **Save**.

4. **Google Auth Platform → Audience → Publish app.** Confirm that the
   publishing status then reads **In production**.

   This is the step that gets skipped, and skipping it is not obvious for a
   week. In Google's own words about Testing mode: *"Authorizations by a test
   user will expire seven days from the time of consent. If your OAuth client
   requests an offline access type and receives a refresh token, that token will
   also expire."* A token minted while the app was in Testing keeps that
   seven-day life however the setting is changed afterwards — so publish first,
   authorize second. Uploads would otherwise break every seventh day with an
   error nobody connects to OAuth.

   Once published there is no Test users list to fill in, and no need for one.

5. **Google Auth Platform → Clients → Create client → Desktop app.** Name it
   anything. Copy the client ID and client secret — `npm run drive:authorize`
   asks for both.

Google may show a **Verification Center** prompt after publishing, because
`auth/drive` is a restricted scope. Ignore it. Verification is only required
past 100 consenting users, and exactly one account will ever consent here —
your staff sign in to the ERP through Supabase, not through Google. At consent
time you will see "Google hasn't verified this app"; click **Advanced → Go to …
(unsafe)**. That is expected, and it is a one-time screen.

The narrower `drive.file` scope would avoid the restricted-scope conversation
entirely but cannot be used: it only grants access to files the app itself
created, and both root folders were made by hand in the Drive UI, so the app
would not be able to see them or find the entity subfolders inside them.

### 4.2 Authorize, once

On a machine with a browser, signed in as the account that should own the vault:

```bash
npm run drive:authorize
```

It opens the consent screen, captures the redirect on a loopback port, and
prints the three values to set. It refuses to start until you confirm the
consent screen is published, checks the token works before telling you it does,
and reports which Google account you actually consented as and how much Drive
space that account has.

Choose the account deliberately. It will **own every document in the vault**, its
Drive quota caps the vault (15 GB on a free account), and if it is deleted or its
access revoked, uploads stop for everybody. Use an account that represents the
business and whose credentials the owner controls — not an individual employee's
personal Gmail.

### 4.3 Environment

Set these three, server-side only, in `.env.local` and in Vercel for Production,
Preview and Development:

```
GOOGLE_OAUTH_CLIENT_ID
GOOGLE_OAUTH_CLIENT_SECRET
GOOGLE_OAUTH_REFRESH_TOKEN
```

Then point the app at the two root folders:

```
GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID
GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID
```

The ids are visible in each folder's URL —
`https://drive.google.com/drive/folders/`**`THIS_PART`** — but it is easier, and
less error-prone, to let the script read them:

```bash
npm run drive:folders              # list what is in the Drive already
npm run drive:folders -- --create  # find or create the pair, print the two lines
```

**Look at the listing before creating anything.** If this portfolio already has
a vault — folders from an earlier service-account setup, or under a different
Google account — those are the folders to use, and creating a second empty pair
would strand every document already uploaded. The listing shows each folder's
owner for that reason. `--create` is idempotent: a folder with the same name is
reused, never duplicated.

The authorized account must own both folders, or at least have Editor access.

`GOOGLE_DRIVE_AUTH_MODE` is optional. Left unset, the app uses whichever
credential is configured — OAuth when the refresh token is present, the old
service account otherwise — so deploying before the Google setup is finished
cannot break uploads. Set it to `oauth` or `service_account` to force one, which
makes a rollback during cutover an environment-variable change rather than a
redeploy.

### 4.4 Check it

```bash
npm run drive:check
```

Reports which identity the app is signing in as, that account's storage, and
whether both root folders are reachable and writable. Exits non-zero if
anything is wrong. Run it **before** cutting over as well, while the service
account is still configured: if the quota comes back absent or zero, uploads
are already failing and the vault may hold less than the `documents` table
claims.

### 4.5 Migrating off the service account

Reads keep working with no database migration. The OAuth user owns (or can
reach) the root folders, items inside a folder are visible to anyone with access
to it, and every stored `drive_file_id` stays valid.

New uploads are owned by the OAuth user. **Old files stay owned by the service
account** — so do not delete the service account after cutting over. Deleting it
destroys every file it owns, which is every document uploaded before the switch.
Leave it in place and simply remove its key from the environment.

Ownership transfer is not a route out of this: a service account cannot hand
over ownership cleanly, and consumer-account transfers require the recipient to
accept file by file. Copying every file as the OAuth user and rewriting
`documents.drive_file_id` would work, but it is a real migration with a real
failure mode and should be planned on its own if it is ever needed.

Each property and tenant gets its own subfolder under the relevant root, created
automatically when the record is created. For an existing portfolio, backfill the
folders in a paced batch:

```bash
node --env-file=.env.local scripts/backfill-drive-folders.mjs --dry-run
node --env-file=.env.local scripts/backfill-drive-folders.mjs
```

It runs 3 at a time with a pause between batches and backs off on Drive's rate
limits. It is safe to re-run — records that already have a folder are skipped.

**Accepted trade-off (spec Section 8):** both root folders sit under one
identity rather than being permissioned per property. A property manager's
document access is therefore scoped by what the app shows them, not by native
Drive permissions — anyone with separate direct access to the parent folders could
browse across properties. This was a deliberate product decision. Do not "fix" it
by adding per-property Drive ACLs (Section 11).

---

## 5. Authentication

Email and password, for every role — owner/admin, accountant and property manager
alike. There is no phone or OTP sign-in, which means no SMS provider to configure
and no TRAI DLT registration to complete before go-live. This is a deliberate
departure from build spec Section 9; see `ASSUMPTIONS.md` 6.9.

Nothing needs configuring for this to work: email/password is on by default in a
new Supabase project. Two settings need care before go-live, and the order of the
words matters:

1. **Authentication → Sign In / Providers → Email: leave the provider ENABLED.**
   Turning the email provider off disables sign-in for everyone — the error is
   `Email logins are disabled`. Keep **Confirm email** on for the hosted project;
   accounts created from the Staff screen are pre-confirmed by the admin API, so
   confirmation only ever applies to self-registration. MFA can be enabled here
   too if the owner wants it.
2. **Authentication → Sign In / Providers → "Allow new users to sign up": OFF.**
   This is the project-level setting, separate from the provider, and it is the
   right one for blocking self-registration: "If this config is disabled, only
   existing users can sign in." Accounts are only ever created by the Owner/Admin
   from the Staff screen.

Do not confuse the two. Disabling the *provider* to stop people registering locks
out every existing user as well — the app itself never calls `signUp`, so the
project-level toggle is all you need.

Accounts are created in-app under **Staff**: enter a name, role, email and a
starting password, and pass those details to the person. They can change the
password later from the Supabase dashboard, or you can reset it there for them.
A mobile number is an optional field on a staff record — contact information for
the office, never used to sign in.

Password resets are handled in the Supabase dashboard rather than in the app. With
a handful of staff that is a two-minute job for the owner, and it keeps a
self-service password-reset flow (and the email delivery it needs) out of scope.

## 6. Day-to-day commands

See **Quick start** at the top for first-time local setup.

```bash
npm run dev             # http://localhost:3000
npm run build           # production build
npm run lint
npm run test:sql        # FIFO + RLS suites (Docker; works in PowerShell)
npm run test:sql:bash   # same suites on Linux/macOS without Docker
npm run seed:local      # demo staff accounts (localhost only)
npm run backfill:drive  # create missing Drive folders, paced
supabase start          # local Postgres + Auth + Studio
supabase db reset       # LOCAL ONLY: wipe, re-apply migrations, re-run seed.sql
supabase status         # local URLs and keys again
supabase db push        # apply unapplied migrations to the linked hosted project
```

`supabase db push` never runs `seed.sql`, so the demo data cannot reach the hosted
project that way.

The two are not variants of each other. `db reset` destroys the database and
rebuilds it; `db push` applies the migration files the target has not seen and
leaves the data alone. Production only ever gets `db push` — see 2.2b.

---

## 7. Tests

### FIFO allocation and access control

```bash
npm run test:sql
```

Works in PowerShell, cmd, bash and zsh — the only requirement is Docker and a
running `supabase start`. It creates a throwaway `erp_sql_tests` database inside
the Supabase Postgres container, applies the migrations into it, runs all six
suites (655 assertions), and drops it again. Your development data is never touched, and
the assertions get a known-empty database to count against. It also runs against
the real cluster's `anon` / `authenticated` / `service_role` roles, which is what
makes the RLS suite meaningful.

Two other ways to run the same files:

```bash
npm run test:sql -- --url <postgres-url>   # a prepared database, e.g. in CI
npm run test:sql:bash                      # Linux/macOS, builds its own cluster, no Docker
```

`--url` expects the migrations already applied and no application data in that
database, since the RLS suite asserts exact row counts. Either way it exits
non-zero on the first failing assertion.

`supabase/tests/01_fifo_allocation_test.sql` covers the cases the spec asks for —
a single unpaid period, a partially paid period, one payment spanning several
outstanding periods, and an overpayment producing a credit — plus credit
auto-netting, escalation not rewriting history, due-day clamping, job
idempotency, follow-up list inclusion and ordering, expected-date resolution, and
audit-log triggers.

Its last case is worth knowing about. `get_lease_balance` walks periods one at a
time; `get_follow_up_today` derives the same figures set-based so the home screen
stays fast across 700+ properties. That is the only place the same rule is
expressed twice, so CASE 11 generates 40 leases of deliberately messy data —
skipped months, zero-amount periods, overpayments, payments predating the first
due date, expected dates in the past, today and the future — and asserts that the
two implementations agree on every total, on the oldest unpaid due date, and on
which leases belong on the list, checked against Section 7.3's rule rebuilt
independently on top of the FIFO function.

`supabase/tests/02_rls_test.sql` exercises the policies **role by role against the
database, not through the UI** (spec Section 10). It switches to the
`authenticated` role and sets the JWT `sub` claim the way PostgREST does, then
asserts what each of owner_admin, accountant, two separate property managers, a
revoked manager, a signed-in user with no profile, and `anon` can and cannot do.

`supabase/tests/03_manager_scope_test.sql` covers what a property manager may do
inside their own properties and outside them, and carries the regression test for
a defect worth knowing about: creating a lease used to fail for *every* role
because the SELECT policy could not be satisfied by a row that did not exist yet
(see ASSUMPTIONS 5.12). Every insert in that file deliberately uses `RETURNING` —
without it the assertions would pass against the broken policy and prove nothing.

`supabase/tests/04_electricity_test.sql` covers meter readings and the charge they
raise: that the amount is derived and cannot be overridden, that rent settles
before electricity inside a month, that correcting or deleting a reading moves the
tenant's balance with it, and that a tenant who owes only electricity still
appears on the follow-up list. It re-runs the two-implementation cross-check over
leases carrying both kinds of due.

`supabase/tests/05_lifecycle_test.sql` covers the lease lifecycle: rent generation
bounded by the term, recurring and one-off charges, the deposit ledger, renewal
history, unit status and the expiring list. Its most important assertions are
about what does *not* happen — rent that is not raised outside the term, arrears
that do not follow a lease into its renewal, and a deposit that is not eaten by
rent.

Do not run `00_local_shim.sql` against a hosted Supabase project — it exists only
to stand in for what Supabase already provides.

### Speed, at portfolio scale

```bash
npm run bench
```

Builds a throwaway database with 700 properties, 1,000 leases, 34,000 rent
periods and 22,000 payments, times every screen's query as both an owner and a
property manager, and drops it again. The tests prove the app is *correct* on a
handful of rows; this proves it is still *usable* on a real portfolio, which is a
different question and was once answered badly — the home screen took nineteen
seconds before the RLS rewrite in `20260801000100`. Expected numbers are written
at the top of `supabase/bench/scale.sql`; if any of them creeps into hundreds of
milliseconds, a policy or a query has gone back to being evaluated per row.

---

## 8. Deploy to Vercel

1. Push the repository to GitHub.
2. **Add New → Project** in Vercel and import it. The framework is detected
   automatically; no build settings need changing.
3. Add all six environment variables from Section 3.
4. Deploy.
5. In Supabase, add the deployment URL under
   **Authentication → URL Configuration → Site URL** and **Redirect URLs**.

Uploads go through a serverless Route Handler, whose request body is capped just
above 4.5 MB. The app refuses files over 4 MB with a clear message rather than
failing opaquely.

---

## 9. How the pieces fit

```
Browser (Next.js, publishable key)
  │
  ├── reads/writes tables directly ────────► Supabase Postgres + RLS
  ├── supabase.rpc('get_follow_up_today') ─► live follow-up list
  ├── supabase.rpc('get_lease_balance') ───► FIFO allocation
  │
  ├── Server Action: create property/tenant ─► Drive folder (OAuth user)
  ├── Server Action: staff accounts ─────────► Supabase Auth admin (secret key)
  └── Route Handler: document upload ────────► Drive files.create,
                                                then a documents row as the user

pg_cron ─► generate_rent_dues, resolve_expected_payment_dates
```

Where things live:

| Path | What |
|---|---|
| `src/app/(app)/page.tsx` | "Follow up today" — home screen |
| `src/app/(app)/leases/[id]/log-payment/page.tsx` | Payment logging with the inline expected-date question |
| `src/app/(app)/leases/[id]/page.tsx` | Lease record, balance breakdown, owner tools |
| `src/app/(app)/users/page.tsx` | Staff accounts and property assignments |
| `src/app/api/documents/upload/route.ts` | Drive upload |
| `src/lib/whatsapp.ts` | The two reminder templates and the `wa.me` link builder |
| `src/lib/drive.ts` | Drive credentials, folder creation, paced bulk helper |
| `supabase/migrations/` | Schema, RLS, functions, triggers, cron |
| `supabase/tests/` | SQL test suites |

---

## 10. Troubleshooting

**`npm run build` fails with `spawn EPERM` (Windows).** Not a source problem — the
build is clean on Linux and macOS. Something on the machine is blocking Next.js
from spawning its build workers. In rough order of likelihood:

1. **The repository is inside a OneDrive-synced folder.** `C:\Users\<you>\Documents`
   is redirected to OneDrive on most managed Windows installs, and its file locking
   breaks Node builds. Move the repo somewhere plain such as `C:\dev\real-estate-erp`
   and rerun. This is the single most common cause.
2. **Antivirus or endpoint protection** is intercepting the spawn. Add an exclusion
   for the repository folder and for `node.exe`.
3. **A stale `.next` directory** left locked by a previous run. Delete it and retry.
4. **Corporate policy blocking script execution.** `node -e "require('child_process').spawnSync('node',['-v'])"`
   failing too would confirm it is not Next.js-specific.

`npm run dev` usually still works while `build` does not, so this does not block
development — but it does need fixing before the first Vercel deploy is trusted,
since it means the production build has never been verified locally.

**`npm run lint` reports hundreds of errors in `supabase/.temp`.** Fixed: those
generated Supabase CLI files are now excluded in `eslint.config.mjs`. If you still
see it, your checkout predates that change.

**`Email logins are disabled` when signing in.** The Auth container reads its
configuration only at boot, so a `config.toml` change needs `supabase stop` then
`supabase start` — `supabase db reset` is not enough. See also section 5: do not
disable the email *provider* to stop self-registration.

**`permission denied for table profiles` from anything using the secret key**
(`npm run seed:local`, staff creation). The `service_role` grants live in
`20260730000200_rls.sql`; run `supabase db reset` so that migration is applied.

---

## 11. Things to check before go-live

- [ ] Confirm the two WhatsApp reminder templates with the client
      (`src/lib/whatsapp.ts` — edit the two functions, nothing else).
- [ ] Turn **"Allow new users to sign up"** off — the project-level setting, NOT
      the email provider (see section 5). Then confirm every staff member has
      their email and starting password.
- [ ] Read `ASSUMPTIONS.md` and confirm or change each applied default.
- [ ] Load the portfolio, then backfill Drive folders.
- [ ] Enter existing arrears via **Add an earlier rent period** on each lease
      (owner tools) so opening balances are right — see `ASSUMPTIONS.md` item 6.
- [ ] Re-run `./scripts/run-sql-tests.sh` against staging.
- [ ] Sit with an actual property manager and watch them use it on their own
      phone (spec Section 12, step 11). Treat any hesitation as a signal to cut a
      field, not to add an explanation.
