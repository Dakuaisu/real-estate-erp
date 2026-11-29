# Assumptions, applied defaults and judgment calls

Everything here is a place where the build spec left room and a decision was made
anyway, rather than stopping to ask. Each item says what was done, why, and
exactly where to change it.

Read section 2 first — those are the calls most likely to be wrong about how the
business actually works.

## Owner decisions: 16 and 22 August 2026

**16 August — a building sets the default electricity rate.** The new-lease
form suggests the property's rate, and staff can clear it or set an override.
Changing the building rate updates active leases still on its old non-null
rate. It leaves ended leases, overrides, and non-sub-metered leases alone. The
migration chooses the most common non-null active lease rate for buildings that
already have one. Each reading keeps its own billed rate; a building change
does not re-price past bills. See `20260816000100_property_electricity_rate.sql`.

**22 August — retire rent amounts, with no in-database rent archive.** Rent is a
calendar month in `rent_periods`, not a rupee due in `rent_dues`. Owner and
assigned manager can mark rent received; only the owner can undo. A tick says
who marked receipt and when, not how much was paid or on what date. A note can
describe a part payment, but it is not a balance or a receipt. The agreement
and the pre-retirement export hold the historical figures outside this app;
audit rows are not a guaranteed archive. Electricity and charges retain the
lease-level FIFO ledger. `20260822000800_retire_rent_amounts.sql` is the
irreversible step. See also the pre-application guard in the local checkout:
money already applied to rent must not become credit for other bills. Whether
the retirement already ran on a populated database and whether/how to keep,
exclude, or reconcile the historical receipts are unresolved owner decisions.
Rent-free agreements and early rent receipts also need a product decision.

---

## 1. Section 13 defaults, applied as instructed

**1.1 Historical: overpayment auto-netted against the next rent period.**
Superseded for rent on 22 August. Any ledger credit applies to future
electricity and charges on the same lease. The payment form refuses amounts
above current bills due; rent is marked separately.

Implemented with no extra machinery at all: payments are recorded against the
lease and never allocated to a specific `rent_due`, so `get_lease_balance` builds
its pool from the sum of every payment. A credit is simply pool left over after
the last period, and the next period generated is covered from that same larger
pool on the next call. There is nothing to reconcile, no reallocation step and no
job to run.
Verified by `01_fifo_allocation_test.sql` CASE 4, which overpays, generates the
next period, and asserts the credit was absorbed.

**1.2 FIFO allocation and the expected payment date are scoped per lease.**
Not pooled across a tenant holding more than one lease. The tenant page shows each
lease with its own balance and its own expected date.

**1.3 Drive uses a subfolder per property and per tenant**, not one flat folder.
See item 4.6 for the naming scheme.

---

## 2. Role capabilities — review these first

The spec describes each role's *visibility* precisely but is lighter on who may
*write* what. Section 4 enumerates the property manager's abilities as "log
payments, set expected-payment dates, and manage documents", and that list was
read as exhaustive. Every item below follows from that reading.

**2.1 The accountant is read-only.**
Section 4 describes the accountant purely in terms of "full financial visibility
across the whole portfolio" and never mentions writes, so they can read everything
and change nothing. In a real office the accountant may well be the person
entering bank receipts — if so this is wrong and needs changing before go-live.
*To change:* add `'accountant'` to the role list in the `payments_insert` policy
(`supabase/migrations/20260730000200_rls.sql`) and to `useCanLogPayments()` in
`src/components/AppShell.tsx`. Nothing else.

**2.2 A property manager has full control of the properties assigned to them.**
*(Changed on request, 30 July — this was previously Owner/Admin-only for all
master data. Migration `20260730000700_lease_visibility_and_manager_scope.sql`.)*

They may add units and tenants, create leases, and edit lease terms including
rent — but only within their assigned properties, and the database decides which
those are. Creating **properties** remains Owner/Admin-only, as does deleting
anything.

Widening `tenants_insert` opened the gap this section previously warned about:
`can_access_tenant()` resolves a manager's access through the tenant's leases, so
a tenant created *before* their lease exists would have been invisible to the
manager who just created them — and, worse, the `INSERT ... RETURNING` the app
issues would have failed outright. `tenants.created_by` closes it. It defaults to
`auth.uid()` in the database rather than being set by the application, so the
value is right however the row arrives, and the INSERT policy requires it to
match the caller — a client that sends someone else's id is refused.

*To narrow it again:* revert the `units_insert/update`, `tenants_insert/update`
and `leases_insert` policies in that migration to `public.is_owner_admin()`, and
change `useCanManagePortfolio()` in `src/components/AppShell.tsx` to return
`role === 'owner_admin'`. Leave `leases_select` alone — see 2.6.

**2.3 A property manager may not re-point a lease at a different unit or tenant,
and that rule lives in a trigger rather than a policy.** RLS has no column
granularity, and Postgres column-level privileges are per *database* role — every
app user shares `authenticated` — so column scope cannot be expressed as a policy.
It is enforced by `enforce_lease_update_column_scope()`, a `BEFORE UPDATE`
trigger. Still database-level enforcement with no bypass path from the app, but
worth knowing it is a trigger.

The reasoning for the one restriction that remains: moving a lease to another
unit or another person is not an edit. Every payment, rent due and meter reading
already attached to it moves too, silently rewriting the history of two other
records. Ending the lease and creating a new one leaves both stories intact.
`id` and `created_at` are locked for the same reason.
*Where:* redefined in `20260730000700_lease_visibility_and_manager_scope.sql`
(originally `20260730000400_triggers.sql`). Tested in `03_manager_scope_test.sql`.

**2.4 Payments cannot be corrected or deleted by a property manager.**
Only Owner/Admin can, on the grounds that payment history is what the audit log
and every balance depend on. A manager who fingers in ₹5,000 instead of ₹50,000
has to ring the office. If that is too slow in practice, a same-day self-correction
window would be the natural relaxation.
*To change:* the `payments_update` / `payments_delete` policies.

**2.5 Profile visibility.** A user can always read their own profile row; Owner/
Admin and accountant can read all of them (the accountant needs actor names beside
payments). A property manager sees only themselves and cannot enumerate the other
staff.

**2.6 The audit log is readable by Owner/Admin only.** It is written by triggers
and has no client-facing insert policy at all.

**2.6c Charges, deposits and people follow the payment rule.** Recording a deposit
movement, adding a recurring or one-off charge, and adding someone to an agreement
are all Owner/Admin and the assigned property manager. Two narrower rules sit
inside that: a manager may write a `rent_dues` row of kind `charge` but **not** of
kind `rent` — fabricating rent is not charging for something, it is rewriting the
tenancy — and deleting anything that takes money off a balance (a due, a deposit
entry, a charge rule, a guarantor) stays with the owner. Correcting a figure is an
update, which both roles can do.

*That last sentence was policy but not practice until 10 August.* The charges
panel offered no update control at all, so correcting a mistyped amount meant
Remove-and-re-add — and Remove is Owner/Admin only, which left a property manager
unable to correct their own typing error by any route. Even an owner hit
`lease_charges_lease_name_uk` on the re-add and had to rename the charge, changing
the label on every future ledger line. `LeaseChargesPanel` now has a **Correct
amount** control, available to both roles, issuing the UPDATE
`lease_charges_update` always allowed. Months already raised keep the old figure —
`raise_new_charge_trg` is AFTER INSERT only, and re-pricing lines already raised
is the failed attempt recorded in 5.25 that put settled tenants back into arrears.

**2.6b Recording a meter reading follows the same rule as logging a payment** —
Owner/Admin and the assigned property manager. Deleting a reading is Owner/Admin
only, because deleting it removes the charge from the tenant's balance. Correcting
one is allowed for both, since a transposed digit is the likeliest thing to go
wrong and it has to be fixable on the spot.

**2.7 "Revoke access" bans the auth user and deletes their property assignments;
it does not delete the account.** The profile row is kept deliberately so the
audit log keeps a real actor name against past actions. Restoring access unbans
them but does not restore assignments — those are re-granted explicitly, which
seemed safer than silently handing back the old scope.
*Where:* `setAccessRevoked` in `src/app/(app)/users/actions.ts`.

**2.8 Every member of staff sees every tenant, and may attach any of them to a
unit of their own.** *(Owner decision, 10 August. Migration
`20260810000100_tenant_directory_portfolio_wide.sql`.)*

A tenant is expected to hold agreements on several properties, under different
managers, and a manager cannot place somebody they cannot find. `tenants_select`
is therefore the whole directory to anyone with a live profile, and the
`tenant_id in my_tenant_ids()` clause is gone from `leases_insert`.

What did **not** change, and the change is written the narrow way so that it
does not: `my_tenant_ids()` still gates `documents_select/insert/update` for
tenants, and `tenants_update` still asks `created_by = auth.uid() or
can_access_tenant(id)`. Seeing a tenant is name and contact. It is not their ID
proofs, not their other agreements, not their balance, and not the right to edit
their record.

**The accepted loss, stated plainly.** `20260808000500` added that
`leases_insert` clause after reproducing an escalation: a manager creates an
empty unit on their own property, attaches a tenant who leases elsewhere, and
thereby gains `can_access_tenant() = true` — which carries tenant UPDATE and
document read/insert/update. Removing the clause reopens exactly that path, and
it is permanent, because `leases_delete` is Owner/Admin only and
`my_leased_tenant_ids()` counts ended leases. This is not an oversight; "a
manager may attach any tenant" and "a manager cannot reach a tenant they were
not given" cannot both hold. What is left is attribution: the lease INSERT
writes an `audit_log` row naming the actor. Asserted out loud in
`07_hardening_test.sql`, next to the control tenant that is never attached.

**The honesty consequence.** `get_tenant_directory()`, `get_tenant_page()` and
`get_tenant_statement()` are SECURITY INVOKER, so their joins stay RLS-scoped —
which is right, and which means a tenant leasing only elsewhere comes back with
no agreements and a zero balance. Drawn as-is that says "no lease yet" and
"settled", both false, on the screen the office uses to decide who to chase.
All three functions therefore also return `hidden_lease_count`, and every screen
branches on it. It is a count and not a flag on purpose: the mixed case — one
agreement here, one under another manager — is the whole point of the decision,
and a boolean reads false for it while the balance shown is short.

*To narrow it again:* restore the two policies from
`20260803000500_tenant_reach.sql:95` and `20260808000500_audit_fixes_2.sql:62`.
Nothing else has to move; `my_tenant_ids()` was never touched.

---

## 3. Data model and behaviour

**3.1 ~~Leases have no start date~~ — SUPERSEDED 31 July.** The original build
followed Section 5's lease field list literally, which has no `start_date`, so
every active lease generated a rent period on its due day for ever. The P0
lifecycle work added `start_date` and `end_date`, and generation is now bounded by
them: nothing before the start, nothing after the end. Leases with no dates
behave exactly as they did before, which is what keeps every pre-existing row and
every existing test correct.

