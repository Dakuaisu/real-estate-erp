'use client';

import Link from 'next/link';
import { usePathname, useRouter } from 'next/navigation';
import { createContext, useContext, useState, type ReactNode } from 'react';
import { createClient } from '@/lib/supabase/client';
import { ROLE_LABELS, type AppRole } from '@/lib/types';

/**
 * Application shell — three deliberate layouts, not one layout with breakpoints
 * bolted on:
 *
 *   < 768px   bottom navigation, single column, touch density. Field work.
 *   768–1023  bottom nav gives way to a top bar with inline navigation. A tablet
 *             cannot carry a sidebar and a side panel at once, so it gets the
 *             wider content grid but keeps a single main column on detail pages.
 *   ≥ 1024px  persistent left sidebar and a full-width workspace. Office work.
 *
 * Role-based navigation is unchanged: Staff is owner_admin only, exactly as before.
 */

type NavItem = {
  href: string;
  label: string;
  roles?: AppRole[];
  /**
   * Kept out of the mobile bottom bar, which has room for five items and is
   * for work, not configuration. Settings reaches mobile through the account
   * row in the top bar instead.
   */
  primary?: false;
};

const NAV: NavItem[] = [
  { href: '/', label: 'Follow up today' },
  { href: '/upcoming', label: 'Coming up' },
  { href: '/properties', label: 'Properties' },
  { href: '/tenants', label: 'Tenants' },
  { href: '/users', label: 'Staff', roles: ['owner_admin'] },
  { href: '/settings', label: 'Settings', primary: false },
];

/** Bottom nav has less room, so the home item gets its short name there. */
const SHORT_LABELS: Record<string, string> = { '/': 'Follow up' };

const RoleContext = createContext<AppRole | null>(null);
const UserIdContext = createContext<string | null>(null);

/**
 * The signed-in user's id.
 *
 * Separate from useRole() on purpose. The role hooks below mirror role-level
 * policies and are deliberately role-ONLY — they are shared with the property
 * screens, and widening one to carry per-record scope would change behaviour
 * somewhere nobody was looking. Some policies are not role-level though:
 * tenants_update is `created_by = auth.uid() or can_access_tenant(id)`, and the
 * first half cannot be evaluated without knowing who is asking.
 *
 * Same caveat as useRole(): presentation only. Hiding a control is not access
 * control, and every write it guards is independently judged by RLS.
 */
export function useUserId(): string {
  const id = useContext(UserIdContext);
  if (!id) throw new Error('useUserId must be used inside AppShell.');
  return id;
}

/**
 * The signed-in user's role, for deciding which controls to render.
 *
 * This is for presentation only. Hiding a button is not access control — every
 * write it guards is independently denied by RLS for a user who should not have
 * it (see supabase/tests/02_rls_test.sql).
 */
export function useRole(): AppRole {
  const role = useContext(RoleContext);
  if (!role) throw new Error('useRole must be used inside AppShell.');
  return role;
}

export function useIsOwnerAdmin(): boolean {
  return useRole() === 'owner_admin';
}

/**
 * The accountant role has portfolio-wide visibility but no write access, so
 * offering them a Log payment button would only ever produce a permission
 * error. Matches the payments_insert policy.
 */
export function useCanLogPayments(): boolean {
  const role = useRole();
  return role === 'owner_admin' || role === 'property_manager';
}

/** Matches the documents_insert policy — same two roles. */
export function useCanUploadDocuments(): boolean {
  const role = useRole();
  return role === 'owner_admin' || role === 'property_manager';
}

/**
 * May add units, tenants and leases, and edit lease terms.
 *
 * A property_manager can do all of this within the properties assigned to them;
 * the database decides which those are, and a manager who tries it on someone
 * else's property is refused. This hook only answers "is it worth showing the
 * button at all", which is false for the accountant, whose access is read-only.
 *
 * Matches units_insert, tenants_insert, leases_insert and leases_update.
 */
export function useCanManagePortfolio(): boolean {
  const role = useRole();
  return role === 'owner_admin' || role === 'property_manager';
}

/** Matches electricity_readings_insert — same two roles as logging a payment. */
export function useCanRecordReadings(): boolean {
  const role = useRole();
  return role === 'owner_admin' || role === 'property_manager';
}

/**
 * May tick a rent month as received.
 *
 * Deliberately its own hook rather than a reuse of useCanLogPayments, even
 * though the two roles are identical today. They answer to different rules —
 * payments to payments_insert, this to enforce_rent_period_scope — and the tick
 * has a restriction payments do not: un-ticking is owner-only, because it erases
 * a record of somebody saying the money arrived. Sharing a hook would make the
 * next change to either rule silently wrong in the other place.
 *
 * The accountant is excluded here for the usual reason: portfolio-wide sight,
 * no writes, so the button would only ever produce a permission error.
 */
