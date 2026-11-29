# Rent Collections — project handoff

Everything a fresh conversation needs to pick this project up cold: what it is,
what may not be changed, every design choice that was made and why, and the
approaches that were tried and failed so they are not tried again.

**State of this checkout (29 November 2026):** `main` at `ad1af1c`, plus the
existing staged work and unstaged ERP review fixes. 67 migration files: 47 in
`HEAD`, 15 added in the index, and 5 new working-tree migrations. See §12 for
local checks. The header of `20260822000400` records that `20260822000200`
and `20260822000300` reached production. The hosted migration state, including
the irreversible `20260822000800` retirement, was not checked in this run.

---

## 1. What the system is

A rent-collection ERP for an Indian residential/commercial portfolio of roughly
700 properties. Office staff record who owes what, log payments as they arrive,
record electricity meter readings, hold documents, and chase tenants over
WhatsApp. There is no tenant-facing side.

Three roles:

- **Owner/Admin** — everything, everywhere.
- **Property manager** — full control of the properties assigned to them, and
  nothing outside those. Cannot create properties or delete anything.
- **Accountant** — read-only, portfolio-wide financial visibility.

---

## 2. Hard boundaries — do not cross these

These are not preferences. They come from the build spec and were held for the
whole build.

**Use the build spec and the recorded owner decisions.** `ASSUMPTIONS.md`
documents where later decisions supersede the original design, including
building electricity rates and unpriced rent reminders.

**Section 11 out-of-scope is a hard boundary.** Not built, deliberately: no
invoices, invoice numbers or invoice PDFs; no WhatsApp Business API, BSP,
message sending, delivery tracking or webhooks; no standalone promise-to-pay
feature under any name; no maintenance/vendor/work-order management; no MIS
dashboards, occupancy or P&L reporting beyond the follow-up list and the
per-lease drill-down; no tenant-facing login or portal; no accounting, GST/TDS,
general ledger or bank reconciliation; no native mobile app; no multi-entity
support; **no pre-due-date or due-date reminder cycles**; no separate backend
service; no per-property Drive permission enforcement.

**The words "invoice", "PTP" and "promise to pay" appear nowhere in user-facing
text.** The question is always "When will they pay the rest of ₹X?" and the
stored field is an *expected payment date*. Verified by grep across the repo.

**RLS is the only authorization layer.** There is no application-level
permission check to fall back on. Every capability decision lives in a Postgres
policy or trigger. If a policy is wrong, the app is wrong — there is no second
gate. This is the single most important thing to understand before changing
anything.

**Secrets that must never be committed or exposed to the browser:**
`SUPABASE_SECRET_KEY` (bypasses RLS entirely, server-only) and
`GOOGLE_OAUTH_REFRESH_TOKEN` (as sensitive as the old service-account key — it
opens the whole of that Google account's Drive). Neither ever gets a
`NEXT_PUBLIC_` prefix.

**Seed data phone numbers stay in the `+9199900xxxxx` reserved test range**, so
a stray tap on "Call" or "Message on WhatsApp" during a demo cannot reach a real
person. `seed.sql` is local-development only and aborts if the database already
holds properties or leases. `seed-local-users.mjs` refuses to run against
anything that is not localhost, because it publishes a demo password.

---

## 3. Stack

Next.js 15.5.22 App Router with route group `(app)`, Server Actions, Route
Handlers and middleware. React 19.1. TypeScript strict. Tailwind CSS v4 using
`@theme` tokens. TanStack Query v5 on the client. Supabase (managed Postgres,
PostgREST, `@supabase/ssr`). `googleapis` for Drive. `write-excel-file` for the
month-sheet export. Vitest 4.1.10 with `TZ = 'Asia/Kolkata'` pinned in
`vitest.config.mts`. SQL suites run with `psql` against a real Postgres.

Deployed on Vercel. Region for Supabase is Mumbai (`ap-south-1`).

---

## 4. Authorization design

**Everything is RLS.** Policies live in `20260730000200_rls.sql` and are amended
by later migrations. The app's UI-level checks (`useCanLogPayments()`,
`useCanManagePortfolio()` in `AppShell.tsx`) exist only to hide controls the
user would be refused anyway — they are cosmetic, never load-bearing.