Back-dated arrears are still **not** raised automatically. Typing a start date of
last January must not, as a side effect, invent twelve months of debt — so
entering opening balances remains the Owner/Admin **"Add an earlier rent period"**
action on the lease.
*Where:* `generate_rent_dues` in `20260731000400_charges.sql`; `LeaseTools` in
`src/app/(app)/leases/[id]/page.tsx`.

**3.2 Rent-due generation runs daily, not monthly.** Section 6 says a monthly job
creates the next period "for every active lease on its `due_day`". Because
`due_day` varies per lease, that is implemented as one job that runs every night
and creates the period for whichever leases fall due that day. Same outcome,
one job. It is idempotent via a unique constraint on `(lease_id, period_start)`,
so re-running it is a no-op.

**3.3 `due_day` is clamped to the length of the month.** A lease due on the 31st
generates a due date of 28 or 29 February. Tested.

**3.4 Rent period convention:** a period is the calendar month containing its due
date — `period_start` is the 1st, `period_end` the last day, `due_date` is the
clamped `due_day`, not before the lease starts. This calendar rule still
applies; the priced `rent_dues` representation is superseded by the unpriced
`rent_periods` reminder. Use **Add an earlier rent period** to add a missing
month, then mark it received if applicable.

**3.5 An expected payment date also resolves when the tenant pays, not just when
the date elapses.** Section 5 says a history row is written "when
`leases.expected_payment_date` resolves", and Section 7.4's nightly job only
handles dates that have already passed. A tenant who pays early is the other way a
date resolves, so an `AFTER INSERT` trigger on `payments` logs `outcome = 'kept'`
and clears the date once the balance reaches zero. Without it an early payer would
keep a stale date on file and never get a 'kept' row. A partial payment
deliberately does not clear it. Tested both ways.

**3.6 The follow-up list does not filter on lease status.** Section 7.3 says to
show a lease "if, and only if" two conditions hold, and lease status is not one of
them — so a tenant who has moved out and still owes bills or rent appears,
marked "Lease ended". New reminders are normally raised for active leases;
closed predecessor agreements can still receive reminders within their term
when they were renewed in advance (§5.26).

**3.7 The database timezone is set to `Asia/Kolkata`.** Everything here turns on
the word "today", and with a UTC database the follow-up list would still show
yesterday's picture between midnight and 05:30 IST. The client never sends a date,
so a phone with a wrong clock cannot skew anyone's list.
*Where:* `supabase/migrations/20260730000050_settings.sql`.

**3.8 `audit_log.actor` and `payments.logged_by` are nullable.** Database-side
actions (the cron jobs) have no authenticated user, and nullable columns also let
the SQL tests and any future historical import run without inventing auth users.
Client inserts are still forced to stamp `logged_by = auth.uid()` by the
`payments_insert` policy, so a manager cannot log a payment as someone else.

**3.9 A payment amount must be greater than zero — which means the only way to
record an expected payment date is through the log-payment flow.**
This follows the spec exactly (7.2 and 11: no standalone way to record a date),
and is called out because it has an operational edge. If a manager phones a tenant
who promises a date but pays nothing right now, there is no way to record that
date. **This is the one item most likely to come back from the field.** Handling it
would mean either allowing a ₹0 payment or adding a date-only action, and both
touch the spec's hard boundary, so it needs a product decision rather than an
engineering one.

**3.10 `escalation_terms` is stored as `{ "notes": "free text" }`.** The spec
types it as jsonb without specifying a shape, and free text keeps the form to one
box. `type_specific_fields` for commercial properties uses `cam_charges`,
`cam_terms` and `escalation_clause`.

**3.11 The commercial extras block is shown for commercial properties only**, not
industrial. Section 7.1 names commercial specifically. If industrial properties
also carry CAM terms, change the `type === 'commercial'` checks in
`src/app/(app)/properties/new/page.tsx` and `.../[id]/edit/page.tsx`.

**3.12 Value constraints were added to the tables, not just the forms.** The
browser is not the only way in — any authenticated user can call the tables
directly with the publishable key, and RLS decides *whose* rows they may touch,
not whether the values make sense. `20260730000600_integrity.sql` therefore rejects
blank property names, unit labels, tenant names, staff names, payment modes and
document file names, and a payment dated in the future (which would otherwise count
money that has not arrived and drop the tenant off the follow-up list early).

Historically `leases.rent_amount` allowed zero to represent rent-free arrangements
(a fit-out period or a caretaker). The column was retired on 22 August. The
reminder model has no equivalent yet; handling rent-free leases remains an owner
decision.

**3.13 Electricity is charged as a `rent_dues` row, not as a parallel ledger.**
*(Added on request, 30 July. Migration `20260730000800_electricity.sql`.)*
The ledger is still shared with other charges. The earlier rule that a payment
settles rent first was superseded on 22 August: rent ticks do not take part in FIFO.

`rent_dues` gained a `kind` column (`rent` | `electricity`) and the uniqueness rule
widened from one row per period to one row per period per kind. Everything else
fell out for free: FIFO allocation already walks `rent_dues` oldest-first from one
lease-level payment pool, the follow-up list already sums `rent_dues`, and the
balance breakdown already itemises them. A separate electricity ledger would have
needed its own allocation routine, its own outstanding calculation, its own overdue
rule, and a rule deciding which of the two a payment settles first.

In the old model, rent settled before electricity within a month. The enum is
declared rent-first and the FIFO walk orders by `(due_date, period_start, kind, id)`.
Some synthetic fixtures still check that historical ordering. In the current app,
meter and other charge lines are the amount-bearing items and rent receipts are
recorded separately as ticks.

Three further decisions worth reviewing:

- **The charge is derived, never typed.** `units_consumed` and `amount` are
  `GENERATED ALWAYS` columns on `electricity_readings`, so no code path — app,
  script or SQL editor — can store a total that disagrees with the readings.
- **A meter that goes backwards is rejected** rather than producing a credit. A
  replaced meter or a transposed digit both need a human, not a negative bill.
- **Each reading snapshots its own rate.** Changing `leases.electricity_rate`
  never re-prices a month already billed. `electricity_rate` is nullable, and NULL means "not
  sub-metered" — the electricity UI stays hidden rather than showing a zero.

**3.15 Charges are recurring rules or one-off lines, and the two are stored
differently.** *(Added on request, 31 July. `20260731000400_charges.sql`.)*

A recurring charge — CAM, parking — is a **rule** in `lease_charges`, set per
lease. Since 22 August generation raises its ledger line alongside the
unpriced reminder rather than a priced rent due. A one-off is not
a rule and has nothing to repeat, so it is written straight into `rent_dues` as a
row of kind `charge` with a label and no definition behind it. Both land in
`rent_dues`, so FIFO allocation, the follow-up list and the balance breakdown all
handle them with no new arithmetic.

Three consequences worth knowing:

- **A new recurring charge applies from the current month, and only if that month
  has already been billed.** Back-dating a charge to January does not raise a
  lonely January line; and a charge on a month with no rent reminder yet waits for
  generation, so rent and charges appear together. This is also what keeps a
  renewed agreement genuinely empty on day one.
- **Changing the amount affects future months.** Months already raised keep what
  they were raised with.
- **Stopping or deleting a rule does not unbill it.** The lines it already raised
  are real debts; deleting the rule unlinks them and leaves the label, so the
  ledger still reads correctly. To correct a billed line, give the owner the
  lease, month and charge name; the app does not edit existing charge lines.

**3.16 There are no late fees, deliberately.** Interest charged automatically
would raise money against tenants staff had every intention of letting off, and
undoing it means deleting a debt someone may already have paid against. A late fee
somebody decides to apply is just a one-off charge, which the above covers. If an
automatic one is ever wanted, it is a nightly job raising a `charge` line — the
storage already supports it; the policy question is the hard part.

**3.17 The security deposit is a ledger, and it never touches rent.** Deposit
movements are dated entries in `deposit_entries`; held, refunded and status are
derived by `get_lease_deposit()` and never stored. It is kept out of `rent_dues`
and out of the FIFO pool on purpose: a deposit is the landlord holding the
tenant's money, arrears are the tenant owing the landlord's, and pooling them
would let a deposit receipt silently clear rent, or rent arrears eat a deposit
that has to be given back. `leases.deposit` keeps its meaning as the *agreed*
figure, which is what makes "agreed 2,00,000, only 1,50,000 arrived" expressible —
a status column could not say that.

**3.18 Renewing creates a new agreement; arrears stay with the old one.**
*(Confirmed with you on 31 July.)* `renew_lease()` writes a new `leases` row
pointing back at the previous one, copies the terms and optionally the charges and
parties, and closes the old one — all in one transaction, for the reason set out
in 5.11. Rent periods, payments, meter readings and deposit entries all stay on
the agreement they arose under, so nothing is rewritten and outstanding arrears
remain against the term that incurred them rather than appearing as debt under one
that had not started. Both agreements show on the unit's history, and the tenant's
total adds them up.

Registration deliberately does **not** carry over: a renewal is a fresh agreement,
and inheriting the old number would claim a registration that does not exist.

**3.21 A unit has at most one active agreement, enforced by the database.**
*(Confirmed with you on 3 August, after an external review flagged it.)*

Nothing used to stop a second active lease on an occupied unit, and it was not
only reachable through the API — the new-lease form lists every unit you can see,
with no occupancy filter. The failure was quiet rather than loud: the unit
directory picks one agreement and does not mention the other, so the screen showed
one tenant while rent quietly accrued against two.

The whole schema already assumed the rule — unit status is derived from "the"
active lease, the directory joins to one row, the follow-up list treats an
agreement as a tenancy — so it is now a partial unique index rather than four read
paths coping with a state that should not exist. Partial, because only active
agreements are exclusive: ended ones accumulate on a unit forever, and that
accumulation is the history.

You chose the constraint without a form change, so the unit dropdown still lists
occupied units and picking one fails on submit. The message says which situation
you are in and what to do about it: *"That unit already has an active agreement.
End the current one, or renew it, before starting another."*

Two consequences worth knowing. `renew_lease()` now closes the old agreement
*before* inserting the new one, because a partial unique index cannot be deferred
to end-of-transaction — only a UNIQUE constraint can be DEFERRABLE, and a
constraint cannot be partial. And the guard against renewing the same agreement
twice moved into that UPDATE's WHERE clause, where Postgres re-evaluates it after
the row lock is granted; the old read-then-check could be passed by two concurrent
renewals, both of which had decided to proceed before either waited.

**3.22 Renewing before the old term ends is recorded as an early termination.**
*(Your call on 3 August.)* A tenant re-signing mid-term is a real thing, so the
renewal is allowed — but the old agreement cannot be left claiming to run past the
day its replacement began. Its end date moves to the day before, and because that
destroys the date actually agreed, the reason text records what it had been:
*"Ended early on 31 May 2026 because a replacement agreement starts 01 Jun 2026.
The agreed term ran to 31 Dec 2026."* Any reason already recorded by a person is
kept and the sentence appended, not overwritten.

