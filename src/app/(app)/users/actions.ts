'use server';

import { friendlyDbError, logUnmapped } from '@/lib/errors';
import { normaliseIndianPhone } from '@/lib/phone';
import { createAdminClient } from '@/lib/supabase/admin';
import { createServerSupabase } from '@/lib/supabase/server';
import type { AppRole } from '@/lib/types';

/**
 * User management (Build Spec Section 7.7). These are Server Actions because
 * creating and banning auth users requires SUPABASE_SECRET_KEY, which must never
 * reach the browser.
 *
 * Every role signs in with email and password — see ASSUMPTIONS.md 6.9, a
 * deliberate departure from Section 9's phone + OTP for property managers.
 *
 * IMPORTANT: the secret key bypasses RLS, so these actions are the one place in
 * the system where a permission check has to be written by hand — RLS cannot
 * cover a call that deliberately steps around it. Every one of them therefore
 * starts with requireOwnerAdmin(), which reads the CALLER's own profile through
 * their own session (a read RLS permits) before any privileged call is made.
 *
 * Everything that can be expressed as ordinary table access — the profile row,
 * the property_assignments rows — is written through the caller's session so RLS
 * still enforces it.
 */

const BAN_FOREVER = '876000h'; // ~100 years
type Result = { ok: true } | { ok: false; error: string };

async function requireOwnerAdmin() {
  const supabase = await createServerSupabase();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) return { ok: false as const, error: 'Please sign in again.' };

  /*
   * my_role(), not a direct read of profiles.role.
   *
   * Revocation sets profiles.access_revoked_at and bans the GoTrue user; it does
   * NOT change profiles.role, because the role is what the person was, not
   * whether they may act. current_app_role() — which my_role() wraps — returns
   * NULL for a revoked user, and that is the only thing in the schema that knows
   * the difference. Reading the column instead meant a revoked owner still
   * passed this guard for the remaining life of their access token, and every
   * RLS policy in the app roots in current_app_role() precisely so it cannot.
   *
   * api/documents/upload/route.ts has always asked my_role(). These two copies
   * did not, which is what makes it an oversight rather than a decision.
   */
  const { data: role, error: roleError } = await supabase.rpc('my_role');

  // Fail closed: a read that did not answer is not permission granted.
  if (roleError) return { ok: false as const, error: friendlyDbError(roleError.message) };
  if (role !== 'owner_admin') {
    return { ok: false as const, error: 'Only the owner can manage staff accounts.' };
  }
  return { ok: true as const, supabase, userId: user.id };
}

export async function createStaffUser(formData: FormData): Promise<Result> {
  const guard = await requireOwnerAdmin();
  if (!guard.ok) return guard;

  const name = String(formData.get('name') ?? '').trim();
  const role = String(formData.get('role') ?? '') as AppRole;
  const email = String(formData.get('email') ?? '').trim();
  const password = String(formData.get('password') ?? '');
  const phoneInput = String(formData.get('phone') ?? '').trim();

  if (!name) return { ok: false, error: 'Please enter a name.' };
  if (!['owner_admin', 'accountant', 'property_manager'].includes(role)) {
    return { ok: false, error: 'Please choose a role.' };
  }
  if (!email) return { ok: false, error: 'Enter an email address.' };
  if (password.length < 10) {
    return { ok: false, error: 'Use a password of at least 10 characters.' };
  }

  // Optional, and contact information only — a phone number is never used to
  // sign in. Every role uses email and password (ASSUMPTIONS.md 6.9).
  let phone: string | null = null;
  if (phoneInput) {
    phone = normaliseIndianPhone(phoneInput);
    if (!phone) {
      return {
        ok: false,
        error: 'That mobile number does not look right. Leave it blank, or enter 10 digits.',
      };
    }
  }

  const admin = createAdminClient();
  const { data, error } = await admin.auth.admin.createUser({
    email,
    password,
    email_confirm: true,
  });
  if (error || !data.user) return { ok: false, error: friendlyDbError(error?.message) };
  const newUserId = data.user.id;

  // The profile row goes in through the caller's own session, so the
  // profiles_insert policy is what actually authorises it.
  const { error: profileError } = await guard.supabase.from('profiles').insert({
    id: newUserId,
    role,
    name,
    email,
    phone,
  });

  if (profileError) {
    // Do not leave an auth user with no profile behind.
    await admin.auth.admin.deleteUser(newUserId);
    return { ok: false, error: friendlyDbError(profileError.message) };
  }

  return { ok: true };
}