**Column scope is enforced by triggers, not policies.** RLS has no column
granularity, and Postgres column privileges are per *database* role — every app
user shares `authenticated` — so "a manager may edit rent but not re-point the
lease at a different unit" cannot be a policy. It is
`enforce_lease_update_column_scope()`, a `BEFORE INSERT OR UPDATE` trigger.

**Why re-pointing a lease is forbidden at all:** moving a lease to another unit
or another person is not an edit. Every payment, rent due and meter reading
attached to it moves too, silently rewriting the history of two other records.
Ending the lease and creating a new one leaves both stories intact. `id` and
`created_at` are locked for the same reason.

**`tenants.created_by` is an access grant, not metadata.** `can_access_tenant()`
resolves a manager's access through the tenant's leases, so a tenant created
*before* their lease exists would be invisible to the manager who just created
them — and the `INSERT ... RETURNING` the app issues would fail outright.
`created_by` defaults to `auth.uid()` in the database rather than being set by
the application, so the value is right however the row arrives, and the INSERT
policy requires it to match the caller.

**Who may write what** (all recorded in ASSUMPTIONS §2):

- Accountant is read-only. *If the accountant is actually the person entering
  bank receipts in this office, this is wrong and must change before go-live* —
  add `'accountant'` to `payments_insert` and to `useCanLogPayments()`.
- Manager may add units, tenants, leases and edit lease terms including rent,
  within assigned properties only. Creating **properties** is Owner/Admin only.
  Deleting **anything** is Owner/Admin only.
- Manager may write a `rent_dues` row of kind `charge` but **not** of kind
  `rent` — fabricating rent is not charging for something, it is rewriting the
  tenancy.
- Payments cannot be corrected or deleted by a manager. A manager who types
  ₹5,000 instead of ₹50,000 rings the office. (A same-day self-correction window
  is the natural relaxation if this proves too slow.)
- Deposits, charges and lease parties follow the payment rule. Correcting a
  figure is an update, which both roles can do; deleting anything that takes
  money off a balance stays with the owner.
- Meter readings: recording and correcting follow the payment rule; deleting is
  Owner/Admin only, because deleting removes the charge from the balance.
- The audit log is Owner/Admin read-only and has no client insert policy at all.
- Profiles: you can always read your own; Owner/Admin and accountant read all
  (the accountant needs actor names beside payments); a manager sees only
  themselves and cannot enumerate other staff.

**"Revoke access" bans the auth user and deletes their property assignments; it
does not delete the account.** The profile row is kept deliberately so the audit
log keeps a real actor name against past actions. Restoring access unbans but
does **not** restore assignments — those are re-granted explicitly.

**Renewal lineage is writable only by `renew_lease`**, which announces itself
with a transaction-local setting (`app.lease_renewal`). The alternative — infer a
legitimate renewal from the shape of the row — is unsound, because every
structural property of a genuine renewal is reachable by a manager willing to
end an agreement first. Note the setting must be applied *before* the old-lease
UPDATE, or renewals refuse themselves.

---

## 5. The money model

**Rent is a month and a receipt tick, not an amount.** `rent_periods` records
which months are due and which have been marked received. The reminder, tenant
statement, and directory show rent status separately from the bill balance.
The owner and assigned manager can tick; only the owner can undo. Staff use
the database-stamped tick for rent and **Log payment** for electricity and
charges.

**The monetary ledger settles electricity and charges FIFO.** `payments` are
recorded against the lease, and `get_lease_balance` applies the pool to amount-
bearing ledger lines in due-date order. Existing credit is for future bills on
the same lease, not rent. The form refuses amounts above the last checked bill
balance. For the unresolved effect of old rent receipts on the pool, see §13.

**Electricity rates default from the property.** Changing a building rate
updates active leases on its old rate. Leases with overrides or no sub-metering
are left alone, as are the rates snapshotted on all prior meter readings.

**FIFO and the expected payment date are scoped per lease**, not pooled across a
tenant holding several leases. The tenant page shows each lease with its own
balance and its own expected date.

**Nothing prorates, anywhere.** Whether a mid-month renewal or mid-month start
should be prorated, and whether the final partly-occupied month of a lease ended
before its due day is owed, are **open owner decisions** (ASSUMPTIONS 5.23) —
not defaults to be quietly applied.

