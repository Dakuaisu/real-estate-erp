// Shared types mirroring the database schema (supabase/migrations).
// Hand-written rather than generated so the repo has no codegen step.

export type AppRole = 'owner_admin' | 'accountant' | 'property_manager';
export type PropertyType = 'residential' | 'commercial' | 'industrial';
export type LeaseStatus = 'active' | 'ended';
export type DocumentEntityType = 'property' | 'tenant';
export type PeriodStatus = 'paid' | 'partially_paid' | 'unpaid';
/** What a rent_dues row is owed for. Settled in this order within a month. */
export type DueKind = 'rent' | 'electricity' | 'charge';

export const DUE_KIND_LABELS: Record<DueKind, string> = {
  rent: 'Rent',
  electricity: 'Electricity',
  charge: 'Charge',
};

export type RenewalStatus =
  | 'not_started'
  | 'in_discussion'
  | 'renewed'
  | 'not_renewing'
  | 'terminated';

export const RENEWAL_STATUS_LABELS: Record<RenewalStatus, string> = {
  not_started: 'Not discussed yet',
  in_discussion: 'Being discussed',
  renewed: 'Renewed',
  not_renewing: 'Not renewing',
  terminated: 'Terminated early',
};

export type RegistrationStatus = 'not_required' | 'pending' | 'registered';

export const REGISTRATION_STATUS_LABELS: Record<RegistrationStatus, string> = {
  not_required: 'Not required',
  pending: 'Not registered yet',
  registered: 'Registered',
};

/** Who carries a cost — stamp duty, brokerage, utilities. */
export type PaidBy = 'landlord' | 'tenant' | 'shared';

export const PAID_BY_LABELS: Record<PaidBy, string> = {
  landlord: 'Landlord',
  tenant: 'Tenant',
  shared: 'Shared',
};

/** The unit states someone sets deliberately. Occupancy is derived, not stored. */
export type UnitAvailability =
  | 'available'
  | 'under_maintenance'
  | 'blocked'
  | 'reserved'
  | 'unavailable';

export const UNIT_AVAILABILITY_LABELS: Record<UnitAvailability, string> = {
  available: 'Available',
  under_maintenance: 'Under maintenance',
  blocked: 'Blocked',
  reserved: 'Reserved',
  unavailable: 'Unavailable',
};

/** What get_unit_directory() reports: the stored states plus the derived ones. */
export type UnitStatus = UnitAvailability | 'vacant' | 'occupied' | 'notice_period';

export const UNIT_STATUS_LABELS: Record<UnitStatus, string> = {
  ...UNIT_AVAILABILITY_LABELS,
  vacant: 'Vacant',
  occupied: 'Occupied',
  notice_period: 'On notice',
};

export type LeasePartyRole =
  | 'co_lessee'
  | 'occupant'
  | 'guarantor'
  | 'co_owner'
  | 'authorized_contact';

export const LEASE_PARTY_ROLE_LABELS: Record<LeasePartyRole, string> = {
  co_lessee: 'Co-lessee',
  occupant: 'Occupant',
  guarantor: 'Guarantor',
  co_owner: 'Co-owner',
  authorized_contact: 'Authorised contact',
};

export type DepositEntryKind = 'received' | 'deduction' | 'refund' | 'adjustment';

export const DEPOSIT_ENTRY_KIND_LABELS: Record<DepositEntryKind, string> = {
  received: 'Received',
  deduction: 'Deducted',
  refund: 'Refunded',
  adjustment: 'Adjustment',
};

export type DepositStatus = 'not_received' | 'part_received' | 'held' | 'settled';

export const DEPOSIT_STATUS_LABELS: Record<DepositStatus, string> = {
  not_received: 'Not received',
  part_received: 'Part received',
  held: 'Held',
  settled: 'Settled',
};

export type ChargeCategory =
  | 'cam'
  | 'parking'
  | 'maintenance'
  | 'amenities'
  | 'utility'
  | 'brokerage'
  | 'other';

export const CHARGE_CATEGORY_LABELS: Record<ChargeCategory, string> = {
  cam: 'CAM',
  parking: 'Parking',
  maintenance: 'Maintenance',
  amenities: 'Amenities',
  utility: 'Utility',
  brokerage: 'Brokerage',
  other: 'Other',
};