/**
 * Replaces a property manager's assigned properties with exactly this set.
 *
 * Goes through the set_property_assignments RPC rather than a delete followed by
 * an insert. Those were two separate round trips, so a failure between them left
 * the manager with no assignments at all — seeing an empty app, silently. The
 * function body is one transaction: all of it applies, or none of it.
 *
 * Still RLS-enforced; the RPC is SECURITY INVOKER.
 */
export async function setPropertyAssignments(
  userId: string,
  propertyIds: string[],
): Promise<Result> {
  const guard = await requireOwnerAdmin();
  if (!guard.ok) return guard;

  const { error } = await guard.supabase.rpc('set_property_assignments', {
    p_user_id: userId,
    p_property_ids: propertyIds,
  });

  if (error) return { ok: false, error: friendlyDbError(error.message) };
  return { ok: true };
}

/**
 * Revoke or restore access.
 *
 * This used to ban the account in GoTrue and then DELETE every one of the
 * user's property_assignments rows. Both halves of that were wrong.
 *
 * The ban does not do what it looks like it does. It blocks sign-in and
 * getUser(), but PostgREST validates only the access token's signature and
 * expiry — it never consults the ban list — so a banned owner_admin or
 * accountant kept full portfolio access through direct PostgREST calls until
 * their token ran out. Deleting the assignments partly covered that for a
 * property_manager, and not at all for the two portfolio-wide roles.
 *
 * And it covered it by destroying the configuration. property_assignments has
 * no soft delete and no history, so revoking somebody by mistake and putting
 * them straight back left them with an empty portfolio, silently, with nothing
 * on any screen to say what had happened.
 *
 * Since 20260804000700 the answer lives where authorization already lives:
 * profiles.access_revoked_at makes current_app_role() return NULL, so every
 * policy in the schema denies the user on their very next statement, valid
 * token or not. The assignments stay exactly where they are, so restoring
 * access restores what they had.
 *
 * Order matters. The profile flag is set FIRST, because it is the half that
 * actually stops access; if the GoTrue ban then fails, the user is already shut
 * out of the data and the caller is told the truth about the sign-in half. The
 * old order banned first and could leave a user banned while the screen still
 * read "has access".
 */
