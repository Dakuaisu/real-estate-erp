/**
 * Query keys and cache policy for the whole app.
 *
 * Keys live in one place so that invalidating after a write is a matter of
 * naming what changed rather than remembering every screen that happens to show
 * it. `keys.lease(id)` is a prefix of `keys.leasePage(id)`, so invalidating the
 * lease invalidates everything hanging off it — which is what you want after
 * logging a payment.
 */
export const keys = {
  followUp: ['follow-up'] as const,
  /**
   * Every "Coming up" window at once. Anything that edits an end date, a notice
   * date, a registration status or a lock-in has to invalidate all of them, not
   * the one window that happens to be mounted.
   */
  upcomingAll: ['upcoming'] as const,
  upcoming: (withinDays: number) => ['upcoming', withinDays] as const,

  /*
   * A collection key is a PREFIX of the keys of the things in it. That is the
   * whole idea above, and it was quietly untrue here: the list was ['tenants']
   * while one tenant was ['tenant', id], so invalidating the directory after a
   * payment left the tenant's own screen showing the total from before it. The
   * money had moved, the list knew, and the detail page did not — for thirty
   * seconds, which is long enough to ring somebody about rent they have paid.
   *
   * Sharing the prefix costs almost nothing when it over-reaches: an invalidate
   * only refetches queries that are currently mounted, and marks the rest stale
   * for whenever they are next looked at.
   */
  properties: ['properties'] as const,
  property: (id: string) => ['properties', id] as const,
  propertyUnits: (id: string) => ['properties', id, 'units'] as const,

  tenants: ['tenants'] as const,
  tenant: (id: string) => ['tenants', id] as const,

  /*
   * Every lease branch at once. Needed by writes that move money on leases the
   * writer cannot name: "Raise it now" raises rent across the whole portfolio,
   * and correcting a tenant's phone number changes a field the lease page
   * carries. Both were reaching for `['lease']` as a bare literal, which is the
   * same thing said less clearly and with nothing to grep for.
   */
  leasesAll: ['lease'] as const,
  lease: (id: string) => ['lease', id] as const,
  leasePage: (id: string) => ['lease', id, 'page'] as const,
  /*
   * Hangs off the lease prefix on purpose, so anything that already invalidates
   * `keys.lease(id)` — renewing, ending, correcting the tenant — refreshes the
   * rent months too, exactly as the note at the top of this file describes.
   */
  rentPeriods: (id: string) => ['lease', id, 'rent-periods'] as const,

  staff: ['staff'] as const,
  documents: (entityType: string, entityId: string) =>
    ['documents', entityType, entityId] as const,

  /**
   * Every unit and every tenant, for the two pickers on "Start an agreement".
   * Its own key rather than reusing `properties`/`tenants`: those are the list
   * screens' shapes, and this is the only place that needs both together.
   */
  leaseFormOptions: ['lease-form-options'] as const,

  /**
   * Whether rent has actually been raised. Read by the home screen's notice and
   * by the home page itself, which holds its first paint until this has answered
   * so the banner cannot appear after the list and push it down.
   */
  rentGenerationHealth: ['rent-generation-health'] as const,
};

/**
 * How long a result is served without re-fetching.
 *
 * Thirty seconds, deliberately short. This is a collections tool used by several
 * people at once: two managers can be logging payments against the same building
 * while a third is looking at the follow-up list, and showing a stale balance
 * would have somebody chase money that has already arrived. Short enough that
 * nobody works from yesterday's figures; long enough that moving between screens
 * and back is instant.
 *
 * Anything a write touches is invalidated explicitly at the point of the write,
 * so this is the backstop, not the mechanism.
 */
export const STALE_MS = 30_000;

/**
 * How long an unused result is kept before being discarded. Five minutes: long
 * enough to cover going away to answer the phone and coming back.
 */
export const GC_MS = 5 * 60_000;

/**
 * Not everything goes stale at the same rate, and treating it as if it does
 * means either chasing money with old figures or refetching a building's address
 * every thirty seconds.
 *
 * The dividing line is whether a colleague could have changed it while you were
 * looking at it. Money can: two managers collect against the same building all
 * day. A property's name and address cannot, in any meaningful sense.
 */
export const STALE = {
  /** Balances, the follow-up list, anything with a rupee figure in it. */
  money: STALE_MS,
  /** Properties, units, staff, documents. Edited occasionally, by one person. */
  masterData: 5 * 60_000,
  /** Dates and expiries — they move once a day at most. */
  slow: 10 * 60_000,
} as const;

/**
 * The most rows any list asks for.
 *
 * There was not one .limit() or .range() call anywhere in this application, and
 * that is a correctness problem before it is a performance one. PostgREST
 * enforces its own max-rows cap — supabase/config.toml sets 1000 for local, and
 * the hosted project has its own setting — and when a query crosses it PostgREST
 * simply returns fewer rows. No error, no header the client reads, no sign on
 * screen. A portfolio that grew past the cap would quietly stop showing some of
 * its tenants, and the first person to notice would be the one who did not get
 * chased for rent.
 *
 * Asking for a number we chose makes the truncation OURS, and therefore
 * visible: a screen that gets back exactly this many rows knows it is looking at
 * a partial list and says so. It does not make the list complete — that is what
 * real pagination is for, when the numbers say it is needed — but it does mean
 * nobody is misled about what they are looking at.
 *
 * One caveat worth writing down: if the hosted max-rows is set LOWER than this,
 * the server truncates before we do and the notice will not fire. Check the
 * dashboard value and keep this at or below it.
 */
export const LIST_LIMIT = 1000;

/** Did a list come back at the limit, i.e. is there probably more of it? */
export function isTruncated(rows: { length: number } | null | undefined): boolean {
  return (rows?.length ?? 0) >= LIST_LIMIT;
}