A renewal starting after the old term — the normal case — leaves the agreed end
date untouched. An open-ended agreement has no date to preserve, so it closes the
day before without being called an early termination. The renewal form says which
of the three you are about to do before you commit to it.

An external review claimed the old code silently moved historical end dates
backwards. It did not: `coalesce(end_date, p_start_date - 1)` keeps a non-null end
date and only fills in a NULL one. There were no assertions covering it either
way, which is why the claim was plausible; there are now.

**3.23 The month sheet and the tenant statement are reads, and neither is an
invoice.** *(Your request on 1 August. `20260803000600_month_sheet_and_bill.sql`.)*

Two things were asked for: a spreadsheet of a property's month, and something to
send a tenant explaining what they owe. Both assemble figures that already exist.
Nothing is stored when either is opened, nothing is numbered, and the word
invoice appears nowhere — Section 11 rules those out and 6.1 keeps the word out
of the interface. The screen and the message both say "statement".

**The sheet.** One row per unit, every unit including the empty ones so it reads
like the building: shop number, tenant, mobile, opening and closing meter
readings, units used, rate, electricity, rent, other charges, the month's total,
what was owed from before, and the total owed now. It is a real .xlsx with number
formats and a SUM row, built in a Route Handler so the spreadsheet library never
reaches the browser bundle, and read through the caller's own session so a
manager exporting somebody else's building gets an empty sheet rather than a
refusal they have to interpret.

**The statement.** One page on the tenant, covering every agreement the caller
can see, with a switch for what it covers — see 3.24.

Which arrears belong to which month is the one genuinely hard figure here, and it
is not a subtraction: a payment lands on the oldest unpaid line first, so money
received in August routinely settles June. Both functions recompute the FIFO
allocation rather than netting totals, using the single-pass form from 5.17.
`06_billing_test.sql` is built so that a "total minus payments" implementation
fails it — one payment of 30,000 against three months of 21,000 leaves January
settled, 12,000 owing on February and March untouched, and every assertion names
those figures.

**3.24 One statement, two modes, and the bottom line is worded differently in
each.** *(Merged on your instruction, 1 August. `20260803000800_one_statement.sql`.)*

This began as two things — a month's bill on the lease and an account statement
on the tenant — which was two names for one act. You pick a tenant and produce a
statement; the only question is what it covers. One page now, one button, and a
switch:

* **One month** bills what the month charged, settled or not, because a tenant
  who has paid needs to see the month they paid for.
* **Everything pending** lists every unpaid line, oldest first, and leaves settled
  ones off — a list that buries four unpaid months among thirty paid ones answers
  nothing. Partly paid lines stay, showing what was received, since a half-paid
  month is the one most likely to be disputed. An agreement with nothing owing is
  left off entirely, though its credit is still counted.

Both cover every agreement the tenant holds, so somebody with two shops gets one
sheet with a subtotal each.

**The difference that matters is not cosmetic.** A month's total is what the month
CHARGED; for a tenant in arrears that is not what they owe. So month mode says
"Total for August" and — only when the two differ — states the account balance
underneath, in the message as well as on the page. Account mode's total IS what
they owe and says so. Calling either by the other's name would be wrong in a way
that only surfaces in an argument with a tenant, so the function returns both
figures and the screen never has to work out which it is showing.

The arithmetic is less obvious than it looks in one place. Allocation is per
agreement and the total is floored per agreement before summing (1.2, 3.14). A
tenant ₹2,000 in credit on one shop and ₹35,500 behind on another owes ₹35,500,
not ₹33,500. Netting would be wrong in the direction nobody checks, because it
reads as good news — so credits are reported separately and never deducted.
`06_billing_test.sql` asserts that case with those figures.

Deliberately NOT capped, unlike every other consolidated read here (5.15): a
statement that omits some of what is owed is not a shorter statement, it is a
wrong one.

`get_lease_month_bill()` and the lease-level page that called it are gone. Two
ways to produce the same document is how they drift apart.

**WhatsApp carries the text, not a file.** Click-to-chat cannot attach anything;
that needs the Business API, which Section 11 rules out. So the button opens a
chat with the statement written out as a message, and the printable page exists
for when a tenant wants paper — the browser saves it as a PDF and you send that
yourself. `@media print` in `globals.css` drops the navigation, the sidebar and
the buttons, so what comes out is the statement rather than a photocopied screen.

`write-excel-file` was chosen over the more usual `exceljs` on one measurement:
exceljs pulls in a vulnerable `uuid` and 100-odd kB more, while this has one
dependency and adds no advisories to `npm audit`.

**3.19 Unit status is half stored and half derived, and never both.** The states
someone decides — under maintenance, blocked, reserved, unavailable — live on
`units.availability`. Vacant, occupied and on-notice are consequences of the
leases and are derived by `get_unit_directory()` on every call. Storing occupancy
would give the database two answers to a question the leases already settle, and
they would disagree the first time a lease was ended without someone remembering
to update the unit. Where both apply the deliberate state wins, so a flat under
maintenance says so even with a tenant still in it.

**3.20 "Coming up" is a query, not a reminder cycle.** Section 11 rules out
pre-due-date and due-date reminder cycles, and this does not add one: nothing is
sent to anybody, and no job populates it. `get_expiring_soon()` is computed live
when the screen is opened, exactly like the follow-up list. Items that have
already lapsed stay on it with a negative countdown, because a registration that
was due three weeks ago is more urgent than one due next month, not less.

**3.14 A tenant's outstanding total is floored per lease, not per tenant.**
`get_tenant_directory()` backs the tenant list's search and rent-due filter. A
tenant who is ₹5,000 in credit on one flat and ₹5,000 in arrears on another owes
₹5,000, and must not read as settled — so the floor at zero is applied to each
lease before summing. Asserted in `04_electricity_test.sql`.

---

## 4. Google Drive

**3.x A lock-in ending is not on the Coming up list.** Removed on the owner's
call, and the reasoning is worth keeping because it applies to anything else
proposed for that screen.

Everything else on Coming up is something somebody has to DO before a date
passes: renew the agreement, register it, take the unit back, replace an
expiring document. A lock-in ending is not an action — it is a term of the
agreement quietly ceasing to bind, and nobody does anything on the day. Listing
it beside the rest taught people that some rows on that screen can be safely
ignored, which is the one lesson a list of things-needing-attention must never
teach.

`leases.lock_in_months` is untouched: still stored, still editable, still shown
on the lease page as "Lock-in · 11 months · to 15 Jan 2027". The fact is on file
where somebody reading the agreement will see it. What went away is being
reminded of it.

**4.0 The app signs in to Drive as a real Google user, not as a service
account.** This was changed on 2 August 2026, and it is a correctness fix rather
than a preference.

A service account has no storage quota of its own and cannot own files. In Drive
the CREATOR owns a file — ownership is not inherited from the parent folder — so
a service account uploading into a folder in somebody's personal My Drive
creates files owned by an identity with zero quota, and the arrangement ends in
`403 storageQuotaExceeded` at a moment Google chooses rather than one we do.
There are three possible arrangements and only two work: service account into a
Shared Drive (a paid Google Workspace feature, so closed to us), OAuth user into
My Drive (works on a free Gmail — what we now do), and service account into My
Drive (unsupported — what we had).

The credential is a refresh token belonging to one real Google account, held
server-side exactly as the service-account key was. No member of staff ever sees
a Google consent screen: one person authorizes once. The app holds no access
token at all — handing google-auth-library a refresh token and nothing else is
what makes it exchange one for the other on first use and re-exchange on expiry,
so nothing in this codebase ever reasons about token lifetime.

Three decisions inside that:

* **The mode is inferred, not defaulted.** `GOOGLE_DRIVE_AUTH_MODE` settles it
  when set, which makes a rollback during cutover an environment-variable change
  rather than a redeploy. Unset, the app uses whichever credential is actually
  configured. A fixed default of `oauth` would mean deploying the code before
  finishing the Google Cloud setup breaks every upload; a fixed default of
  `service_account` would mean setting the OAuth variables appears to do
  nothing. Inference produces neither surprise, and the error when nothing is
  configured names both options.
* **The full `drive` scope, not `drive.file`.** The narrower scope would avoid
  Google's verification conversation entirely, but it only grants access to
  files the app itself created — and both root folders were made by hand in the
  Drive UI, so under `drive.file` the app could not see them, nor find the entity
  subfolders inside them with the `'<parent>' in parents` query
  `ensureEntityFolder()` depends on. Using it would mean the app creating and
  owning its own roots and abandoning manual folder management, which is a
  different project.
* **The consent screen must be published to Production.** Left in *Testing*,
  Google issues refresh tokens that expire after seven days, and a token minted
  while it was in Testing keeps that seven-day life however the setting is
  changed afterwards. Uploads would break every seventh day with an error nobody
  connects to OAuth. `scripts/authorize-drive.mjs` refuses to start until the
  operator confirms it, which is the only defence available from inside the
  codebase.

Two things this does NOT change. Access control is untouched: 4.5's trade-off
stands, both root folders still sit under one identity rather than being
permissioned per property. And existing documents stay owned by the service
account, so **the service account must not be deleted** — deleting it destroys
every file it owns, which is every document uploaded before the switch. Reads
keep working regardless, because items inside a folder are visible to anyone with
access to that folder, so no database migration is needed and every stored
`drive_file_id` stays valid.

**4.1 A Drive failure when creating a property or tenant is a warning, not an
error.** The record saves, the app says the folder could not be created, and the
folder is created on the first upload instead. Otherwise nothing could be added to
the system until Drive was fully configured.

**4.2 Folders are created lazily on upload if missing**, using the secret key for
the single `drive_folder_id` write-back — a property manager has no update grant on
master data. That is the only place the secret key touches business tables.

**4.3 Uploads are capped at 4 MB** because a Vercel serverless request body is
capped just above 4.5 MB. The app refuses larger files with a plain message rather
than failing opaquely. Larger documents would need a signed direct-to-Drive upload,
which was not built.

**4.4 There is no way to delete a document from the app.** Section 7.6 asks for
upload, list and "open in Drive" only. Owner/Admin has a delete policy at the
database level if a row ever needs removing; the Drive file itself would be deleted
in Drive.

**4.5 Folders are not renamed when a property or tenant is renamed.** The folder
name carries the record id, so it stays findable and no Drive write is needed on
every edit.

**4.6 Folder naming is `Name [first 8 characters of the record id]`.** The suffix
keeps two identically named properties apart and makes the folder re-findable
without storing anything extra, which is what makes folder creation idempotent.

**4.7 Uploads are restricted to a file-type allowlist** — PDF, common image
formats, Word/Excel, CSV and plain text (`src/lib/uploads.ts`). Checked in the
Route Handler as well as the browser so it cannot be skipped. This matters more
than usual here because of 4.x above: the vault is one shared Drive folder, so an
executable dropped into it is visible to everyone with direct Drive access. An
unrecognised MIME type is tolerated when the extension is acceptable (browsers are
inconsistent, and often send `application/octet-stream` for an ordinary PDF), but a
positively disallowed type is refused whatever the file is named.