**A due date may never fall before the tenancy it belongs to.** Applied to rent,
electricity and charges. Clamped, not skipped — skipping gives away days the
tenant did occupy. This is not proration and does not open that question.

**"Today" is the Indian calendar day everywhere, from an explicit expression
rather than the session timezone.** Seven functions defaulted to `current_date`,
which is UTC on Supabase, so between midnight and 05:30 IST the read paths were
a day behind the write paths. `20260730000050` sets the database timezone and is
the intended mitigation, but it swallows `insufficient_privilege` and only
reaches new connections — so the explicit expression is the real fix.

**Rent generation raises reminders and recurring charge lines** for an active agreement, **and** one
that is `ended` only when `renewal_status = 'renewed'` and its `end_date` is
within the last twelve months. That second clause exists solely for the
early-renewal gap: `renew_lease` marks the outgoing agreement ended the moment
the renewal is recorded while correctly keeping its agreed end date, so the
months between are covered by an agreement `status` already calls finished. The
twelve-month look-back exists so a missed nightly run can still be healed.
Each month is raised at most once across a renewal chain. The existing billing
anchor and the first raised month of a successor set the bounds.

`rent_generation_health` carries the **identical** predicate. If one changes the
other must change with it, or the owner's banner reports months generation
refuses to raise.

**`generate_rent_dues` is one plpgsql function and therefore one transaction.**
Any unique-violation inside it rolls back the *entire* nightly pass for *every*
property. This is why the charge path was made smaller rather than smarter — see
§9.

---

## 6. Lease lifecycle

- Leases have a `start_date` (added 31 July, superseding the spec's field list,
  which had none).
- "Mark as ended" writes `end_date = today`. "Reopen this lease" must **clear**
  `end_date` — a stale end date silently stops all further billing with no
  warning, because generation and health both filter on it. The confirmation
  tells staff to re-enter the agreed date in **Edit lease → Term → Ends on**
  for a fixed term. **Renewed** is read-only in the edit form.
- `renew_lease` copies active charge rules onto the new agreement. It carries a
  charge whose `end_month` was bounded *by the agreement*, and does **not**
  restart one that finished under its own terms while the tenancy continued (a
  fit-out recovery billed Jan–Jun on a lease running to December). A charge whose
  end month is genuinely in the future keeps it.
- `renew_lease` currently accepts any `p_start_date`. A mistyped year silently
  rewrites the old term's `end_date` below billed history. **Known, unfixed** —
  wants a sanity bound with a mapped message.

---

## 7. Documents and Google Drive

The app signs in as a **real Google user via OAuth**, not as a service account.
A service account has no storage quota of its own and cannot own files, and in
Drive the creator owns the file — so uploading into a personal My Drive folder
as a service account ends in `403 storageQuotaExceeded`.

`GOOGLE_DRIVE_AUTH_MODE` can force `oauth` or `service_account`, which makes a
rollback during cutover an environment-variable change rather than a redeploy.
The service-account key is kept only for that rollback path.

Subfolder per property and per tenant, not one flat folder. Folder ids are
created lazily and written back with the admin client.

Drive failures surface to the user as a **code**, never as free text —
`src/lib/drive-warning.ts` maps `'link' | 'reconnect' | 'later'` to wording and
returns null for anything unrecognised. This exists because an earlier version
put `?drive_warning=<free text>` straight into a trusted banner, which is
spoofable.

---

## 8. Reminders over WhatsApp

**There is no message sending.** Section 11 forbids the Business API. The app
opens a pre-filled WhatsApp conversation and a human presses send. The app
therefore cannot know a message was *sent*, only that WhatsApp was *opened* —
and the interface says so.

**Four routes, chosen in Settings**, and only two keep the tab count under
control:

```
web-new-tab    a new tab each time. The default; fine for one or two.
web-same-tab   this tab goes to WhatsApp; Back returns. Exactly one tab.
copy           copies the message, opens nothing. Zero tabs, ever.
app            the desktop app. No tab, but needs Windows 10 or a Mac.
```

**The setting is per-browser (local storage), not per-account.** The right
answer depends on what is installed on the machine in front of the user, staff
share logins in practice, and a Windows 7 laptop and a new Mac need different
answers. An account-level setting would be wrong for somebody every time.