export const ROLE_LABELS: Record<AppRole, string> = {
  owner_admin: 'Owner / Admin',
  accountant: 'Accountant',
  property_manager: 'Property manager',
};

export const PROPERTY_TYPE_LABELS: Record<PropertyType, string> = {
  residential: 'Residential',
  commercial: 'Commercial',
  industrial: 'Industrial',
};

/** Payment modes offered in the Log payment form. Stored as free text. */
export const PAYMENT_MODES = ['Cash', 'Bank transfer', 'UPI', 'Cheque', 'Other'] as const;

export type Profile = {
  id: string;
  role: AppRole;
  name: string;
  phone: string | null;
  email: string | null;
  created_at: string;
  /**
   * When access was withdrawn. Non-null and current_app_role() returns NULL, so
   * every policy denies this user on their next statement rather than waiting
   * for their access token to expire (20260804000700).
   */
  access_revoked_at?: string | null;
};

export type Property = {
  id: string;
  name: string;
  type: PropertyType;
  address: string | null;
  type_specific_fields: Record<string, unknown>;
  // The building's default price per electricity unit
  // (20260816000100_property_electricity_rate.sql). NULL means this building is
  // not sub-metered. Every query that reads a Property must select it: the
  // detail page and the edit page share one cache entry, so a row fetched
  // without it would seed the edit form blank and a save would clear the rate
  // for the whole building.
  electricity_rate: number | null;
  drive_folder_id: string | null;
  created_at: string;
};

export type Unit = {
  id: string;
  property_id: string;
  label: string;
  /** Only the deliberate states. Vacant/occupied/on notice come from the leases. */
  availability: UnitAvailability;
  availability_note: string | null;
  created_at: string;
};

/** One row of get_unit_directory(). `status` merges stored and derived state. */
export type UnitDirectoryRow = {
  unit_id: string;
  unit_label: string;
  property_id: string;
  property_name: string;
  availability: UnitAvailability;
  availability_note: string | null;
  status: UnitStatus;
  lease_id: string | null;
  tenant_id: string | null;
  tenant_name: string | null;
  lease_start_date: string | null;
  lease_end_date: string | null;
  notice_given_on: string | null;
  total_outstanding: number;
  unpaid_rent_count: number;
};

export type Tenant = {
  id: string;
  name: string;
  phone: string;
  email: string | null;
  drive_folder_id: string | null;
  /** Who added the tenant. Lets a manager see one they created before any lease exists. */
  created_by: string | null;
  created_at: string;
};

export type Lease = {
  id: string;
  unit_id: string;
  tenant_id: string;
  due_day: number;
  escalation_terms: Record<string, unknown> | null;
  /** The AGREED deposit. What is actually held comes from the deposit ledger. */
  deposit: number | null;
  /** Price per electricity unit. null means this lease is not sub-metered. */
  electricity_rate: number | null;
  expected_payment_date: string | null;
  status: LeaseStatus;

  // The term. Nulls mean unbounded that way, and a lease with no dates behaves
  // exactly as it did before these fields existed.
  start_date: string | null;
  end_date: string | null;
  possession_date: string | null;
  handover_date: string | null;
  notice_period_days: number | null;
  lock_in_months: number | null;
  /** When notice was actually served — an event, not the agreed notice length. */
  notice_given_on: string | null;

  // The ending, and what replaced it.
  renewal_status: RenewalStatus;
  renewal_date: string | null;
  termination_reason: string | null;
  renewed_from_lease_id: string | null;

  registration_status: RegistrationStatus;
  registration_number: string | null;
  registration_date: string | null;
  stamp_duty_paid_by: PaidBy | null;
  utilities_paid_by: PaidBy | null;
  brokerage_amount: number | null;
  brokerage_paid_by: PaidBy | null;
  parking_slots: number | null;

  created_at: string;
};

/** A recurring charge rule. One-off charges have no rule — they are a due row. */
export type LeaseCharge = {
  id: string;
  lease_id: string;
  name: string;
  category: ChargeCategory;
  amount: number;
  start_month: string;
  end_month: string | null;
  active: boolean;
  note: string | null;
  created_by: string | null;
  created_at: string;
};

export type LeaseParty = {
  id: string;
  lease_id: string;
  role: LeasePartyRole;
  name: string;
  phone: string | null;
  email: string | null;
  id_proof_type: string | null;
  id_proof_number: string | null;
  note: string | null;
  created_by: string | null;
  created_at: string;
};