**4.8 Two failure paths in the upload flow are handled explicitly.**
If the Drive upload succeeds but the `documents` row cannot be written, the Drive
file is deleted again — otherwise it would sit in a shared folder with nothing in
the app referencing it, invisible and unattributable. If that delete also fails,
the error names the file so it can be removed by hand.

Separately, `ensureEntityFolder` re-reads after creating and lets the oldest folder
win. Drive has no unique-name constraint, so two first-uploads for the same entity
arriving together could both miss the lookup and both create a folder; now every
caller converges on the same id and the loser trashes what it just made. Trashing is
best-effort — the worst case is a stray empty folder, never a lost document.

---

## 5. Security notes — where confidence is not absolute

RLS is the only authorization layer, so this section is deliberately blunt about
the edges. `supabase/tests/02_rls_test.sql` asserts the behaviour of every role
directly against the database; these are the things tests cannot fully settle.

**5.1 One hand-written permission check exists, and it is load-bearing.**
`requireOwnerAdmin()` in `src/app/(app)/users/actions.ts`. Creating and banning
auth users cannot be done through RLS, so those Server Actions use the secret key,
which bypasses RLS by definition — meaning RLS cannot protect them and a real check
has to be written. It reads the caller's own profile through their own session
before any privileged call. Everything expressible as table access (the profile
row, the assignment rows) still goes through the caller's session so RLS decides.
**Review this function specifically**: it is the one place in the system where a
mistake would not be caught by a policy.

**5.2 Postgres grants EXECUTE on new functions to PUBLIC by default.** This bit
during development: `generate_rent_dues` and `resolve_expected_payment_dates` are
`SECURITY DEFINER`, and were reachable by `anon` until EXECUTE was explicitly
revoked. Both are now revoked from `PUBLIC`, `anon` and `authenticated` — they are
callable only by the database owner, which is what pg_cron and the SQL editor run
as. **Any future `SECURITY DEFINER` function must do the same.**

**5.3 A guard inside a `SECURITY DEFINER` function cannot use `current_user`** —
inside such a function that is the *definer*, not the caller, so a role check
written that way silently passes for everyone. The defence-in-depth guards in
those two functions test for the presence of a PostgREST request context instead.
The primary control is the grant, not the guard.

**5.4 `get_lease_balance` returns NULL rather than raising for a lease the caller
cannot see.** It is `SECURITY INVOKER`, so the lease row is simply invisible under
RLS. Verified: a property manager calling it over RPC for another manager's lease
gets NULL, not zeroes and not another property's figures.

**5.5 The `documents` table is polymorphic** — `entity_type` plus `entity_id`, with
no foreign key, since the spec defines it that way. An orphaned row pointing at a
deleted entity is therefore possible. Such a row is invisible to everyone (the
access check returns false), so it is a tidiness issue rather than a leak, but a
periodic check is worth having.

**5.6 The access helper functions are `SECURITY DEFINER` by necessity.** They have
to read `profiles` and `property_assignments`, which RLS hides from the very users
asking, and being `SECURITY DEFINER` is also what keeps the policies free of
recursive RLS evaluation. Each answers only about the *calling* user and returns
nothing but a boolean or the caller's own role. If a parameter is ever added that
is not the caller's own scope, that is where a leak would appear.

**5.7 `anon` has no table access at all** — grants revoked, verified by test.
There is no public data in this app.

**5.8 Supabase Auth's own tables are outside these policies.** Rate limiting, OTP
reuse and email/phone enumeration protections are dashboard settings, not
something this schema can enforce. Review them before go-live.

**5.9 Not covered by tests:** the legacy `anon`/`service_role` JWT keys versus the
newer publishable/secret key format. RLS behaviour is identical either way because
it depends on the database role PostgREST assumes, not the key format, but only the
newer variable names are wired up here.

**5.10 All three PostgREST roles are granted explicitly, because the grants matter
as much as the policies.** RLS only ever filters rows that a SQL-level `GRANT`
already permits, so a perfect set of policies over a table with no grant fails
closed and looks like a policy bug.

This was a real defect, found in use rather than by the tests. The original
migration was explicit about `anon` and `authenticated` but silent on
`service_role`, leaving it to Supabase's default privileges — and on an instance
where those are absent or have been tightened, every call made with
`SUPABASE_SECRET_KEY` failed with `permission denied for table profiles` while
every policy read correctly. `npm run seed:local`, staff creation and the Drive
folder write-back were all dead for the same reason.

All three roles are now granted in one place at the end of
`20260730000200_rls.sql`, and `02_rls_test.sql` has a `service_role` section that
reads all eleven tables and performs the three writes the app and the seed script
actually depend on. Removing the grant block makes that section fail with the exact
error above — verified, not assumed.

Two things follow from this that are easy to get wrong later. A table added by a
*later* migration will not be covered by those point-in-time grants and must carry
its own. And the scheduled job functions are revoked from `service_role` too, not
just from `anon` and `authenticated` — the secret key is not a way to run them, and
the test asserts that.

**5.11 There is now a second hand-written permission check in the database.**
`set_property_assignments` (`20260730000600_integrity.sql`) begins with an
`is_owner_admin()` check. It is not the enforcement — the `property_assignments`
policies still are, and the function is SECURITY INVOKER precisely so they apply —
but without it a non-admin's call would either raise a bare RLS violation or, when
the replacement set happens to be empty, silently do nothing and look like success.

The function exists because the Staff screen previously did DELETE then INSERT as
two separate API calls. A failure between them committed the delete and left the
manager with no assignments at all, silently, until somebody noticed they could see
nothing. A function body is one transaction, so it now either fully applies or
changes nothing — asserted in `02_rls_test.sql` by feeding it a property id that
violates the foreign key and checking the prior assignment survived.

**5.12 A SELECT policy must not look its own row up in its own table.** *(Defect,
found and fixed 30 July. Migration `20260730000700_lease_visibility_and_manager_scope.sql`.)*

`leases_select` used `can_access_lease(id)`, which answers by selecting from
`public.leases`. Correct for a row that exists; unsatisfiable for a row being
inserted. Postgres applies the SELECT policy to the new row whenever the statement
carries `RETURNING`, and under MVCC a tuple written by command N is invisible to a
query inside command N. The `STABLE` helper therefore found nothing and returned
false — for **every** role, `owner_admin` included.

The app hit it on every single lease creation, because PostgREST appends
`RETURNING` whenever the client asks for the inserted row, which
`.insert().select('id')` does. The INSERT policy passed and the RETURNING then
failed, so it surfaced as "You do not have permission to do that" — pointing at
the role system, which was not the problem.

The fix is to phrase such policies on the row's **own columns**:
`can_access_unit(unit_id)` is exactly equivalent for existing rows and also holds
mid-insert. The same shape is what makes `created_by = auth.uid()` work in the new
`tenants_select`.

Every other SELECT policy was checked for this shape and none had it: `rent_dues`,
`payments` and `expected_payment_history` reach `can_access_lease()` through their
own `lease_id` (a different, already-committed table), `units` uses its own
`property_id`, and `can_access_property()` reads `property_assignments` rather
than `properties`. `03_manager_scope_test.sql` deliberately uses `RETURNING` on
every insert — an assertion without it would have passed against the broken policy
and proved nothing — and reverting the policy reproduces the original error.

**5.13 RLS policies are written as set membership, not as a function of each
row.** *(Performance rewrite, 1 August. `20260801000100_rls_performance.sql`.)*

The original policies read `using (public.can_access_unit(unit_id))`. Correct,
but the argument varies per row, so Postgres cannot hoist the call: it ran a
SECURITY DEFINER function — each opening its own subquery into units and
property_assignments — once for every row examined. Measured at portfolio scale
(700 properties, 1,000 leases, 34,000 rent periods) the home screen took **18.9
seconds**, and got worse every month as rent periods accumulated.

Phrasing the same rule as `unit_id in (select public.my_unit_ids())` gives the
planner an uncorrelated subquery it evaluates once and hashes. Same decision,
same inputs, computed a single time: **0.13 s** for the owner, 0.03 s for a
manager.

Two things to keep in mind if you touch this:

- **Only SELECT policies were changed.** The `my_*_ids()` sets include the
  portfolio-wide readers, because owner_admin and accountant can both read
  everything. Reusing them in a write policy would hand the read-only accountant
  write access to the whole portfolio. Write policies act on one row, so there
  is nothing to gain and a great deal to lose.
- **`leases_select` is still phrased on `unit_id`, not `id`.** That is what keeps
  INSERT ... RETURNING working (see 5.12), and it must survive any future edit.

Equivalence is not asserted, it is tested: the whole suite passes unchanged
against the new policies, including every scope boundary. `npm run bench` builds
a portfolio this size and prints the timings, so a regression shows up as a
number rather than as a complaint.

**5.14 Every function in the schema is closed to `anon`, and a test says so.**
*(Found by review, fixed 2 August. `20260802000200_function_privileges.sql`.)*

5.2 records that Postgres grants EXECUTE on new functions to PUBLIC by default.
The first RLS migration acted on that — but as a point-in-time statement, and one
that revoked from `anon` while the grant was actually held by PUBLIC, so it did
nothing. Every migration since added functions that arrived PUBLIC-executable and
stayed that way. An audit found 17 of 20 SECURITY DEFINER functions callable by
`anon`, including the id-set helpers behind the RLS rewrite.

Nothing was exposed. Each of those functions resolves the caller through
`auth.uid()`, which is NULL for anon, so they return false or no rows; the
trigger bodies cannot be called directly at all. But "it happens to return
nothing" is a weaker guarantee than "it cannot be called", and the next function
somebody adds would have inherited the same default.

The fix revokes across the schema in one sweep and grants back a named list, so
adding a function leaves it unreachable until someone names it. `02_rls_test.sql`
now asserts that `anon` can execute nothing in `public`, and separately that the
functions the app does call are still reachable — so the invariant cannot be
satisfied by revoking everything from everybody. Verified with a negative control
that re-grants one function and fails the suite.

**5.15 The consolidated RPCs are bounded, but their totals are not.**
*(Review follow-up, 2 August. `20260802000100_payload_limits.sql`.)*

Collapsing the lease screen into one call traded round trips for payload, and a
tenancy running for years accumulates ledger rows without limit. `get_lease_page`
now caps the ledger at 36 periods, payments at 50 and agreement history at 10,
and returns `periods_omitted` and `payments_total` so the screen says what it is
not showing. Every total — outstanding, credit, deposit held — is still computed
across the whole history; only what is sent is capped.

