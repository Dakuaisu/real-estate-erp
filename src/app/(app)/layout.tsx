import { redirect } from 'next/navigation';
import { AppShell } from '@/components/AppShell';
import { QueryProvider } from '@/components/QueryProvider';
import { SignOutOnly } from '@/components/SignOutOnly';
import { Card, buttonClass } from '@/components/ui';
import { logUnmapped, mapDbError } from '@/lib/errors';
import { createServerSupabase } from '@/lib/supabase/server';
import type { AppRole } from '@/lib/types';

/**
 * Authenticated shell. The role comes from the caller's own profile row, which is
 * all RLS lets them read.
 *
 * Note this is presentation only — it picks which nav items to show. What the
 * user can actually read or write is decided by RLS in the database.
 */
export default async function AppLayout({ children }: { children: React.ReactNode }) {
  const supabase = await createServerSupabase();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) redirect('/login');

  const { data: profile, error: profileError } = await supabase
    .from('profiles')
    .select('name, role')
    .eq('id', user.id)
    .maybeSingle();

  /*
   * A failed read is not a missing profile. Same shape as the guard in
   * properties/[id]/page.tsx — "A failed read is not a missing property" — and
   * the consequence here is the worst of the set, because the branch below does
   * not merely show an empty screen: it tells a fully provisioned manager that
   * the office never gave them access, and the only button on it signs them out.
   * One dropped request and the advice was to throw away the session that was
   * working, on the screen with the least information in the app.
   *
   * Nothing to refetch in place — this is a Server Component, so the only retry
   * available is another request for this URL. An empty href is exactly that: it
   * resolves to the current URL, so the retry lands where the user already was
   * instead of on the home screen, and it still works when the home screen IS
   * where they are (a <Link href="/"> there is a no-op). A plain anchor rather
   * than next/link because this has to be a fresh document request, not a
   * client-side navigation that could be answered from the router cache holding
   * this very failure.
   */
  if (profileError) {
    /*
     * The detail only if the mapping recognises it. "Could not reach the server.
     * Check your connection and try again." is the likeliest cause here by a
     * distance and is worth saying; anything unrecognised is raw Postgres text
     * naming tables and constraints, which goes to the server log instead —
     * server-side callers log through logUnmapped, per lib/errors.
     */
    const detail = mapDbError(profileError.message);
    if (!detail) logUnmapped('(app)/layout profile', profileError.message);

    return (
      <Standalone title="Could not load your account">
        <p className="mt-2 text-[0.9375rem] text-ink-muted">
          Your sign-in worked, but your account details could not be read just now. This is not a
          problem with your access.
        </p>
        {detail ? <p className="mt-2 text-sm text-ink-subtle">{detail}</p> : null}
        <div className="mt-6">
          <a href="" className={buttonClass()}>
            Try again
          </a>
        </div>
      </Standalone>
    );
  }

  // Signed in, and the read succeeded: there genuinely is no profile row yet —
  // the account exists in auth but has not been given a role. Everything would
  // read as empty, so say so plainly instead of showing a bare screen.
  if (!profile) {
    return (
      <Standalone title="Your access is not set up yet">
        <p className="mt-2 text-[0.9375rem] text-ink-muted">
          Your sign-in worked, but the office still needs to give your account access. Please ask
          them to add you, then sign in again.
        </p>
        <div className="mt-6">
          <SignOutOnly />
        </div>
      </Standalone>
    );
  }

  return (
    <QueryProvider>
      <AppShell role={profile.role as AppRole} name={profile.name} userId={user.id}>
        {children}
      </AppShell>
    </QueryProvider>
  );
}

/**
 * The two states that have no AppShell to sit in — there is no role yet to build
 * a nav from. One card, centred, and whatever the state can honestly offer.
 */
function Standalone({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <div className="mx-auto flex min-h-dvh w-full max-w-lg items-center px-4 py-10">
      <Card className="w-full p-6 md:p-8">
        <h1 className="text-xl font-semibold tracking-tight text-ink">{title}</h1>
        {children}
      </Card>
    </div>
  );
}