export type DepositEntry = {
  id: string;
  kind: DepositEntryKind;
  amount: number;
  occurred_on: string;
  reason: string | null;
  mode: string | null;
  recorded_at: string;
};

/** Return shape of get_lease_deposit(). Every figure is derived from the entries. */
export type LeaseDeposit = {
  lease_id: string;
  agreed: number | null;
  received: number;
  deducted: number;
  refunded: number;
  adjusted: number;
  held: number;
  shortfall: number | null;
  refund_date: string | null;
  status: DepositStatus;
  entries: DepositEntry[];
  /**
   * Present when the deposit arrives inside get_lease_page(), which caps the
   * entries it sends. Every figure above is still computed over all of them.
   */
  entries_total?: number;
  entries_omitted?: number;
};

/** One agreement in a unit's history, as returned inside get_lease_page(). */
export type AgreementHistoryRow = {
  id: string;
  start_date: string | null;
  end_date: string | null;
  status: LeaseStatus;
  renewal_status: RenewalStatus;
  /**
   * Why the term stopped. Set automatically when a renewal starts before the old
   * agreement was due to finish — it is the only record of the date that was
   * originally agreed, because the end date itself is moved.
   */
  termination_reason: string | null;
  renewed_from_lease_id: string | null;
  tenants: { name: string } | null;
};

/** One lease as the tenant screen needs it: totals, not a per-period walk. */
export type TenantPageLease = {
  id: string;
  /**
   * Months whose rent is raised and unticked, oldest first (20260822000750).
   * The tenant screen's reminder names them; without it that message would quote
   * the electricity total alone to somebody months behind on rent.
   */
  unpaid_rent_months: string[];
  due_day: number;
  status: LeaseStatus;
  expected_payment_date: string | null;
  start_date: string | null;
  end_date: string | null;
  unit_label: string;
  property_id: string;
  property_name: string;
  total_outstanding: number;
  credit: number;
};

export type TenantPage = {
  tenant: Tenant;
  leases: TenantPageLease[];
  /**
   * Agreements on properties the caller does not manage. `leases` is RLS-scoped,
   * so without this the screen cannot tell "no agreements" from "none you can
   * see", and any total computed over `leases` is short by an unknown amount.
   */
  hidden_lease_count: number;
};

export type ExpiringKind =
  | 'lease_expiry'
  | 'notice_ending'
  | 'registration_pending'
  | 'document_expiry';

/** One row of get_expiring_soon(). days_remaining goes negative once overdue. */
export type ExpiringRow = {
  kind: ExpiringKind;
  entity_id: string;
  lease_id: string | null;
  title: string;
  detail: string | null;
  due_on: string | null;
  days_remaining: number | null;
  property_id: string | null;
  property_name: string | null;
  unit_label: string | null;
  tenant_name: string | null;
};

export type RentDue = {
  id: string;
  lease_id: string;
  period_start: string;
  period_end: string;
  due_date: string;
  amount: number;
  kind: DueKind;
  label: string | null;
  lease_charge_id: string | null;
  created_at: string;
};

/**
 * A month's opening and closing sub-meter readings. units_consumed and amount
 * are generated by the database from the readings, so they are read-only here.
 */
export type ElectricityReading = {
  id: string;
  lease_id: string;
  period_start: string;
  period_end: string;
  opening_reading: number;
  closing_reading: number;
  rate_per_unit: number;
  units_consumed: number;
  amount: number;
  note: string | null;
  recorded_by: string | null;
  recorded_at: string;
};

export type Payment = {
  id: string;
  lease_id: string;
  amount: number;
  paid_date: string;
  mode: string;
  logged_by: string | null;
  created_at: string;
};

export type ExpectedPaymentHistory = {
  id: string;
  lease_id: string;
  tenant_id: string;
  expected_date: string;
  balance_at_time: number;
  outcome: 'kept' | 'missed';
  resolved_at: string;
};

export type DocumentRow = {
  id: string;
  entity_type: DocumentEntityType;
  entity_id: string;
  drive_file_id: string;
  file_name: string;
  /** Optional. Drives the document side of the expiring list. */
  expires_on: string | null;
  uploaded_by: string | null;
  uploaded_at: string;
};