Reminders always skip `wa.me` — it is a redirect page with a "Continue to Chat"
interstitial, not a deep link. They go to `web.whatsapp.com/send?phone=&text=`
directly. On a phone they deep-link to the installed app regardless of the
setting.

**`Chase all N`** queues everybody on the follow-up list and steps through them
one at a time. **Nothing is written to the database** — the queue is lease ids
and a position in that tab's `sessionStorage`, gone when the tab closes. A
stored record of who was reminded and when is the beginning of the reminder
cycles Section 11 rules out. The position advances only once WhatsApp actually
opened, because advancing on a blocked popup skips somebody who was never
messaged — the one failure in this flow that costs money rather than time.

**The two message templates need client sign-off.** They are `overdueMessage`
and `expectedDateMessage` in `src/lib/whatsapp.ts`. Edit those and nothing else.

---

## 9. Landmines — approaches that were tried and failed

This section is the most valuable thing in this document. Every item below was
implemented, tested, and reverted.

**Tab reuse is impossible, three ways.** A page cannot list, search or attach to
a tab it did not open — no browser exposes such an API, because a page that
could see your other tabs could see where you bank. Only an extension can, via
`chrome.tabs`. The one handle a page gets is on a window it opened itself, and
that is severed the moment the destination sends `Cross-Origin-Opener-Policy`.
Measured in Chromium: no COOP → `tabs=1`; `COOP: same-origin` → `tabs=3`.
WhatsApp Web behaves as the second row. Tried and severed: a named
`window.open` target; a held window handle; detecting the desktop app by
watching for a focus change (undetectable in both directions).

**The recurring-charge duplicate cannot be fixed by a constraint.** Three
attempts, each worse than the defect:

1. A partial unique index on `(lease_id, period_start, label)` turned re-adding
   a charge into a hard duplicate-key error — breaking the *only* correction
   path the charges panel offers, since there is no edit control and correcting
   an amount *is* remove-and-re-add.
2. `ON CONFLICT ... DO UPDATE` fixed that, but the nightly path runs the same
   statement, so amending any rule re-priced months tenants had already paid,
   putting settled tenants back into arrears.
3. Adopting the orphan by matching on label could not tell an orphan from a
   **one-off charge** — the schema stores both as `kind='charge'` with a
   free-text label and no `lease_charge_id`. In production shapes this either
   aborted the whole nightly pass (stopping rent for every property) or silently
   re-priced a ₹25,000 one-off down to a ₹2,000 recurring amount.

The root cause is that `rent_dues` does not record *why* a line has no rule.
Fixing it properly means an origin column plus a backfill. Until then the
accepted behaviour is: two lines, both visible, nothing lost, nothing silently
changed. Workaround is to deactivate the rule and add the corrected one from the
following month.

**"Any ended agreement whose term still runs" is the wrong generation
predicate.** It was tried. It billed tenants who had moved out, billed
agreements terminated for cause, and billed both tenancies on a unit re-let
mid-month — ₹113,000 on one unit for one month. Ending, terminating and
re-letting all leave `renewal_status` alone, which is what makes it the right
discriminator.

**Orphaned charge lines already in the database are left alone.** A line whose
rule was deleted is still money owed and a tenant may already have paid against
it; deleting it would silently re-point that payment at another period through
FIFO.

**A read that failed must never be drawn as a result.** Three screens turned a
failed query into an empty array. The dangerous one was staff property
assignments — a manager whose assignments failed to load looks like a manager
with no properties, and the obvious repair is to assign some, but
`set_property_assignments` replaces the whole set, so acting on that screen turns
a momentary read error into permanent data loss. Revocation was worse:
`getRevokedUserIds()` returned `string[]`, so "nobody is revoked" and "the Auth
API did not answer" were the same value.

### Postgres and plpgsql behaviours that caused real bugs here

- **`SELECT INTO` that matches no row assigns NULL** rather than leaving the
  variable alone. This nulled a `due_date` and produced a not-null violation.
- **`greatest()` and `least()` ignore NULLs**, which is why the due-date clamp
  needs no null filter at all.