Worth knowing what the measurements actually said. At benchmark scale the lease
page is 20 kB capped against 24 kB uncapped — the cap is insurance for a
five-year tenancy, not a win today. The larger payloads are the list endpoints:
`get_follow_up_today` is around 500 kB when every lease in a 1,000-lease
portfolio is in arrears, and `get_tenant_directory` around 400 kB. Both are
highly repetitive JSON and compress by roughly an order of magnitude in transit,
and both are deliberately whole-dataset loads so that search and filtering are
instant (3.14, and the tenant list's comment). If the portfolio grows well past
the 700 properties this was built for, server-side pagination is the next step —
but it would cost a round trip per keystroke, so it is a trade rather than a
straight win, and not one worth making at the current size.

Two gaps in that first pass were closed on 3 August (5.17). The deposit ledger
had no bound at all, and negative limits were unvalidated — a negative payment
limit raised `LIMIT must not be negative`, a negative period limit silently
returned nothing and claimed to have omitted one row more than existed. Both are
clamped at zero now, and the deposit entries carry `entries_total` and
`entries_omitted` like everything else.

**5.16 The middleware is deliberately optimistic on protected pages and
authoritative on the login page.**
*(Fixes a redirect loop introduced by 5.13's `getClaims()` change.)*

`getClaims()` verifies the access token's signature locally against the project's
public key. That is what keeps a network round trip off the front of every
navigation, and it is safe as far as it goes — but it proves only that the token
was issued and has not expired. It cannot prove the session still exists.

So there is a state where the browser holds a perfectly valid, correctly signed,
unexpired JWT for a user the server no longer has: after `supabase db reset`
(which empties `auth.users`), after deleting a staff account, after signing out
elsewhere. The middleware said "signed in"; the `(app)` layout's `getUser()` — a
real call to the auth server — said no and redirected to `/login`; the middleware
saw valid claims on a public path and redirected back to `/`. The browser gave up
with `ERR_TOO_MANY_REDIRECTS`, and the dev server log showed nothing but
`GET / 307` because the return half of the loop never rendered a page.

The rule now is: be optimistic where something downstream re-checks, and
authoritative where nothing does. On a protected path the layout calls
`getUser()` before it renders anything — it needs the caller's id for their
profile — so the cheap local check is enough and a wrong answer is corrected a
moment later. On `/login` nothing re-checks, so that page asks the auth server
directly. Measured: a signed-in visitor still costs one round trip per page load
(the layout's), not two; a logged-out visitor costs none, because `getUser()`
answers locally when there is no cookie to check.

Two related repairs went in alongside it. A redirect built with
`NextResponse.redirect()` does not inherit the `Set-Cookie` headers written while
the session was being checked, so a token refreshed on a request that then
redirected was silently discarded — leaving the browser presenting a refresh
token the server had already consumed. Those cookies are now carried across. And
when the auth server explicitly rejects a session (401/403, as opposed to being
unreachable, which must never cost anyone their session) the middleware expires
the Supabase cookies rather than leaving a token that can only fail.

Reproduced end to end before fixing: a stand-in auth server on ES256 signing
keys, a real browser sign-in, then the user removed server-side. Nineteen
redirects and `ERR_TOO_MANY_REDIRECTS` before; one redirect to `/login` after.

**5.17 The FIFO walk is one pass, and it has to walk everything.**
*(Your call on 3 August, after an external review raised the cost.)*

Two separate things were tangled together in the review, and only one of them was
a defect.

What cannot be avoided is walking the whole ledger. FIFO allocation is
order-dependent — what is outstanding in month 200 depends on every payment made
before it — so the tail cannot be computed without the head. Capping the walk
would mean capping correctness, and the alternative, storing running balances, is
exactly what Section 7 rules out so that no figure on screen can depend on a job
having run. The caps in 5.15 were always about the wire, never about the
computation.

What was a defect was the *shape* of that walk, which nobody had measured:

    months   ledger rows      before     after
      12          36           4.1 ms    4.1 ms
      60         180          17.4 ms    4.0 ms
     120         360          59.7 ms    7.7 ms
     240         720         227.3 ms   13.5 ms

Doubling the history quadrupled the time. The cause was not the allocation — that
loop already consumed payments as a single pool in one pass — and not the
per-period JSON. It was one line: `v_periods := v_periods || jsonb_build_object(...)`.
jsonb is immutable, so appending to an array rebuilds it: 1 + 2 + ... + n copies.

The rewrite removes the loop rather than optimising it. Payments are a single
pool consumed in due order, so the amount still available when a row is reached is
the pool minus everything due ahead of it — a running sum, which is one window
function — and one `jsonb_agg` builds the array once. The arithmetic is unchanged
down to the clamping, and the whole existing FIFO suite passes against it
untouched, which is the evidence that matters.

`05_lifecycle_test.sql` now guards the shape rather than the speed: it times 180
rows and 720 rows on the same machine and asserts the larger is under eight times
the smaller. Linear measures about 3.4x, the loop measured 14.8x. Verified by
putting the old function back and watching the assertion fail.

Whether this mattered in practice depends on the tenancy. Five years was 17 ms and
nobody would have noticed. A ten-year commercial lease was 60 ms, a twenty-year
one 227 ms, and both only ever grew.

**5.18 A collection's cache key is a prefix of the keys of the things in it.**
*(Fixes a stale-total bug found in the same review.)*

`keys.tenants` was `['tenants']` while a single tenant was `['tenant', id]` —
different first elements, so invalidating the directory after a payment never
touched the tenant's own screen. Log a payment, open the tenant, and the total
shown was the one from before it, for the full thirty seconds of `STALE_MS`. In a
tool whose whole job is deciding who to chase, that is long enough to ring
somebody about rent they have already paid.

The fix is the key scheme rather than the call site, because the same crack ran
through properties (`['properties']` versus `['property', id]`) and would have
opened again at the next screen somebody added. Collection and item now share a
prefix, so the invalidation that was already being written does what its author
meant. Over-reach is close to free: an invalidate only refetches queries that are
currently mounted and marks the rest stale for whenever they are next opened.

The lease screen also now invalidates the tenant branch, which it never did —
adding a charge or a deposit entry there changes what the tenant owes.

**5.19 New functions arrive closed, and the obvious way to arrange that is a
silent no-op.**
*(External review, 3 August. `20260803000300_function_default_privileges.sql`.)*

5.14 swept the schema and granted back a named list. That is a statement about the
functions that existed when it ran. PostgreSQL grants EXECUTE to PUBLIC on every
new function, so the next migration reopens the hole, and `02_rls_test.sql` only
catches it before a release — not on a production database sitting between two
migrations.

The fix is a default privilege, and the trap is how it has to be written. The
statement that reads correctly to anyone reviewing the diff —

    alter default privileges in schema public revoke execute on functions from public;

— succeeds and does nothing. Measured on this schema: no row in `pg_default_acl`,
and a function created afterwards still comes out executable by `anon`. The
built-in PUBLIC EXECUTE grant is not schema-scoped, so there is nothing
schema-scoped to revoke; and it cannot be arranged the long way round either,
because granting to PUBLIC in the schema and revoking it again deletes the row,
and an absent row means the built-in default. Both were tried before this was
written.

Only the unqualified form works, and it necessarily covers every schema this role
creates functions in. The cost worth naming: an extension installed as this role
after today comes out without PUBLIC EXECUTE and needs an explicit grant. pgcrypto,
the only one here, is created in the first migration.

It is also per-creating-role, so a function made by some other role is untouched —
which is why the sweep assertion stays as the backstop rather than being retired.
`02_rls_test.sql` now creates a function and checks it arrives closed, so the
mechanism is tested rather than the state. Removing the migration makes that
assertion fail.

**5.20 A SELECT policy must never resolve through the table it guards.**
*(Third time this defect has appeared. `20260803000400_property_visibility.sql`.)*

Creating a property was refused with "You do not have permission to do that."
The cause was mine, in the performance rewrite, three lines above a comment
explaining the very same thing about leases.

`properties_select` was phrased `id in (select public.my_property_ids())`, and
`my_property_ids()` for a whole-portfolio reader is
`select p.id from public.properties p where has_portfolio_wide_read()`. It reads
the table it guards. That is unsatisfiable during `INSERT ... RETURNING`: the
helper is STABLE, so it runs against the snapshot from the start of the command
and cannot see the tuple that command is writing. The insert succeeds, the WITH
CHECK passes, and then the SELECT policy is applied to what RETURNING is about to
hand back and finds the new id missing from its own set. The app always uses
RETURNING, because it needs the id to create the Drive folder.

Measured: a plain INSERT was accepted, the identical INSERT with RETURNING was
refused, and units and tenants — phrased on a column resolved against a different
table — were fine either way.

The fix answers the question without reading `properties`: a whole-portfolio
reader is a fact about the caller, and everyone else is a lookup in
`property_assignments`. It is also faster, because an owner no longer enumerates
every property to establish that a property is among all properties:

    owner    1.18 ms -> 0.17 ms      (700 properties)
    manager  0.42 ms -> 0.27 ms      (20 assigned)

The rule worth keeping: **phrase a SELECT policy on a column of the row, resolved
against some other table.** `unit_id in (…)`, `lease_id in (…)`, `property_id in
(…)` are all safe. `id in (…)` is safe only if the set comes from somewhere else
entirely.

What actually failed here was the testing, twice over. Both times the assertion
used a plain insert, so both times the suite was green while the screen was
broken. `02_rls_test.sql` now inserts into all eleven tables the app writes to,
with RETURNING, which is the only check that would have caught either. Adding a
table means adding four lines to it.

**5.21 Whoever may see a tenant may also work with them.**
*(External review, 1 August. `20260803000500_tenant_reach.sql`.)*

2.2 let a property manager create a tenant and gave the creator visibility of the
row. That stopped at the row. Everything hanging off a tenant still resolved
through `can_access_tenant()`, which for a manager means "has a lease on one of
my properties" — so the workflow the app itself offers, add the tenant then
upload their ID proof then create the lease, failed in the middle. Measured:

    manager creates a tenant, and can see it   : true
    upload a document for that tenant          : REFUSED (42501)
    the same upload once a lease exists        : accepted

The refusal arrives after the file has reached Drive, because the upload route
checks the tenant is visible (it is), uploads, and only then writes the row. The
route takes the file back out rather than leaving an invisible orphan, so nothing
is stranded — but the manager waited through an upload to be told no.

Documents now resolve through the same set as the tenant list, so the two cannot
drift apart again. Deliberately NOT widened: `documents_delete`, because the right
to add somebody's ID proof is not the right to remove it, and `can_access_tenant()`
itself, which still gates `tenants_update` — being able to place a prospective
tenant does not carry the right to edit the office's record of them.

**5.22 A manager can see tenants nobody has leased yet.**
*(Your call on 1 August, same review.)*

A prospective tenant entered by the office was invisible to every manager, so the
manager creating their lease could not pick them from the dropdown and would have
entered the same person a second time — duplicate contact, split document and
lease history. Confirmed before changing anything: such a tenant was invisible,
and the manager's dropdown offered exactly one name, their own.

The widening is the narrowest one that fixes it: a tenant with no lease anywhere.
A tenant leasing another manager's building stays hidden, which is the boundary
the spec draws between managers, and the test asserts both halves — including
that the prospect disappears from the other manager's view the moment the first
manager places them.

Phrased against `leases` rather than `tenants` (`id not in (select
leased_tenant_ids())`), because the natural NOT EXISTS over tenants would have
made the helper read the table its own policy guards — 5.20, for the third time.

The trade: a manager can see the name and phone number of anyone the office has
entered but not yet placed. If that is too much, the branch to remove is the
third one in `my_tenant_ids()`, and the cost of removing it is the duplicate
tenants this was fixing.

### The 2 August audit — what was fixed and what was decided

An independent bug/performance/security audit was run against the tree and every
finding was reproduced before anything was changed. Eight of them held; the
reasoning behind each fix is in the migration or the file that carries it, and
the decisions that are decisions rather than repairs are recorded here.

**5.21 Rent generation catches up, within limits.** `generate_rent_dues` billed
only when the job ran on exactly the due day. Measured: running on the 6th, 7th
and 30th after missing the 5th produced zero rent rows, for ever. It now bills
any month in a look-back window whose due date has passed and which is not
already billed, which is safe to repeat because `rent_dues_rent_uk` has always
made the insert idempotent.

Three deliberate limits, because catch-up must heal a gap without inventing
history:

* **Never behind the agreement's first billed month.** A portfolio loaded
  mid-tenancy — real start date from 2024, opening arrears entered as one period
  for June — must not have March, April and May raised on top of that lump. The
  first billed period is the anchor; an agreement with nothing billed yet is
  anchored at its start month instead, which is what still lets a missed night on
  a brand-new tenancy be caught the next morning.
* **A month before the current one needs a start date.** A lease with neither a
  start date nor any rent history has no anchor at all and keeps exactly the old
  behaviour: the current month only. Those are rows loaded before the column
  existed. Nobody knows when the tenancy began, and inventing arrears against a
  tenant is worse than the gap it would fill.
* **`p_from` overrides the anchor, and only a person can pass it.** The nightly
  job never does. A backfill after a long outage is a decision somebody makes,
  which is a different thing from a job inferring history.

Charges are not raised across the whole window. A catch-up month raises its
charges only when that run actually created the rent line — a genuine gap, where
they belong beside the rent — while the current month keeps raising them either
way. That preserves the decision recorded in `20260731000400`: back-dating a
charge must not scatter lines across months that were already billed.

**5.22 The scheduled-job failure is now visible instead of loud.** The audit
proposed making `20260730000500_cron.sql` `raise exception` when pg_cron is
absent. That was refused. The local harness and `supabase db reset` have no
pg_cron, and a migration that aborts there is a worse bug than the one it guards.

The failure being defended against is that nothing on any screen said rent had
not been raised — the follow-up list simply showed fewer people in arrears, which
reads as good news. So the answer is a screen, not a failed migration:
`rent_generation_health()` counts how many live agreements have a rent period
whose due date has passed and which was never raised. That number is true whether
the job is missing, disabled, erroring, or scheduled and quietly failing, and it
is the only version of the question an owner can act on. It is owner-only and
returns null to anybody else, and the banner draws nothing at all when the answer
is zero.

`generate_rent_dues` is now executable by `service_role` — not by
`authenticated` — so the "Raise it now" button can work through a server action
behind `requireOwnerAdmin()`. The PostgREST surface open to a browser session is
unchanged.

**5.23 A deposit follows the tenancy, not the paperwork.** Renewing an agreement
copies the agreed deposit onto the new term while the ledger stays with the term
the money arrived in, so the morning after a renewal the screen said "not
received — shortfall ₹3,00,000" about money the landlord had held since the
original tenancy. Measured, both halves.

Of the three ways out, `get_lease_deposit()` now sums along the renewal chain.
Posting a synthetic refund and receipt on every renewal was rejected: that is a
lie about cash movement in a ledger whose entire value is that it records cash
movement. Dropping the agreed figure from the renewal was rejected too — it is a
real term of the new agreement.

Ancestors only, never descendants. Opening the previous agreement still shows
what it held during its own term; it does not retroactively learn about money
received under a term that had not begun.

**5.24 Revoking access now bites immediately, and stops destroying the
configuration.** Banning in GoTrue blocks sign-in and `getUser()`. PostgREST does
neither — it validates the token's signature and expiry and never consults the
ban list — so a banned owner_admin or accountant kept full portfolio access
through direct calls until their token expired. The application compensated by
deleting the user's `property_assignments` rows, which covers a manager only, and
covers them by destroying access-control configuration that nothing restores:
un-revoking gave the person back an empty portfolio, silently.

`profiles.access_revoked_at` puts revocation where authorization already lives.
`current_app_role()` returns NULL for a revoked profile, so every policy in the
schema denies them on their very next statement, valid token or not. The
assignments stay, so reinstating restores exactly what they had. The three
helpers that read `auth.uid()` without a role check — `my_assigned_property_ids`,
`my_property_ids`, `my_tenant_ids` — go through `current_actor()` instead, and
`tenants_select` does the same with its `created_by` disjunct.

`profiles_select` deliberately keeps its bare `id = auth.uid()`. A revoked user
reading their own profile row is how the app knows who they are in order to show
them the door.

**5.25 Portfolio-wide readers stop paying for permission they always have.**
`(select has_portfolio_wide_read()) or <the id set>` now leads nine more SELECT
policies. It is safe by construction rather than by measurement: the first
disjunct is already a strict subset of every one of those id sets, so it can only
short-circuit a case that was going to be true anyway, and for a manager it is
false and the expression is exactly what it was. Measured at bench scale, the
lease screen went from 30.4 ms to 6.4 ms with the manager's visible-row counts
identical either side.

**5.26 `documents` can be maintained.** It had RLS on and no UPDATE policy at
all, which means nobody — including the owner. `expires_on` was added in
`20260731000100` with its own index and `get_expiring_soon()` has been reading it
ever since, so the document-expiry branch of "Coming up" had never once fired.
The new policy mirrors `documents_insert` (whoever may attach a document may
maintain it), not `documents_delete`, which stays owner-only. A trigger pins
`entity_type`, `entity_id`, `drive_file_id`, `uploaded_by` and `uploaded_at`:
only the file name and the expiry are the document's own maintainable
description, and re-pointing a row at another property's Drive file is not an
edit.

**5.27 Duplicate unit labels are renamed, not refused.** `20260803000100` set the
precedent of refusing to migrate on data that breaks a new rule, and that is
right when the decision is which tenancy is real. It is wrong for a typo: an
abort would strand every later migration on a database whose only fault is two
units called "U-1", and unlike ending a lease, a suffixed label destroys nothing
and is visibly wrong on the screen where somebody can correct it in seconds. The
oldest row keeps its name; the migration says what it changed.

**5.28 Two constraints now name the calendar they mean.**
`payments_paid_date_not_future` and `deposit_entries_not_future_chk` compared
against `current_date`, which is the database's date — and `20260730000050` tries
to pin that to Asia/Kolkata inside an exception handler that swallows
`insufficient_privilege`, and only for new connections, which the pooler holds.
On a UTC database, between midnight and 05:30 IST, a receipt dated today was
refused as being in the future. Both now say `(now() at time zone
'Asia/Kolkata')::date`, and both constraint names are mapped in
`friendlyDbError` — neither was, so what the user actually saw was raw Postgres
text.

**5.29 Unmapped database errors no longer reach the browser.** `friendlyDbError`
returned anything it did not recognise verbatim, which put table, column,
constraint and function names on screen — a schema map for anyone probing
PostgREST with a staff login, and unreadable to the person it was shown to. It
now returns a generic sentence and a four-character reference derived from the
message. The reference is deterministic, so two people reporting "ref 4f2a" are
reporting the same thing; server-side callers put the detail in the log through
`logUnmapped` with the same reference beside it.

**5.30 The upload route asks who you are before it touches Google Drive.**
`properties_select` and `tenants_select` both grant portfolio-wide read to an
accountant, and `documents_insert` then refuses them — so an accountant POSTing
straight to the route passed the read gate, created a Drive folder, uploaded a
real file, and was only stopped at the database. The file was deleted again; the
folder was not, because the write-back is skipped by the early return. One
`my_role()` read now settles it before anything outside this system happens.

The route also sniffs the first bytes. `checkUploadType` judges a file by its
name and by the MIME type the browser claims, both of which are strings in a
multipart body that a client chose, so `curl -F
'file=@evil.exe;filename=lease.pdf;type=application/pdf'` satisfied every branch
of it. Only formats with an unambiguous signature are checked — "does this look
like a PDF" is answerable and "does this look like a CSV" is not, and a check
that guesses would start refusing legitimate paperwork.

**5.31 A JavaScript test suite exists, and it runs in Indian time.** There were
no JS tests at all, and the date bug below is invisible in UTC — which is what CI
runs in. `vitest.config.mts` pins `TZ=Asia/Kolkata`, and the first assertion in
`dates.test.ts` checks the offset really is +05:30, so if that ever stops taking
effect the suite says so rather than quietly testing the wrong thing.

**5.32 Date arithmetic never goes through `toISOString()`.** `dayAfter`,
`previousDay` and `oneYearLess` on the renewal screen each did their work through
`new Date(iso + 'T00:00:00')` — local midnight — and then `.toISOString()`, which
converts to UTC. India is UTC+5:30, so local midnight is 18:30 the previous day
and every one of them returned a date a day early. Executed under
`TZ=Asia/Kolkata`: `dayAfter('2026-03-31')` gave `'2026-03-31'`.

The consequence was not cosmetic. The renewal form sets `startDate =
dayAfter(old.end_date)`, so the new term started on the old term's own end date;
the page then evaluated `startDate <= lease.end_date` as true for every renewal,
showed the early-termination warning, and `renew_lease` back-dated the previous
agreement with a `termination_reason` recording an early exit that never
happened. For an Indian rent agreement those dates are legally operative and are
printed on the document.

The shared helpers in `lib/format.ts` do the arithmetic on date parts in UTC,
where no offset exists. `addMonths` also clamps rather than overflowing —
`setMonth` turned 31 January plus one month into 3 March, which is how the lease
page was showing a lock-in ending three days late and, separately, a day early.

**5.33 Money typed by a person is parsed as a person types it.** The amount
fields are `type="text"` on purpose, for the numeric keypad. `Number('50,000')`
is `NaN`, which serialises to null over PostgREST and comes back as a not-null
violation about a column, quoted at somebody who filled the field in correctly by
the conventions of the country this app is written for. `parseMoney` strips
rupee signs, commas and spaces, and returns null rather than `NaN` so the caller
decides what "not entered" means.

**5.34 A failed read is no longer reported as a missing record.** Seven screens
discarded the query error and fell through to "This either does not exist or is
not one of yours" — the one message guaranteed to make a property manager believe
their access is broken, shown for a dropped signal or an expired session. Each
now has a third state with a Try again. `DocumentPanel` had the same shape in a
worse form: `data === undefined` is true both while a query is in flight and
after it has settled in error, so a failed document list showed loading skeletons
for ever.

**5.35 A dead session is now told apart from an unreachable one by its code,
not its status.** `confirmedUser()` in the middleware cleared the auth cookie
only on a 401 or 403. Measured against a real GoTrue response, the three cases
that matter look like this:

    no cookie at all             status 400  code -                        AuthSessionMissingError
    stale cookie, session dead   status 400  code refresh_token_not_found  AuthApiError
    server unreachable           status 0    code -                        AuthRetryableFetchError

The first two share a status, so status alone cannot separate them and the
401/403 test never fired for the commonest case in development: after
`supabase db reset` the browser holds a session for a user who no longer exists.
Nothing threw the cookie away, so every request re-asked the auth server and
logged another "Invalid Refresh Token: Refresh Token Not Found". Measured before
the fix, the auth-server call count climbed 12 → 14 → 16 across three page loads
and the cookie was still there; after it, the cookie is cleared on the first
request and the count stops moving.

The classification is deliberately asymmetric. A named code from the known list
means the session is finished and no retry will change that. Everything else —
a timeout, a 500, a status 0, or a code from a newer server this build has never
heard of — is not a rejection, because clearing on those would mean a
thirty-second Supabase outage signs the whole company out. The negative control
is in the suite: an unreachable server must leave the cookie alone.

---

### Not changed, and why

* **Unleased tenants are visible to every manager.** Flagged again by the audit
  as worth re-confirming against the DPDP-Act posture. It remains 3.22's
  deliberate call — it is what makes "create a tenant, then attach their ID
  proof" work — and the cost of removing the third branch of `my_tenant_ids()` is
  the duplicate tenant records it was added to prevent.
* **Cross-manager tenant reach.** The audit withdrew this itself: a tenant is a
  portfolio-level entity that may hold units in several buildings, so a manager
  onboarding an existing tenant must be able to reference them. What was acted on
  is the consequence — `tenants`, `units`, `rent_dues`, `documents`, `profiles`,
  `properties` and `property_assignments` now carry `audit_write()`, because
  under a shared-tenant model the audit log is the only thing that can attribute
  a change to the manager who made it.
* **`audit_log` is written and never read.** A deliberate compliance choice, kept.
* **Pagination on the four list endpoints.** `get_follow_up_today()` and
  `get_tenant_directory()` return ~500 kB and ~400 kB at bench scale and both are
  filtered in the browser. That is a real cost on 4G, but it is a design change
  to the search model rather than a bug, and it is not something to fold into a
  bug-fix pass. The cheap half was taken: `properties/page.tsx` no longer selects
  `*`, so a 700-row list stops shipping `type_specific_fields` and
  `drive_folder_id` that no screen renders.
* **`script-src 'unsafe-inline'`.** Measured, not assumed: the App Router inlines
  its bootstrap and flight data as inline `<script>`, and a policy without it
  renders a blank page. Tightening it means adopting a per-request nonce in
  middleware, which is a change to how every page is served.

---

## 6. Interface and wording

**6.1 The words "invoice", "PTP" and "promise to pay" appear nowhere in
user-facing text.** The question is always "When will they pay the rest of ₹X?"
and the stored field is an expected payment date. Verified by grep across the
whole repository.

**6.2 The two WhatsApp templates are defaults and need client sign-off**
(spec 7.5). They live in two small functions in `src/lib/whatsapp.ts` —
`overdueMessage` and `expectedDateMessage`. Edit those and nothing else.

**6.3 A "Past expected dates" list appears on the lease detail page.** This is the
one place that brushes against Section 11's reporting boundary. It shows nothing
but the dates and whether each was met, for that one lease, next to the balance
drill-down, on the grounds that a manager about to make a call wants to know if
this is the third date the tenant has given. There are no aggregates, no
statistics, no cross-tenant view. *To remove:* delete the `history.length > 0`
block in `src/app/(app)/leases/[id]/page.tsx`.

**6.4 The login screen is email and password, with no tabs.** This entry used to
say it defaulted to a phone tab; that stopped being true when phone + OTP was
removed (6.9 below), and it sat here contradicting it. There is one form.

**6.5 A search box appears on the property and tenant lists only above six
records**, so a small portfolio does not get a control it does not need.

**6.6 A system font stack is used instead of a web font** — nothing to download on
a slow mobile connection, and no build-time dependency on Google Fonts that could
fail a deploy.

**6.7 `supabase/config.toml` and `supabase/seed.sql` exist for local development
only.** The config file wires up the local stack, and the seed creates a demo
portfolio shaped to show every screen state at once. Neither touches the hosted project: `supabase db
push` does not run seed files, the seed aborts if the database already holds
properties or leases, and `npm run seed:local` refuses to run against anything but
localhost. Region, SMS provider and real auth settings are all dashboard
configuration.

**6.8 The follow-up list has an explicit Refresh button** as well as recomputing on
every load, because field staff tend to leave a tab open all morning.

**6.9 Every role signs in with email and password. Phone + OTP has been removed.**
Build spec Section 9 put property managers on phone number + OTP. The project owner
asked for email sign-in for all users instead, so that is what is built: one login
form, one credential type, three roles.

This is the one place the implementation knowingly contradicts the spec, recorded
here so it is not mistaken for an oversight. It also deletes a substantial amount
of launch work — no SMS provider to choose or pay for, no custom SMS hook for an
India-focused provider, and no TRAI DLT registration of entity, sender id and
template, which was the longest-lead item in the whole setup.

What it costs: a property manager now needs an email address and has to remember a
password, where an OTP needed neither. If that turns out to be a problem for field
staff, phone + OTP is a contained change — the login screen, the account-creation
branch in `createStaffUser`, and an `[auth.sms]` block in `config.toml`. Nothing in
the schema or RLS depends on which method was used, because authorization keys off
`profiles.role`, never off how the person authenticated.

`profiles.phone` is kept and stays optional, as contact information for the office.
Password resets are done from the Supabase dashboard rather than in the app; with a
handful of staff that seemed better than building a self-service reset flow and the
email delivery it would need.

**6.10 One Supabase auth setting is a trap, and this build walked into it.**
`auth.email.enable_signup` reads like a registration toggle but is really the email
*provider* switch: setting it false disables email authentication altogether, and
every sign-in fails with `Email logins are disabled`. The original `config.toml`
set it false, reasoning that self-registration should be off — which silently broke
the only remaining way into the app once phone + OTP was removed.

The correct key for "no self-registration" is the project-level `auth.enable_signup`
(dashboard: **"Allow new users to sign up"**), which guards the signup endpoint and
leaves sign-in alone. Admin-API user creation bypasses it, so the Staff screen and
`npm run seed:local` are unaffected.

Both `config.toml` and the hosted-setup instructions in the README now say this
explicitly, because the same mistake made on the hosted project would lock out
every user at once. Worth knowing that the app never calls `signUp` at all, so the
provider switch has no upside to turning off.

**6.11 A read that failed is never drawn as a result.**
*(External review, 3 August.)*

Two screens turned a failed query into an empty array and carried on, which on a
screen is not silence — it is a claim.

The staff page loaded four things and checked one. The dangerous one was the
property assignments: a manager whose assignments failed to load appears as a
manager with no properties, and the obvious repair is to assign them some — but
`set_property_assignments` replaces the whole set, so acting on that screen turns
a momentary read error into permanent data loss. Nothing is overwritten with a
blank now; whatever was already on screen stays, under an error.

Revocation is the sharper case, because there the empty answer was a lie about
access. `getRevokedUserIds()` returned `string[]`, so "nobody is revoked" and "the
Auth API did not answer" were the same value, and the screen drew the first. It
returns a result now, and when the lookup fails every row says *Access unknown*
and the revoke button is disabled — it is a toggle of a value nobody managed to
read. The ban itself is unaffected either way: it is held by the sign-in service,
not by this screen, and the banner says so.

The meter-reading form had the same shape with a quieter ending. With the ledger
unread, the form offers a fresh month, so the opening reading that is normally
carried over from last month is absent and a plausible number typed by hand goes
in unchallenged — the month's units are then wrong and nothing complains. If a
reading for that month did exist, the insert is refused by the unique constraint
and the person is told they have a duplicate when what actually happened is that
the page could not read. The form now stays closed until the ledger is known, with
a Try again beside it.

While checking the second of those on screen, the browser's own "TypeError:
Failed to fetch" turned out to be reaching users verbatim whenever a request never
left the machine. `friendlyDbError` now has words for that.

---

## 7. Deliberately not built (spec Section 11)

Confirming the boundary was held: no invoices, invoice numbers or invoice PDFs; no
WhatsApp Business API, BSP, message sending, delivery tracking or webhooks; no
standalone promise-to-pay feature, screen, table or wording under any name; no
manually entered promised amount; no maintenance, vendor or work-order management;
no MIS dashboards, occupancy or P&L reporting beyond the follow-up list and the
per-lease drill-down; no tenant-facing login or portal; no accounting, GST/TDS,
general ledger or bank reconciliation; no native mobile app; no multi-entity
support; no pre-due-date or due-date reminder cycles; no separate backend service;
no per-property Drive permission enforcement.

The scheduled jobs are the only background work, and only `rent-dues-daily` is
required. The follow-up list is correct whether or not either job has ever run.

## 5.24 Decisions taken in the pre-deploy sweep (8 August 2026)

**A charge re-added after being removed adopts the line the old rule raised,
rather than inserting a second one or refusing.** The charges panel offers no way
to edit an amount, so correcting a wrong figure has to be remove-and-re-add. The
alternatives were both worse: `do nothing` leaves the wrong amount standing and
looks from the panel as though the correction was ignored, and refusing outright
turns the only available correction path into an error. Adopting matches what the
person is plainly trying to do. Section 13 has no default for this because the
situation only arises from the missing edit control, which stays out of scope.

**Orphaned charge lines already in the database are left alone.** A line whose
rule was deleted is still billed money and a tenant may already have paid against
it; deleting it would silently re-point that payment at another period through
FIFO. Nothing about a deleted rule makes the charge it raised untrue.

**"Today" is the Indian calendar day everywhere, taken from an explicit
expression rather than the session timezone.** Seven functions defaulted to
`current_date`, which is UTC on Supabase, so between midnight and 05:30 IST the
read paths were a day behind the write paths. `20260730000050` sets the database
timezone and is the intended mitigation, but it swallows `insufficient_privilege`
and only reaches new connections. `20260804000500` had already moved two CHECK
constraints onto an explicit expression for that reason; this finishes the job.

**Renewal lineage is writable only by `renew_lease`, which announces itself with
a transaction-local setting.** The alternative was to infer a legitimate renewal
from the shape of the row, which is not sound: every structural property of a
genuine renewal is reachable by a manager willing to end an agreement first.

**Still open, and still a decision for the owner rather than a default:** whether
a mid-month renewal or a mid-month start should be prorated, and whether the
final partly-occupied month of a lease ended before its due day is owed. Nothing
in this system prorates anywhere. See 5.23.

## 5.25 Known limitation: removing and re-adding a recurring charge

**Deleting a recurring charge rule and adding it again leaves two charge lines on
any month the old rule had already raised** — the orphan from the deleted rule,
and a fresh line from the new one. Both are visible in the ledger and in the
month sheet. Nothing is lost and nothing is silently changed.

This is accepted for the first release, deliberately, after three attempts to fix
it each did more damage than the defect:

* A partial unique index on `(lease_id, period_start, label)` turned the second
  add into a hard duplicate-key error, breaking the only correction path the
  charges panel offers (there is no edit control, so correcting an amount *is*
  remove-and-re-add).
* An `ON CONFLICT … DO UPDATE` fixed that, but the routine nightly path runs
  through the same statement, so amending any charge rewrote a month tenants had
  already paid — contradicting 3.15 and putting settled tenants back into arrears.
* Adopting the orphan explicitly, matched on label, could not tell an orphan from
  a **one-off charge** — the schema stores both as `kind='charge'` with a
  free-text label and no `lease_charge_id`. In production shapes that either
  aborted the entire nightly pass on a unique violation (stopping rent for every
  property) or silently re-priced a ₹25,000 one-off down to a ₹2,000 recurring
  amount.

The root cause is that `rent_dues` does not record *why* a line has no rule.
Fixing it properly means adding an origin marker — one column distinguishing
"raised by a rule that was later deleted" from "entered by hand" — plus a
backfill, and then adoption can key on that instead of on a name two different
things can share. That is a deliberate change with its own tests, not a ship-day
patch.

Until then: to correct a charge amount, prefer deactivating the rule and adding
the corrected one from the following month, which leaves the already-billed month
untouched. If the current month must be corrected, delete the surplus line from
the ledger after re-adding.

## 5.26 Rent generation and agreements that have ended

Generation bills an agreement whose `status = 'active'`, **and** one that is
`ended` only when `renewal_status = 'renewed'` and its own `end_date` has not yet
passed. That second clause exists solely for the early-renewal gap: `renew_lease`
marks the outgoing agreement ended the moment the renewal is recorded, while
correctly keeping the end date it agreed, so the months between are covered by an
agreement the `status` column already calls finished.

It is deliberately not "any ended agreement whose term still runs". That wider
form was tried and it billed tenants who had moved out, billed agreements
terminated for cause, and billed both tenancies on a unit re-let mid-month —
₹113,000 on one unit for one month. Ending, terminating and re-letting all leave
`renewal_status` alone, which is what makes it the right discriminator.

`rent_generation_health` carries the identical predicate. If one is ever changed,
the other must change with it, or the owner's banner will report months
generation refuses to raise — the failure that first audit's BUG-004 was about.

## 5.27 Browser support, and what Windows 7 means for this app

Staff laptops running Windows 7 top out at **Chrome 109** — Google ended Windows 7
and 8 support after that release, in January 2023. Tailwind CSS v4, which this
app is built on, states a minimum of **Chrome 111**. That gap was checked against
the actual compiled output rather than assumed, and the app is usable on 109:

* Every `color-mix()` rule Tailwind emits is wrapped in `@supports (color:
  color-mix(in lab, red, red))`, so Chrome 109 skips those blocks instead of
  choking on them. Three utilities lose their colour as a result — a translucent
  surface background, one focus-ring tint, and the placeholder text colour. All
  cosmetic.
* Nothing else in the compiled CSS is out of reach: `@property` (Chrome 85),
  cascade layers (99), `:where()` (88), `:has()` (105) and logical padding (87)
  are all supported. There is no `oklch()`, no `@container`, no
  `@starting-style`, no `field-sizing`, no `text-wrap: balance`.
* The JavaScript is clear too. `Object.groupBy` and `Promise.withResolvers`
  appear in the build, but only inside Next.js's `nomodule` polyfill bundle,
  which Chrome 109 never loads; no application code calls them. The one recent
  API we use ourselves is `Array.prototype.at()`, Chrome 92.

**The real Windows 7 constraint is WhatsApp, not the app.** There is no WhatsApp
desktop client for Windows 7 — it requires Windows 10 or newer. Those machines
can only use WhatsApp Web, which is why the reminder route defaults to it (5.28)
and why the desktop option is a setting rather than the default.

Two things follow that are worth stating rather than discovering later. Chrome
109 has received no security updates since January 2023, and this application
holds tenant names, phone numbers and identity documents — so the browser, not
the app, is the weakest part of that chain on those machines. And no automated
test covers Chrome 109; the analysis above is of the compiled output, so if the
Tailwind major version ever moves, this needs redoing rather than assuming.

## 5.28 How a reminder opens is a per-BROWSER setting

`Settings → Sending reminders` chooses between WhatsApp Web and the WhatsApp
desktop app, and the choice is kept in that browser's local storage rather than
against the account. This is deliberate: the right answer depends on what is
installed on the machine in front of the user, staff share logins in practice,
and a Windows 7 laptop and a new Mac need different answers to the same
question. An account-level setting would be wrong for somebody every time.

The default is WhatsApp Web. Choosing the desktop app on a machine that does not
have it makes the Message button appear to do nothing, because an unregistered
URL scheme is ignored silently by the browser — so the setting says so in the
hint rather than leaving it to be found out.

Reminders always skip `wa.me`, which is a redirect page with a "Continue to
Chat" step, and go to the conversation directly. On a phone they deep-link to
the installed app regardless of this setting.

**How a reminder opens is one of four routes, chosen in Settings, and only two
of them keep the tab count under control.**

    web-new-tab    a new tab each time. The default, and fine for one or two.
    web-same-tab   this tab goes to WhatsApp; Back returns. Exactly one tab.
    copy           copies the message, opens nothing. Zero tabs, ever.
    app            the desktop app. No tab, but needs Windows 10 or a Mac.

**A page cannot find a tab it did not open, and this is not a gap to be closed
later.** Browsers expose no API for listing, searching or attaching to open
tabs — by URL, by title or otherwise — because a page that could see your other
tabs could see where you bank. Only a browser extension can, through
`chrome.tabs`.

The one handle a page does get is on a window it opened itself, and that is
severed the moment the destination sends `Cross-Origin-Opener-Policy`. Measured
in Chromium against a local server sending each header:

    no COOP              1st=opened 2nd=reused 3rd=reused  tabs=1
    COOP: same-origin    1st=opened 2nd=opened 3rd=opened  tabs=3

WhatsApp Web behaves as the second row — reuse was implemented, tested in the
field, and a new tab appeared every time. The attempt is still made on
`web-new-tab`, because it costs nothing and would be correct if that ever
changed, but it is not promised in the interface. The routes that guarantee one
tab do it by never asking for a second, which is the only guarantee available.

Three failed approaches are recorded here so they are not tried a fourth time: a
named `window.open` target (severed), a held window handle (severed), and
detecting the desktop app by watching for a focus change (undetectable in both
directions — see 5.28's history).

## 5.29 Chasing many tenants: a place-marker, not a record

`Chase all N` on the follow-up list queues everybody currently listed, in the
order shown, and steps through them one at a time — each with their own figures
and their own pre-filled message. It removes the round trips, which is where the
time actually went; the sending itself was never the slow part.

**Nothing is written to the database.** The queue is a list of lease ids and a
position, held in that tab's `sessionStorage`, and it is gone when the tab
closes. That is deliberate: a stored record of who was reminded and when is the
beginning of the reminder cycles Section 11 rules out. This is a place-marker
for one sitting, in one tab, and two windows can work different lists without
fighting over one position.

The position advances only once WhatsApp has actually opened. `openWhatsApp`
returns false when the browser blocks the popup, and advancing then would skip
somebody who was never messaged — the one failure in this flow that costs money
rather than time. The screen also re-reads the position on `pageshow` as well as
on mount, which covers the user who leaves to log a payment and comes back to a
page restored from the back/forward cache, where effects do not re-run.

The app cannot know whether a message was actually SENT — only that WhatsApp was
opened. So the counter reflects tenants stepped past, not messages delivered,
and `Skip` and `Back one` are there because that distinction is real.

## 5.30 The 9 August audit: what was fixed, and what was deliberately left

Fixed: the electricity constraint now says `NOT VALID` as its own notice already
promised (it would have aborted the deploy on ordinary imported meter cycles,
taking migrations 500-700 with it); reopening a lease clears the stale
`end_date` that was silently stopping all further billing; the renewal branch in
generation and health reaches back twelve months so a missed night can still be
healed; renewal no longer resurrects charges that finished under their own terms;
default table privileges are revoked so a future table cannot ship open;
`normaliseIndianPhone` no longer reads a stray-plus Indian mobile as Iranian;
the two forms with no double-submit guard have one; the export is bounded and
its month validated; `unsafe-eval` is out of the production CSP; and
`.env.example` is committable.

**Deferred at first, then done — 10 August, in `20260808000900`.**

*A7 — five attribution triggers exempted the service key.* Deferred on the
grounds that making the guard bite might put the document upload route behind
something untraced. Half of that was right and half was laziness, so both halves
were checked rather than assumed. It IS more than the one-line predicate swap it
looked like: `request_role_name()` being non-null does not by itself refuse
service_role, because the next line waves through anyone whose `auth.uid()` is
null — which service_role always is. Both lines had to move. And the upload route
was never at risk: it writes `documents`, guarded by
`enforce_document_update_column_scope`, not by this. The five tables carrying
`enforce_actor_column` are `tenants`, `lease_charges`, `lease_parties`,
`electricity_readings` and `deposit_entries`, and every `createAdminClient` call
site was traced — they touch `documents`, `profiles` and the `generate_rent_dues`
RPC, none of which is one of the five.

*A9 — first-partial-month FIFO inversion.* Fixed, and it is not entangled with
the proration decision after all: clamping a due date to the tenancy only stops a
date being earlier than the agreement it belongs to. It gives away nothing and
charges nothing extra, which is what proration would have to decide. The first
attempt broke `04_electricity_test` with a not-null violation — a plpgsql
`SELECT INTO` matching no row assigns NULL rather than leaving the variable
alone, so the `start_date is not null` filter nulled the due date instead of
skipping the clamp. The shipped version wraps it in `coalesce` with no filter,
since `greatest()` already ignores a null argument.

*The `?drive_warning=` free text*, introduced by the previous round's own Drive
warning work, is now a code — `src/lib/drive-warning.ts` maps
`'link' | 'reconnect' | 'later'` to wording and returns null for anything
unrecognised, so attacker-chosen text cannot reach a trusted banner. Also done in
the same pass: `import 'server-only'` on `drive.ts` (with a Vitest alias stub in
`src/test/server-only-stub.ts`) and the `propertys/createDriveFolder` log-tag
typo.

**Left deliberately, with reasons.**

*A13 — a preset `?unitId` outside a truncated picker is dropped.* The preset case
is patched so the notice's own advice works. The general fix is the filterable
combobox the audit also recommends, not more patching of the truncation — only
reachable above 1000 units.

*A12 — five high-severity advisories reachable only through a Next 16 upgrade.*
A breaking major version is not a ship-day change. Tracked, not done.

*The S4 sweep* — audit rows for `property_assignments` carrying `entity_id =
null`, the three coexisting "is this a person" predicates, magic-byte checks that
accept any RIFF container, four-hex error references colliding at scale — all
real, none load-bearing before launch. The admin client now has the `server-only`
build guard as well as `drive.ts`.