/** One period from get_lease_balance()'s breakdown. Status is always derived. */
export type LeaseBalancePeriod = {
  rent_due_id: string;
  kind: DueKind;
  /** What a charge line is called. NULL for rent and electricity. */
  label: string | null;
  period_start: string;
  period_end: string;
  due_date: string;
  amount: number;
  covered: number;
  outstanding: number;
  status: PeriodStatus;
  overdue: boolean;
  /** Present only on an electricity line, so the charge can be explained. */
  opening_reading: number | null;
  closing_reading: number | null;
  rate_per_unit: number | null;
  units_consumed: number | null;
};

/** Return shape of the get_lease_balance() RPC. */
export type LeaseBalance = {
  lease_id: string;
  as_of: string;
  lease_status: LeaseStatus;
  electricity_rate: number | null;
  total_due: number;
  total_paid: number;
  total_outstanding: number;
  /** Paid beyond everything currently due; absorbs the next period automatically. */
  credit: number;
  expected_payment_date: string | null;
  oldest_unpaid_due_date: string | null;
  periods: LeaseBalancePeriod[];
  /**
   * Ledger rows the server left out of `periods` to keep the response bounded.
   * Every total above is still computed across the whole history — only what was
   * sent is capped, and this is how the screen knows to say so.
   */
  periods_omitted?: number;
};

/** One row of the get_tenant_directory() RPC. Backs search and filtering. */
export type TenantDirectoryRow = {
  tenant_id: string;
  tenant_name: string;
  tenant_phone: string;
  tenant_email: string | null;
  drive_folder_id: string | null;
  created_at: string;
  lease_count: number;
  active_lease_count: number;
  property_ids: string[];
  property_names: string[];
  unit_labels: string[];
  total_outstanding: number;
  unpaid_rent_count: number;
  /**
   * Agreements this tenant holds on properties the caller does not manage.
   *
   * Every other figure on this row is RLS-scoped, so for a tenant leasing only
   * elsewhere they all come back zero — which reads as "no agreements, owes
   * nothing" and is false rather than merely incomplete. A count, not a flag:
   * a tenant may hold one agreement here and one under another manager, in
   * which case lease_count is non-zero AND the balance is short.
   */
  hidden_lease_count: number;
};

export type FollowUpReason =
  | 'expected_date_missed'
  | 'expected_date_today'
  | 'overdue_no_expected_date';

/** One row of the get_follow_up_today() RPC. */
/**
 * One month of rent on one lease (`public.rent_periods`).
 *
 * There is no amount. This system stopped holding what rent is worth on
 * 22 August (20260822000700) — a month is either ticked as received or it is
 * not. `note` is the one place a part payment can be written down, and it is a
 * memo: nothing sums it and no balance reads it.
 */
export type RentPeriod = {
  id: string;
  lease_id: string;
  period_start: string;
  period_end: string;
  due_date: string;
  /** NULL means outstanding. A timestamp is when somebody CLICKED, not when the money arrived. */
  settled_at: string | null;
  settled_by: string | null;
  note: string | null;
};

export type FollowUpRow = {
  lease_id: string;
  tenant_id: string;
  tenant_name: string;
  tenant_phone: string;
  property_id: string;
  property_name: string;
  unit_label: string;
  /**
   * The months whose rent nobody has ticked, oldest first, as period_start
   * dates. Replaced `rent_amount` in 20260822000500: rent is counted in months
   * because its value is no longer held here.
   */
  unpaid_rent_months: string[];
  /** Electricity and charges only. Rent is never part of this figure. */
  total_outstanding: number;
  /**
   * total_outstanding split by when it was raised. The two ALWAYS sum to it —
   * `period_start >= this month` against `period_start < this month`, so there
   * is no third bucket — and the reminder message relies on that: parts that do
   * not add up to the total read as a mistake to the tenant receiving them.
   */
  current_month_due: number;
  arrears_due: number;
  expected_payment_date: string | null;
  oldest_unpaid_due_date: string | null;
  urgency_date: string;
  days_late: number;
  lease_status: LeaseStatus;
  reason: FollowUpReason;
};

/**
 * One line of a property's collection sheet for a month (`get_property_month_sheet`).
 *
 * Every money and meter figure arrives as a string: PostgREST sends `numeric` as
 * text because it does not fit a JS number safely. Convert at the point of use
 * rather than trusting arithmetic on these.
 */