- **plpgsql resolves `%rowtype` field access and enum casts at first execution,
  not at definition.** A function referencing a non-existent column, or casting
  to a non-existent enum value, installs cleanly and fails at runtime. (A guessed
  `'pending'::renewal_status` shipped this way; the real values are
  `not_started`, `in_discussion`, `renewed`, `not_renewing`, `terminated`.)
- **Supabase issues its own schema-scoped `ALTER DEFAULT PRIVILEGES ... GRANT
  ALL ON FUNCTIONS TO anon, authenticated, service_role`**, which the local shim
  does not create. Revoking the built-in PUBLIC default does not touch it — so a
  revocation that passes locally can fail to revoke on hosted Supabase.
- **`request_is_end_user()` returns FALSE for service_role**
  (`role is not null and role <> 'service_role'`), so it cannot distinguish a
  database job from the service key. `request_role_name() is null` can — a
  genuine job (pg_cron, seed, migration runner) has no request role at all.
- **`auth.uid()` is always null for service_role**, so any guard that waves
  through a null uid also waves through the service key. Both lines have to
  move, not just the predicate.
- **A migration that adds a CHECK constraint without `NOT VALID` aborts the
  deploy** on ordinary existing data, taking every later migration in the run
  with it.

### Other traps recorded

- **`auth.email.enable_signup` is not a registration toggle** — it is the email
  *provider* switch. Setting it false disables email authentication altogether
  and every sign-in fails with `Email logins are disabled`. The correct key for
  "no self-registration" is the project-level `auth.enable_signup`. This build
  walked into it once and locked itself out.
- **TanStack Query v5 invalidation matches downward by prefix.**
- **`errorReference()` is a deterministic 4-hex fingerprint** and will collide at
  scale; `friendlyDbError` is **not idempotent**.
- **`normaliseIndianPhone` must reject `+9876543210`**, which otherwise passes as
  country code +98 (Iran).
- **`oneYearLess` must overflow, never clamp** — the naive version loses a day
  from 29 Feb, and the first fix broke 1 March in a leap year.
- **Open-redirect guards must re-test the returned value**, not the input.

---

## 10. Browser support and Windows 7

Staff laptops on Windows 7 cap at **Chrome 109**; Tailwind v4 states a minimum
of **Chrome 111**. That gap was checked against the compiled output rather than
assumed, and the app is usable on 109: every `color-mix()` rule Tailwind emits is
wrapped in `@supports`, so 109 skips those blocks (three utilities lose their
colour — all cosmetic), and the post-109 JS APIs in the build appear only inside
Next's `nomodule` polyfill bundle, which 109 never loads.

**The real Windows 7 constraint is WhatsApp, not the app.** There is no WhatsApp
desktop client for Windows 7 — it needs Windows 10+. Those machines can only use
WhatsApp Web, which is why the reminder route defaults to it and the desktop app
is a setting rather than the default. Choosing the desktop app on a machine
without it makes the button appear to do nothing, because an unregistered URL
scheme is ignored silently — so the setting says so in its hint.

Worth stating rather than discovering later: Chrome 109 has had no security
updates since January 2023, and this app holds tenant names, phone numbers and
identity documents — so on those machines the browser, not the app, is the
weakest link. No automated test covers Chrome 109; if the Tailwind major version
ever moves, this analysis needs redoing.

---

## 11. Interface and wording rules

- No "invoice", "PTP" or "promise to pay" anywhere. See §2.
- Login is email and password, one form, no tabs. **Phone + OTP was removed at
  the owner's request** — this is the one place the implementation knowingly
  contradicts the spec (spec §9). It also deleted the longest-lead launch item:
  TRAI DLT registration of entity, sender id and templates. Nothing in the schema
  or RLS depends on how a person authenticated, because authorization keys off
  `profiles.role`.
- Password resets are done from the Supabase dashboard, not in the app.
- A "Past expected dates" list appears on the lease detail page. This is the one
  place that brushes against Section 11's reporting boundary — it shows only the
  dates and whether each was met, for that one lease. No aggregates, no
  statistics, no cross-tenant view.
- A search box appears on the property and tenant lists only above six records.
- System font stack, no web font — nothing to download on a slow connection and
  no build-time dependency that could fail a deploy.
- The follow-up list has an explicit Refresh button as well as recomputing on
  load, because field staff leave a tab open all morning.

---

## 12. Testing and verification discipline