export function useCanTickRent(): boolean {
  const role = useRole();
  return role === 'owner_admin' || role === 'property_manager';
}

function isActive(pathname: string, href: string) {
  return href === '/' ? pathname === '/' : pathname === href || pathname.startsWith(`${href}/`);
}

function initials(name: string) {
  return name
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((part) => part[0]?.toUpperCase() ?? '')
    .join('');
}

export function AppShell({
  role,
  name,
  userId,
  children,
}: {
  role: AppRole;
  name: string;
  userId: string;
  children: ReactNode;
}) {
  const pathname = usePathname();
  const router = useRouter();
  const [signingOut, setSigningOut] = useState(false);

  const items = NAV.filter((item) => !item.roles || item.roles.includes(role));
  // The bottom bar divides its width evenly, so a sixth item makes every label
  // too narrow to read. Configuration is the one that gives way.
  const bottomItems = items.filter((item) => item.primary !== false);

  async function signOut() {
    setSigningOut(true);
    await createClient().auth.signOut();
    router.replace('/login');
  }

  return (
    <RoleContext.Provider value={role}>
      <UserIdContext.Provider value={userId}>
      <a href="#main" className="skip-link">
        Skip to content
      </a>

      <div className="min-h-dvh lg:grid lg:grid-cols-[16rem_minmax(0,1fr)] print:!block">
        <Sidebar
          items={items}
          pathname={pathname}
          name={name}
          role={role}
          signingOut={signingOut}
          onSignOut={signOut}
        />

        <div className="flex min-h-dvh flex-col">
          <TopBar
            items={items}
            pathname={pathname}
            name={name}
            role={role}
            signingOut={signingOut}
            onSignOut={signOut}
          />

          <main id="main" className="pb-nav flex-1 px-4 pt-5 md:px-6 md:pt-7 lg:px-10 lg:pt-8">
            <div className="mx-auto w-full max-w-[1400px]">{children}</div>
          </main>
        </div>

        <BottomNav items={bottomItems} pathname={pathname} />
      </div>
      </UserIdContext.Provider>
    </RoleContext.Provider>
  );
}

/* ---------------------------------------------------------------------------
 * Desktop: persistent sidebar
 * ------------------------------------------------------------------------ */

function Sidebar({
  items,
  pathname,
  name,
  role,
  signingOut,
  onSignOut,
}: {
  items: NavItem[];
  pathname: string;
  name: string;
  role: AppRole;
  signingOut: boolean;
  onSignOut: () => void;
}) {
  return (
    <aside
      aria-label="Sidebar"
      className="hidden lg:sticky lg:top-0 lg:flex lg:h-dvh lg:flex-col lg:border-r lg:border-line lg:bg-surface"
    >
      <div className="px-5 py-5">
        <Link href="/" className="block rounded-sm">
          <span className="block text-[0.9375rem] font-semibold tracking-tight text-ink">
            Rent Collections
          </span>
          <span className="mt-0.5 block text-xs text-ink-subtle">Property operations</span>
        </Link>
      </div>

      <nav aria-label="Main" className="flex-1 px-3">
        <ul className="space-y-0.5">
          {items.map((item) => {
            const active = isActive(pathname, item.href);
            return (
              <li key={item.href}>
                <Link
                  href={item.href}
                  aria-current={active ? 'page' : undefined}
                  className={`flex min-h-9 items-center rounded-control px-3 py-2 text-sm transition-colors ${
                    active
                      ? 'bg-accent-soft font-semibold text-accent'
                      : 'font-medium text-ink-muted hover:bg-sunken hover:text-ink'
                  }`}
                >
                  {item.label}
                </Link>
              </li>
            );
          })}
        </ul>
      </nav>

      <div className="border-t border-line p-3">
        <div className="flex items-center gap-3 rounded-control px-2 py-2">
          <span
            aria-hidden
            className="grid size-8 shrink-0 place-items-center rounded-full bg-accent-soft text-xs font-semibold text-accent"
          >
            {initials(name)}
          </span>
          <span className="min-w-0 flex-1">
            <span className="block truncate text-sm font-medium text-ink">{name}</span>
            <span className="block truncate text-xs text-ink-subtle">{ROLE_LABELS[role]}</span>
          </span>
        </div>
        <button
          type="button"
          onClick={onSignOut}
          disabled={signingOut}
          className="mt-1 flex min-h-9 w-full items-center rounded-control px-3 py-2 text-sm font-medium text-ink-muted transition-colors hover:bg-sunken hover:text-ink disabled:opacity-50"
        >
          {signingOut ? 'Signing out…' : 'Sign out'}
        </button>
      </div>
    </aside>
  );
}