export type PropertyMonthRow = {
  unit_id: string;
  unit_label: string;
  tenant_name: string | null;
  tenant_phone: string | null;
  lease_id: string | null;
  opening_reading: string | null;
  closing_reading: string | null;
  units_consumed: string | null;
  rate_per_unit: string | null;
  electricity_amount: string | null;
  /**
   * Whether the month's rent has been ticked as received. NULL when no rent
   * month was raised for that unit.
   *
   * A boolean rather than a string, unlike every money column above it: this one
   * is not a numeric, so PostgREST sends it as a real JSON boolean
   * (20260822000700).
   */
  rent_received: boolean | null;
  other_charges: string;
  month_total: string;
  pending_before: string;
  total_due: string;
};

/** One line on a statement, in either mode. */
export type StatementLine = {
  rent_due_id: string;
  kind: DueKind;
  label: string | null;
  period_start: string;
  due_date: string;
  amount: string;
  covered: string;
  outstanding: string;
  /** Set on electricity lines, so a meter reading can be shown beside the figure. */
  opening_reading: string | null;
  closing_reading: string | null;
  units_consumed: string | null;
  rate_per_unit: string | null;
};

/** One agreement's share of a statement. */
export type StatementAgreement = {
  lease_id: string;
  unit_label: string | null;
  property_name: string | null;
  property_address: string | null;
  lease_status: 'active' | 'ended';
  /** What THIS statement shows for this agreement. */
  charged: string;
  still_due: string;
  due_date: string | null;
  /** Where the agreement stands overall, whichever mode is on. */
  outstanding: string;
  oldest_unpaid_due_date: string | null;
  /**
   * Paid in advance on THIS agreement. Reported, never deducted from another
   * agreement's arrears — see ASSUMPTIONS 3.14.
   */
  credit: string;
  lines: StatementLine[];
  rent_months: StatementRentMonth[];
};

/** A rent reminder's tenant-visible state, without a figure, note or staff attribution. */
export type StatementRentMonth = {
  period_start: string;
  due_date: string;
  received: boolean;
};

/**
 * A tenant statement (`get_tenant_statement`), in either mode.
 *
 * `month` is null for the whole account and a date for a single month. The two
 * totals are not interchangeable: `total_charged` is what the statement adds up
 * to, `total_outstanding` is what the tenant owes, and for anybody in arrears
 * they differ. The screen labels each accordingly.
 */
export type TenantStatement = {
  tenant_id: string;
  tenant_name: string;
  tenant_phone: string;
  as_of: string;
  month: string | null;
  agreements: StatementAgreement[];
  total_charged: string;
  total_still_due: string;
  /** Floored per agreement before summing, so a credit never cancels arrears. */
  total_outstanding: string;
  total_credit: string;
  oldest_unpaid_due_date: string | null;
  /**
   * Agreements on properties the reader does not manage. A statement is
   * deliberately scoped, but an EMPTY one must not be drawn as "paid everything
   * raised against them" when the money is simply somebody else's to see.
   */
  hidden_lease_count: number;
};

/* ---------------------------------------------------------------------------
 * Select options, built once.
 *
 * Every dropdown in the app is `Object.entries(SOME_LABELS).map(...)`, and
 * written inline that rebuilds the same constant array on every render of the
 * component holding it. Mostly that is invisible; in two places it is not.
 * UnitStatusControl is rendered once per unit and the unit list is rendered
 * twice — cards on a phone, a table on a desktop — so a 120-unit property was
 * rebuilding this array a few hundred times per render. The lease edit form
 * re-renders on every keystroke and holds three of them.
 *
 * Frozen so a call site cannot sort or splice a shared array by accident.
 * ------------------------------------------------------------------------- */
function options<T extends string>(labels: Record<T, string>): ReadonlyArray<readonly [T, string]> {
  return Object.freeze(Object.entries(labels) as [T, string][]);
}

export const RENEWAL_STATUS_OPTIONS = options(RENEWAL_STATUS_LABELS);
export const REGISTRATION_STATUS_OPTIONS = options(REGISTRATION_STATUS_LABELS);
export const PAID_BY_OPTIONS = options(PAID_BY_LABELS);
export const UNIT_AVAILABILITY_OPTIONS = options(UNIT_AVAILABILITY_LABELS);
export const LEASE_PARTY_ROLE_OPTIONS = options(LEASE_PARTY_ROLE_LABELS);
export const CHARGE_CATEGORY_OPTIONS = options(CHARGE_CATEGORY_LABELS);
