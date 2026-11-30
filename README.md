# Real Estate ERP

A property operations app for managing units, tenants, leases, and collections. Monetary amounts use Indian rupees (INR), and business dates use `Asia/Kolkata` (IST).

## Features

- Manage properties, units, tenant contacts, lease terms, renewals, and expiries.
- Track monthly rent as received or outstanding. Rent reminders don't store an amount and aren't part of the payment ledger.
- Bill electricity from meter readings and add recurring or one-off charges. Record payments against those bills with FIFO allocation and carry forward credit. Track deposits separately.
- Review overdue items, expected payment dates, monthly billing sheets, and tenant statements. Open prefilled WhatsApp reminders for staff to send manually.
- Store property and tenant documents in an optional Google Drive vault.

## Local setup

Use Node.js 22, npm, a running Docker daemon, and the [Supabase CLI](https://supabase.com/docs/guides/cli). No cloud account is needed.

```bash
npm ci
supabase start
cp .env.example .env.local
```

On first start, Supabase applies the migrations and loads the demo records. In `.env.local`, set these values from `supabase status`:

| Variable | Local value |
| --- | --- |
| `NEXT_PUBLIC_SUPABASE_URL` | Project/API URL, normally `http://127.0.0.1:54321` |
| `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | Publishable key (legacy output: `anon` key) |
| `SUPABASE_SECRET_KEY` | Secret key (legacy output: `service_role` key) |

Leave Drive settings blank unless testing document uploads. Keep `.env.local` private: `SUPABASE_SECRET_KEY` bypasses row-level security (RLS).

```bash
npm run seed:local
npm run dev
```

Sign in at <http://localhost:3000> with the local-only password `localdev123`:

| Demo email | Role and access |
| --- | --- |
| `owner@demo.local` | `owner_admin`: portfolio-wide access and staff administration |
| `accounts@demo.local` | `accountant`: portfolio-wide, read-only access |
| `nikhil@demo.local`, `farah@demo.local` | `property_manager`: operational access to assigned properties; tenant contacts are shared, but leases, balances, and documents are scoped |

To rebuild the disposable local database, run `supabase db reset` and then `npm run seed:local`. The reset removes local data and Auth users, so sign in again after reseeding. If `pg_cron` isn't running locally, use the Studio SQL editor at <http://127.0.0.1:54323> to generate rent periods with `select public.generate_rent_dues();`.

## Architecture

Next.js App Router serves the UI. Supabase provides email/password authentication, Postgres, and database RPCs. The browser uses a publishable key and the signed-in user's session; Postgres RLS enforces role and property access. Privileged operations such as staff provisioning and Drive uploads run server-side. There is no separate API service.

| Path | Contents |
| --- | --- |
| [`src/app/`](src/app/) | Pages, server actions, and document upload route |
| [`src/lib/`](src/lib/) | Supabase clients, formatting, and integrations |
| [`supabase/migrations/`](supabase/migrations/) | Schema, access policies, database functions, and schedules |
| [`supabase/tests/`](supabase/tests/) | SQL tests for billing, lease workflows, and access control |

## Optional Google Drive vault

Core workflows run without Drive; document uploads require it. For a new vault, enable the Drive API in Google Cloud, create a Desktop OAuth client, and configure the `https://www.googleapis.com/auth/drive` scope. For a lasting refresh token, publish an external OAuth app before authorizing; tokens issued in Testing can expire after seven days.

1. Run `npm run drive:authorize` and consent as the account that will own new uploads. Save the printed `GOOGLE_OAUTH_CLIENT_ID`, `GOOGLE_OAUTH_CLIENT_SECRET`, and `GOOGLE_OAUTH_REFRESH_TOKEN` in `.env.local` or the host's server environment.
2. Run `npm run drive:folders` to find existing folders. Reuse the existing vault when present; for a new vault, run `npm run drive:folders -- --create`. Set `GOOGLE_DRIVE_PROPERTIES_ROOT_FOLDER_ID` and `GOOGLE_DRIVE_TENANTS_ROOT_FOLDER_ID`. The authorized account needs write access to both.
3. Run `npm run drive:check`. For existing records without folders, review `npm run backfill:drive -- --dry-run` before running `npm run backfill:drive` against the intended database.

Keep all Drive credentials server-side. App-level document scoping doesn't restrict users who have direct access to the Drive roots. Service accounts can't upload to personal My Drive; use OAuth there. If switching from a service account, verify access to existing files before retiring its key, and don't delete the account while it still owns files.

## Checks and production build

```bash
npm run lint
npm run typecheck
npm test
npm run test:sql
npm run build
npm start
```

`npm test` runs Vitest. `npm run test:sql` uses Docker and a running local Supabase stack to create and drop a separate test database. To use `npm run test:sql -- --url <postgres-url>` instead, supply a disposable, migrated database with Supabase roles and no application data. Never run SQL test fixtures or the local Supabase shim against production. `npm start` serves the production build with the configured environment.

## Deploy to Vercel

1. Create a hosted Supabase project, enable `pg_cron`, and apply the migrations. With Supabase CLI v3, use:

   ```bash
   supabase login
   supabase link --project-ref <project-ref>
   supabase db push --remote --dry-run
   supabase db push --remote
   ```

2. Keep the Supabase email provider enabled, disable public sign-ups, and set the Site URL and approved redirect URLs. Create the first confirmed Auth user in the dashboard, then use its UUID in the SQL editor:

   ```sql
   insert into public.profiles (id, role, name, email)
   values ('<auth-user-uuid>', 'owner_admin', 'Administrator', 'admin@example.com');
   ```

   Use the same email as the Auth user. Create subsequent accounts in **Staff**.
3. Import the repository as a Next.js project in Vercel. Set the three Supabase variables from [`.env.example`](.env.example) for each deployment environment. Set Drive variables only if uploads are enabled. Deploy after checks pass. Changes to `NEXT_PUBLIC_SUPABASE_URL` or `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` require a rebuild and redeploy because Next.js embeds them at build time.
4. On a fresh database connection, run `show timezone;` and verify `Asia/Kolkata`. Check `select jobname, schedule, active from cron.job;` for active `expected-dates-resolve-daily` (00:30 IST) and `rent-dues-daily` (01:00 IST) jobs, then verify successful runs in `cron.job_run_details`. If the cron migration ran before `pg_cron` was enabled, it was recorded as applied without installing the jobs. After enabling the extension, run only `20260730000500_cron.sql` as `postgres` to install them.

### Migration safeguards

- **Never reset a hosted database.** Back up and test against staging before pushing to production. Confirm the target and pending migration list. Don't include demo seed data in hosted pushes.
- **Keep migration history consistent.** Use the CLI for ordered migrations and add a new file for corrections instead of editing an applied migration. Manual SQL execution doesn't update CLI history, and some migrations aren't safe to replay. Keep `20260731000050_due_kind_charge.sql` in its own transaction so the new enum value is committed before later files use it.
- **Resolve duplicate active leases before enforcing one active lease per unit.** `20260803000100_one_active_lease_per_unit.sql` refuses to apply if a unit already has multiple active leases.
- **Export and reconcile legacy rent amounts before upgrading.** `20260822000800_retire_rent_amounts.sql` preserves monthly tracking as reminders but deletes priced rent dues and drops `leases.rent_amount` without archiving those amounts. It refuses to run if existing payments covered rent, because removing those dues would reallocate money to bills or credit. Don't bypass that guard. Coordinate the migration with deployment of the compatible app.