/* ---------------------------------------------------------------------------
 * Mobile and tablet: top bar
 * ------------------------------------------------------------------------ */

function TopBar({
  items,
  pathname,
  name,
  role,
  signingOut,
  onSignOut,
}: {
  items: NavItem[];
  pathname: string;
  name: string;
  role: AppRole;
  signingOut: boolean;
  onSignOut: () => void;
}) {
  return (
    <header className="sticky top-0 z-20 border-b border-line bg-surface/95 backdrop-blur lg:hidden">
      <div className="flex items-center justify-between gap-3 px-4 py-2.5 md:px-6">
        <div className="flex min-w-0 items-center gap-3">
          <span
            aria-hidden
            className="grid size-9 shrink-0 place-items-center rounded-full bg-accent-soft text-xs font-semibold text-accent"
          >
            {initials(name)}
          </span>
          <span className="min-w-0">
            <span className="block truncate text-sm font-semibold text-ink">{name}</span>
            <span className="block truncate text-xs text-ink-subtle">{ROLE_LABELS[role]}</span>
          </span>
        </div>

        {/*
          Settings is in the sidebar on a desktop and in the tablet nav below,
          but a phone has neither — its navigation is the bottom bar, which
          Settings is deliberately kept out of. Without this it would be
          unreachable on a phone entirely, which is where the field staff who
          most need to change it actually are.
        */}
        <Link
          href="/settings"
          aria-label="Settings"
          className="min-h-11 shrink-0 rounded-control px-3 text-sm font-medium text-ink-muted transition-colors hover:bg-sunken hover:text-ink md:hidden"
        >
          Settings
        </Link>

        <button
          type="button"
          onClick={onSignOut}
          disabled={signingOut}
          className="min-h-11 shrink-0 rounded-control px-3 text-sm font-medium text-ink-muted transition-colors hover:bg-sunken hover:text-ink disabled:opacity-50 md:min-h-9"
        >
          {signingOut ? 'Signing out…' : 'Sign out'}
        </button>
      </div>

      {/* Tablet keeps navigation up here; mobile uses the bottom bar instead. */}
      <nav aria-label="Main" className="hidden border-t border-line px-4 md:block md:px-6 lg:hidden">
        <ul className="-mb-px flex gap-1 overflow-x-auto">
          {items.map((item) => {
            const active = isActive(pathname, item.href);
            return (
              <li key={item.href}>
                <Link
                  href={item.href}
                  aria-current={active ? 'page' : undefined}
                  className={`flex min-h-10 items-center whitespace-nowrap border-b-2 px-3 text-sm transition-colors ${
                    active
                      ? 'border-accent font-semibold text-accent'
                      : 'border-transparent font-medium text-ink-muted hover:text-ink'
                  }`}
                >
                  {item.label}
                </Link>
              </li>
            );
          })}
        </ul>
      </nav>
    </header>
  );
}

/* ---------------------------------------------------------------------------
 * Mobile: bottom navigation
 * ------------------------------------------------------------------------ */

/**
 * The primary navigation on a phone — the only way to the other four screens
 * below 768px, and therefore not the place for decorative text. The inactive
 * labels are ink-muted rather than ink-subtle: 12px at 3.25:1 is legible on a
 * desk and is not legible on a doorstep in sunlight, and a tab you cannot read
 * is a screen you do not go to. See the note by the tokens in globals.css.
 */
function BottomNav({ items, pathname }: { items: NavItem[]; pathname: string }) {
  return (
    <nav
      aria-label="Main"
      className="pb-safe fixed inset-x-0 bottom-0 z-30 border-t border-line bg-surface md:hidden"
    >
      <ul className="flex">
        {items.map((item) => {
          const active = isActive(pathname, item.href);
          return (
            <li key={item.href} className="flex-1">
              <Link
                href={item.href}
                aria-current={active ? 'page' : undefined}
                className={`flex flex-col items-center justify-center gap-1 px-1 pb-2 pt-2 text-xs font-semibold ${
                  active ? 'text-accent' : 'text-ink-muted'
                }`}
                style={{ minHeight: 'var(--app-bottom-nav)' }}
              >
                <span
                  aria-hidden
                  className={`h-0.5 w-7 rounded-full ${active ? 'bg-accent' : 'bg-transparent'}`}
                />
                <span className="text-center leading-tight">
                  {SHORT_LABELS[item.href] ?? item.label}
                </span>
              </Link>
            </li>
          );
        })}
      </ul>
    </nav>
  );
}