Local checks on this tree: `npm run typecheck`, `npm run lint`, `npm test`
(206 Vitest tests in 14 files) and an offline `npm run build` with placeholder
configuration passed. `npm run test:sql -- --url …` passed 835 assertions
across 8 suites after all 67 migrations on disposable Postgres 17. The local
shim supplies the auth schema, `auth.uid()` and the three request roles;
the RLS tests switch into those roles rather than running as the database owner.

The rule that emerged over this build, after repeatedly shipping fixes that were
correct but too wide:

> Use synthetic fixtures and check the intended outcome and an allowed control.
> For security changes, verify the problem by reading the code and test the
> corrected behavior only.

Several "fixes" in this project's history were verified against a harness that
was itself broken (a wrong column name aborted the setup transaction, making
every subsequent "refused" result a meaningless artifact). Check the harness
before believing the result.

`vitest.config.mts` pins `TZ = 'Asia/Kolkata'`. A UTC runner would go green on
exactly the date bugs the suite exists to catch. Do not "simplify" this.

---

## 13. Current state

The 29 November continuation uses the checked-out tree, not a released commit.
The Git index already contains 15 new migration files and the CI workflow;
the review's five later migrations and related fixes remain unstaged. CI's SQL
job is configured to apply all migrations in filename order and run all eight
suites against fresh Postgres. §12 records the local equivalent.

**Deferred with reasons:**

- **A13 proper fix** — replace the 1000-option native `<select>` on `leases/new`
  with a filterable combobox. A patch handles the preset-unit case.
- **A12** — five high-severity advisories reachable only through a Next 16
  upgrade. A breaking major is not a ship-day change.
- **S4 sweep** — `property_assignments` audit rows with `entity_id = null`;
  WebP/HEIC magic-byte checks accepting any RIFF/ISO-BMFF; no self-heal on a
  stale Drive `folder_id`; statement page has two `<h1>`s; 4-hex error references
  collide at scale.
- **The known charge limitation** (§9) — needs an origin column and a backfill.
- **`renew_lease` start-date sanity bound** (§6).

**Open decisions for the owner, not defaults to apply:**

1. **Proration** — mid-month starts, mid-month renewals, and the final partly
   occupied month. Nothing prorates today.
2. **`audit_log` retention period.**
3. **Is the accountant really read-only?** If they enter bank receipts, this is
   wrong today.
4. **Sign-off on the two WhatsApp message templates.**
5. **Historical rent receipts.** Whether `20260822000800` was applied to a
   populated hosted database, and how to reconcile the amounts already applied
   to rent. The local pre-application guard stops retirement if a payment
   covered rent. If it already ran, the guard has no effect there; the owner
   needs to approve reconciliation and a forward migration.
6. **Rent-free agreements, early rent and the legacy ledger kind.** The tick
   model does not yet represent rent-free terms or receipt before a reminder is
   raised. The owner has not decided whether to forbid new legacy `rent` dues at
   the database boundary.
7. **Migration history.** Review which versions ran where and record applied
   migrations unchanged in repository history. The staged files are not a
   substitute for committed migration history.

---

## 14. Where the canonical records live

- `ASSUMPTIONS.md` — applied defaults and judgment calls, with
  what was done, why, and exactly where to change it. **Read §2 first**; those
  are the calls most likely to be wrong about how the business actually works.
- `README.md` — setup, hosted-project configuration, Drive OAuth.
- ~~`POLISH_AUDIT.md`, and the audit reports in git history~~ — **neither
  survives.** `POLISH_AUDIT.md` is not on disk, and the history that held the
  audit reports was replaced on 13 August (see the note at the top). The bug
  archaeology now lives only in `ASSUMPTIONS.md` §5 and in the migration headers,
  both of which are thorough enough to stand alone. `real_estate_erp_build_spec.md`
  — called "the source of truth" in README:7 — is likewise not in the repo; if the
  client is to own this outright, it should be added.
- `supabase/migrations/` — applied in filename order. The `audit_fixes` rounds
  (`20260808000400`–`000900`) rewrite earlier functions
  using `pg_get_functiondef` + string replacement, each guarded by a
  `raise exception` if the expected text is not found. **That guard is
  deliberate** — a replace that silently matches nothing is the failure mode
  those files exist to stop repeating.