export async function setAccessRevoked(userId: string, revoked: boolean): Promise<Result> {
  const guard = await requireOwnerAdmin();
  if (!guard.ok) return guard;

  /*
   * Both directions. This read `&& revoked`, which covers revoking yourself and
   * says nothing about UN-revoking yourself — and un-revoking is the direction
   * that matters, because the only person who wants it is somebody who has
   * already been revoked.
   */
  if (userId === guard.userId) {
    return {
      ok: false,
      error: revoked
        ? 'You cannot revoke your own access.'
        : 'You cannot restore your own access. Ask another owner.',
    };
  }

  /*
   * The id has to be a staff account. It arrives from the browser and used to
   * go straight to admin.auth.admin.updateUserById, which will happily ban any
   * auth user — set_property_assignments already checks the same thing, so this
   * was the one privileged call in the file that did not.
   */
  const { data: target, error: targetError } = await guard.supabase
    .from('profiles')
    .select('id, role')
    .eq('id', userId)
    .maybeSingle();

  if (targetError) return { ok: false, error: friendlyDbError(targetError.message) };
  if (!target) return { ok: false, error: 'That is not a staff account.' };

  // The last owner must not be able to lock the business out of its own system.
  if (revoked && target.role === 'owner_admin') {
    const { count, error: countError } = await guard.supabase
      .from('profiles')
      .select('id', { count: 'exact', head: true })
      .eq('role', 'owner_admin')
      .is('access_revoked_at', null);

    if (countError) return { ok: false, error: friendlyDbError(countError.message) };
    if ((count ?? 0) <= 1) {
      return {
        ok: false,
        error: 'This is the only owner with access. Give somebody else owner access first.',
      };
    }
  }

  /*
   * .select('id') so the row count comes back, and it is checked.
   *
   * A PostgREST UPDATE that RLS filters to zero rows is not an error — it
   * returns 204 with no body. Without this the function carried straight on to
   * the GoTrue call below and lifted the ban while access_revoked_at stayed set:
   * the two halves of revocation permanently out of step, the Staff screen still
   * showing "no access" because it reads the column, and the user able to sign
   * in and mint fresh tokens indefinitely.
   */
  const { data: flagged, error: flagError } = await guard.supabase
    .from('profiles')
    .update({ access_revoked_at: revoked ? new Date().toISOString() : null })
    .eq('id', userId)
    .select('id');

  if (flagError) return { ok: false, error: friendlyDbError(flagError.message) };
  if (!flagged || flagged.length === 0) {
    return { ok: false, error: 'You do not have permission to do that.' };
  }

  const admin = createAdminClient();
  const { error } = await admin.auth.admin.updateUserById(userId, {
    ban_duration: revoked ? BAN_FOREVER : 'none',
  });

  if (error) {
    /*
     * Deliberately NOT mapped through mapDbError, unlike the generation action.
     * What matters here is not what went wrong but which half of the operation
     * landed: the data access is already withdrawn and only the sign-in block
     * failed, which leaves the account in a state somebody has to finish. "Could
     * not reach the server" would be true and useless.
     */
    const ref = logUnmapped('users/setAccessRevoked', error.message);
    return {
      ok: false,
      error: revoked
        ? `Their access to the data has been withdrawn, but sign-in could not be blocked. Please try again. (ref ${ref})`
        : `Their access to the data has been restored, but sign-in could not be re-enabled. Please try again. (ref ${ref})`,
    };
  }

  return { ok: true };
}

/**
 * Which staff accounts currently have access withdrawn, so the list can show it.
 *
 * Reads profiles.access_revoked_at rather than paging the whole Auth user list.
 * That column is now the thing that actually stops a revoked user — it is what
 * current_app_role() consults, and therefore what every policy in the schema
 * consults — so it is also the honest answer to "does this person have access".
 * The GoTrue ban is the second half, blocking sign-in, and the two are written
 * together by setAccessRevoked.
 *
 * It returns whether the lookup SUCCEEDED as well as its result, because those
 * are different facts and this one used to conflate them: an empty array meant
 * both "nobody is revoked" and "the lookup did not answer". The screen drew the
 * first, which is a list of revoked people shown as having access.
 *
 * The previous version paged Supabase Auth 200 accounts at a time and read
 * banned_until. That is now one indexed query against a table the owner can
 * already read, with no admin client and no pagination to get wrong.
 */
export async function getRevokedUserIds(): Promise<
  { ok: true; ids: string[] } | { ok: false; error: string }
> {
  const guard = await requireOwnerAdmin();
  if (!guard.ok) return { ok: false, error: 'Only the owner can see staff access.' };

  const { data, error } = await guard.supabase
    .from('profiles')
    .select('id')
    .not('access_revoked_at', 'is', null);

  if (error) return { ok: false, error: friendlyDbError(error.message) };

  return { ok: true, ids: (data ?? []).map((row) => row.id as string) };
}
