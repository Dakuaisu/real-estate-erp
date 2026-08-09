'use client';

import { useCallback, useEffect, useState } from 'react';
import { useIsOwnerAdmin } from '@/components/AppShell';
import {
  createStaffUser,
  getRevokedUserIds,
  setAccessRevoked,
  setPropertyAssignments,
} from './actions';
import { SkeletonList } from '@/components/skeletons';
import {
  Badge,
  Button,
  Card,
  Checkbox,
  EmptyState,
  ErrorNote,
  ErrorState,
  Field,
  Fieldset,
  FormActions,
  PageHeader,
  Panel,
  Select,
  SuccessNote,
  Table,
  Td,
  TextInput,
  Th,
  Tr,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatIndianPhone } from '@/lib/phone';
import { LIST_LIMIT, isTruncated } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';
import { ROLE_LABELS, type AppRole, type Profile } from '@/lib/types';

type Assignment = { user_id: string; property_id: string };
type PropertyOption = { id: string; name: string };

/**
 * Staff management (Build Spec Section 7.7). Owner/Admin only.
 *
 * The privileged parts (creating accounts, revoking sign-in) run in Server
 * Actions; the reads here are ordinary RLS-scoped queries, which is why a
 * non-owner reaching this URL simply sees nothing.
 */
export default function UsersPage() {
  const isOwnerAdmin = useIsOwnerAdmin();

  const [profiles, setProfiles] = useState<Profile[] | null>(null);
  /** null means not read yet, or the read failed — not that nobody is assigned. */
  const [assignments, setAssignments] = useState<Assignment[] | null>(null);
  const [properties, setProperties] = useState<PropertyOption[]>([]);
  /** null means the lookup failed — not that nobody is revoked. */
  const [revoked, setRevoked] = useState<string[] | null>([]);
  const [error, setError] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);
  const [created, setCreated] = useState<string | null>(null);

  /*
   * Four reads, four chances to fail, and only the first was being checked. The
   * other three turned a failure into an empty array, which on this screen does
   * not read as "something went wrong" — it reads as fact.
   *
   * The assignments one is the dangerous case. A manager whose properties failed
   * to load looks like a manager with no properties, and the obvious repair is
   * to assign them some — but set_property_assignments REPLACES the whole set,
   * so acting on the empty screen destroys the real assignments. A transient
   * read error becomes a permanent write.
   *
   * Not overwriting on failure is only half of that, and it was the half that
   * did not matter: on a REFETCH the previous set is kept, but on FIRST load
   * there is no previous set to keep, and the state started as [] — a known
   * empty set. So the very case this was written for, the read failing before
   * anything had ever loaded, still rendered every manager as unassigned and
   * still offered Save. Hence null: not read is a third answer, distinct from
   * none, and the screen says so and offers no way to act on it.
   */
  const load = useCallback(async () => {
    const supabase = createClient();
    const [profileResult, assignmentResult, propertyResult, revokedResult] = await Promise.all([
      supabase
        .from('profiles')
        .select('id, role, name, phone, email, created_at')
        .order('name')
        .limit(LIST_LIMIT),
      // Limited like every other list on the page. Unlimited, PostgREST's own
      // max-rows cap would cut this silently, and a truncated assignments read
      // produces exactly the under-assigned picture described above — with no
      // error to say so, because nothing failed.
      supabase.from('property_assignments').select('user_id, property_id').limit(LIST_LIMIT),
      supabase.from('properties').select('id, name').order('name').limit(LIST_LIMIT),
      getRevokedUserIds(),
    ]);

    const failed = [profileResult.error, assignmentResult.error, propertyResult.error].find(
      Boolean,
    );
    setError(failed ? friendlyDbError(failed.message) : null);

    if (!profileResult.error) setProfiles((profileResult.data ?? []) as Profile[]);
    if (!assignmentResult.error) setAssignments((assignmentResult.data ?? []) as Assignment[]);
    if (!propertyResult.error) setProperties((propertyResult.data ?? []) as PropertyOption[]);

    // Access is the one thing on this page that must not be guessed. If the Auth
    // API did not answer, the badges and the revoke button say so rather than
    // showing everybody as having access.
    setRevoked(revokedResult.ok ? revokedResult.ids : null);
  }, []);

  useEffect(() => {
    void load();
  }, [load]);

  if (!isOwnerAdmin) {
    return (
      <>
        <PageHeader title="Staff" />
        <EmptyState title="Not available">Only the owner can manage staff accounts.</EmptyState>
      </>
    );
  }

  return (
    <>
      <PageHeader
        title="Staff"
        subtitle="Who can use this app, and which properties each manager can see."
        actions={
          !creating ? (
            <Button onClick={() => setCreating(true)}>Add staff member</Button>
          ) : undefined
        }
      />

      <div className="space-y-5">
        {error ? <ErrorState title="Could not load staff">{error}</ErrorState> : null}
        {revoked === null ? (
          <ErrorState title="Could not check who has access">
            The list below is right about names, roles and properties, but it cannot say which
            accounts have been revoked, so it does not guess. Anyone revoked is still locked out —
            that is held by the database, not by this screen.
          </ErrorState>
        ) : null}
        {/*
          Not shown as "None". A manager's properties are unknown here, and the
          repair for "none" — assign them some — is the write that would replace
          the real set with whatever this screen guessed, so it is not offered
          either. What they can actually see is unaffected: that is RLS reading
          property_assignments, not this list.

          `profiles !== null` is what says the read has answered rather than not
          started: all four settle in one Promise.all, so profiles landing means
          assignments either landed too or failed. Without it this fires on every
          first paint, under the loading skeleton.
        */}
        {profiles !== null && assignments === null ? (
          <ErrorState title="Could not load which properties each manager has">
            Names, roles and access below are right. Which properties each manager can see could
            not be read, so it is neither shown nor open for editing until it loads — saving a set
            that was never read would replace their real properties with a guess.
          </ErrorState>
        ) : null}
        {/*
          Not TruncationNote: its copy sends the reader off to narrow a search,
          and this screen has none. The consequence is what has to be said
          anyway, because it is not the usual "some rows are missing from a
          list" — the rows missing here are somebody's properties.
        */}
        {isTruncated(assignments) ? (
          <p className="rounded-control border border-line bg-surface-muted px-3 py-2.5 text-sm text-ink-muted">
            Only the first <span className="numeric">{LIST_LIMIT.toLocaleString('en-IN')}</span>{' '}
            property assignments could be read, and there are more. Some managers below will look
            as though they have fewer properties than they do, so do not change anybody&apos;s
            properties from this screen — Save replaces their whole set and would drop the ones not
            shown here.
          </p>
        ) : null}
        {created ? <SuccessNote>{created}</SuccessNote> : null}

        {creating ? (
          <NewStaffForm
            properties={properties}
            onCancel={() => setCreating(false)}
            onCreated={(message) => {
              setCreated(message);
              setCreating(false);
              void load();
            }}
          />
        ) : null}

        {profiles === null ? (
          <SkeletonList rows={4} columns={5} label="Loading staff" />
        ) : (
          <>
            {/* Mobile and tablet. */}
            <ul className="space-y-3 lg:hidden">
              {profiles.map((profile) => (
                <StaffCard
                  key={profile.id}
                  profile={profile}
                  properties={properties}
                  assignedIds={
                    assignments
                      ? assignments
                          .filter((a) => a.user_id === profile.id)
                          .map((a) => a.property_id)
                      : null
                  }
                  revoked={revoked ? revoked.includes(profile.id) : null}
                  onChanged={load}
                />
              ))}
            </ul>

            {/* Desktop. */}
            <Panel padded={false} className="hidden lg:block">
              <Table>
                <thead>
                  <Tr>
                    <Th>Name</Th>
                    <Th>Signs in with</Th>
                    <Th>Role</Th>
                    <Th>Properties</Th>
                    <Th align="right">
                      <span className="sr-only">Actions</span>
                    </Th>
                  </Tr>
                </thead>
                <tbody>
                  {profiles.map((profile) => (
                    <StaffRow
                      key={profile.id}
                      profile={profile}
                      properties={properties}
                      assignedIds={
                        assignments
                          ? assignments
                              .filter((a) => a.user_id === profile.id)
                              .map((a) => a.property_id)
                          : null
                      }
                      revoked={revoked ? revoked.includes(profile.id) : null}
                      onChanged={load}
                    />
                  ))}
                </tbody>
              </Table>
            </Panel>
          </>
        )}
      </div>
    </>
  );
}

/* ---------------------------------------------------------------------------
 * Create
 * ------------------------------------------------------------------------ */

function NewStaffForm({
  properties,
  onCreated,
  onCancel,
}: {
  properties: PropertyOption[];
  onCreated: (message: string) => void;
  onCancel: () => void;
}) {
  const [role, setRole] = useState<AppRole>('property_manager');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  return (
    <Panel title="Add a staff member" description="They sign in with the email and password you set here.">
      <form
        className="space-y-6"
        onSubmit={async (event) => {
          event.preventDefault();
          setError(null);
          setBusy(true);

          const result = await createStaffUser(new FormData(event.currentTarget));
          setBusy(false);

          if (!result.ok) {
            setError(result.error);
            return;
          }
          onCreated(
            role === 'property_manager'
              ? 'Account created. Give them their email and password, then assign their properties below.'
              : 'Account created. Give them their email and password.',
          );
        }}
      >
        <Fieldset columns={2}>
          <Field label="Name" required>
            <TextInput name="name" required autoFocus autoComplete="off" />
          </Field>

          <Field label="Role" required>
            <Select name="role" value={role} onChange={(e) => setRole(e.target.value as AppRole)}>
              {(Object.keys(ROLE_LABELS) as AppRole[]).map((key) => (
                <option key={key} value={key}>
                  {ROLE_LABELS[key]}
                </option>
              ))}
            </Select>
          </Field>

          <Field label="Email" hint="This is what they sign in with." required>
            <TextInput
              name="email"
              type="email"
              inputMode="email"
              autoCapitalize="none"
              spellCheck={false}
              required
            />
          </Field>

          <Field
            label="Starting password"
            hint="At least 10 characters. Write it down — you need to pass it on."
            required
          >
            {/* Deliberately type="text": whoever creates the account has to read it
                out or write it down, and a masked field makes that error-prone. */}
            <TextInput name="password" type="text" required minLength={10} />
          </Field>

          <Field
            label="Mobile number"
            hint="Optional, so the office can reach them. Not used to sign in."
            className="md:col-span-2"
          >
            <TextInput name="phone" type="tel" inputMode="tel" placeholder="98765 43210" />
          </Field>
        </Fieldset>

        {properties.length === 0 && role === 'property_manager' ? (
          <ErrorNote>
            There are no properties yet. Add properties first, then assign them here.
          </ErrorNote>
        ) : null}

        {error ? <ErrorNote>{error}</ErrorNote> : null}

        <FormActions>
          <Button type="button" variant="ghost" onClick={onCancel}>
            Cancel
          </Button>
          <Button type="submit" disabled={busy}>
            {busy ? 'Creating…' : 'Create account'}
          </Button>
        </FormActions>
      </form>
    </Panel>
  );
}

/* ---------------------------------------------------------------------------
 * Shared behaviour for both layouts
 * ------------------------------------------------------------------------ */

function useStaffControls(
  profile: Profile,
  /** null when the assignments read has not answered: unknown, not empty. */
  assignedIds: string[] | null,
  onChanged: () => void,
) {
  const [editing, setEditing] = useState(false);
  const [selected, setSelected] = useState<string[]>(assignedIds ?? []);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    setSelected(assignedIds ?? []);
  }, [assignedIds?.join(',')]); // eslint-disable-line react-hooks/exhaustive-deps

  async function saveAssignments() {
    // The second lock on the door the callers already keep shut: with the set
    // unknown, `selected` is [] because there was nothing to seed it from, and
    // set_property_assignments REPLACES the whole set. Saving here would delete
    // every assignment the manager actually has.
    if (assignedIds === null) return;

    setError(null);
    setBusy(true);
    const result = await setPropertyAssignments(profile.id, selected);
    setBusy(false);

    if (!result.ok) {
      setError(result.error);
      return;
    }
    setEditing(false);
    onChanged();
  }

  async function toggleAccess(revoked: boolean) {
    /*
     * Revoking only. Restore is the harmless direction, and confirming both
     * would teach people to dismiss the dialog without reading it.
     *
     * This one is a single tap, sits beside "Properties" on a narrow row, and
     * takes effect on the target's very next statement — access_revoked_at makes
     * current_app_role() return NULL, so somebody mid-way through entering a
     * receipt is simply denied. Nothing about the button says whose row it is
     * once a thumb is over it, so the name is the whole guard. Saying that
     * Restore exists, and that assignments survive, is what stops the dialog
     * reading as more final than it is.
     */
    if (!revoked) {
      const who = profile.email ? `${profile.name} (${profile.email})` : profile.name;
      const confirmed = window.confirm(
        `Revoke access for ${who}? They lose access immediately and cannot sign in until you press Restore. Their property assignments are kept.`,
      );
      if (!confirmed) return;
    }

    setError(null);
    setBusy(true);
    const result = await setAccessRevoked(profile.id, !revoked);
    setBusy(false);

    if (!result.ok) {
      setError(result.error);
      return;
    }
    onChanged();
  }

  return {
    editing,
    setEditing,
    selected,
    setSelected,
    busy,
    error,
    saveAssignments,
    toggleAccess,
    reset: () => {
      setSelected(assignedIds ?? []);
      setEditing(false);
    },
  };
}

function PropertyPicker({
  properties,
  selected,
  onChange,
}: {
  properties: PropertyOption[];
  selected: string[];
  onChange: (next: string[]) => void;
}) {
  if (properties.length === 0) {
    return <p className="text-sm text-ink-muted">No properties to assign yet.</p>;
  }

  return (
    <ul className="grid grid-cols-1 gap-1 sm:grid-cols-2">
      {properties.map((property) => (
        <li key={property.id}>
          <label className="flex min-h-11 items-center gap-3 rounded-control px-1 md:min-h-9">
            <Checkbox
              checked={selected.includes(property.id)}
              onChange={(event) =>
                onChange(
                  event.target.checked
                    ? [...selected, property.id]
                    : selected.filter((id) => id !== property.id),
                )
              }
            />
            <span className="text-sm text-ink">{property.name}</span>
          </label>
        </li>
      ))}
    </ul>
  );
}

function assignmentSummary(assignedIds: string[] | null) {
  // "None" is a statement about somebody's access, and it is the one that gets
  // acted on: it reads as a manager who was never set up. Unknown gets its own
  // words so nobody repairs a problem that does not exist.
  if (assignedIds === null) return 'Could not be loaded';
  if (assignedIds.length === 0) return 'None — they will see an empty list';
  return `${assignedIds.length} propert${assignedIds.length === 1 ? 'y' : 'ies'}`;
}

/* ---------------------------------------------------------------------------
 * Desktop row
 * ------------------------------------------------------------------------ */

function StaffRow({
  profile,
  properties,
  assignedIds,
  revoked,
  onChanged,
}: {
  profile: Profile;
  properties: PropertyOption[];
  /** null when the assignments read failed: unknown, which is not the same as none. */
  assignedIds: string[] | null;
  /** null when the lookup failed: unknown, which is not the same as false. */
  revoked: boolean | null;
  onChanged: () => void;
}) {
  const c = useStaffControls(profile, assignedIds, onChanged);
  const isManager = profile.role === 'property_manager';

  return (
    <>
      <Tr>
        <Td>
          <span className="block font-medium text-ink">{profile.name}</span>
          {profile.phone ? (
            <span className="numeric block text-sm text-ink-subtle">
              {formatIndianPhone(profile.phone)}
            </span>
          ) : null}
        </Td>
        <Td className="text-ink-muted">{profile.email ?? '—'}</Td>
        <Td>
          <div className="flex flex-wrap items-center gap-1.5">
            <Badge tone={profile.role === 'owner_admin' ? 'info' : 'neutral'}>
              {ROLE_LABELS[profile.role]}
            </Badge>
            {revoked === null ? (
              <Badge tone="neutral">Access unknown</Badge>
            ) : revoked ? (
              <Badge tone="overdue">Revoked</Badge>
            ) : null}
          </div>
        </Td>
        <Td className="text-ink-muted">{isManager ? assignmentSummary(assignedIds) : '—'}</Td>
        <Td align="right">
          <div className="flex items-center justify-end gap-2">
            {/*
              Same reasoning as the Revoke button below it: editing a set we did
              not read hands Save an empty list, and Save replaces the lot.
            */}
            {isManager && assignedIds !== null ? (
              <Button variant="secondary" size="sm" onClick={() => c.setEditing(!c.editing)}>
                {c.editing ? 'Close' : 'Properties'}
              </Button>
            ) : null}
            {/*
              Revoking is a toggle of a value we did not manage to read, so with
              access unknown the button would be guessing which way to flip.
            */}
            <Button
              variant={revoked ? 'secondary' : 'danger'}
              size="sm"
              disabled={c.busy || revoked === null}
              title={revoked === null ? 'Access status could not be loaded' : undefined}
              onClick={() => revoked !== null && void c.toggleAccess(revoked)}
            >
              {c.busy ? 'Working…' : revoked ? 'Restore' : 'Revoke'}
            </Button>
          </div>
        </Td>
      </Tr>

      {c.editing ? (
        <tr className="bg-sunken">
          <Td colSpan={5}>
            <p className="mb-2 text-sm font-medium text-ink">Which properties can they see?</p>
            <PropertyPicker properties={properties} selected={c.selected} onChange={c.setSelected} />
            {c.error ? (
              <div className="mt-3">
                <ErrorNote>{c.error}</ErrorNote>
              </div>
            ) : null}
            <div className="mt-3 flex gap-2">
              <Button size="sm" disabled={c.busy} onClick={c.saveAssignments}>
                {c.busy ? 'Saving…' : 'Save'}
              </Button>
              <Button variant="ghost" size="sm" onClick={c.reset}>
                Cancel
              </Button>
            </div>
          </Td>
        </tr>
      ) : null}
    </>
  );
}

/* ---------------------------------------------------------------------------
 * Mobile card
 * ------------------------------------------------------------------------ */

function StaffCard({
  profile,
  properties,
  assignedIds,
  revoked,
  onChanged,
}: {
  profile: Profile;
  properties: PropertyOption[];
  /** null when the assignments read failed: unknown, which is not the same as none. */
  assignedIds: string[] | null;
  /** null when the Auth lookup failed: unknown, which is not the same as false. */
  revoked: boolean | null;
  onChanged: () => void;
}) {
  const c = useStaffControls(profile, assignedIds, onChanged);
  const isManager = profile.role === 'property_manager';

  return (
    <Card as="li" className="p-4">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <p className="truncate font-semibold text-ink">{profile.name}</p>
          <p className="truncate text-sm text-ink-muted">{profile.email ?? '—'}</p>
          {profile.phone ? (
            <p className="numeric truncate text-sm text-ink-subtle">
              {formatIndianPhone(profile.phone)}
            </p>
          ) : null}
        </div>
        <div className="flex shrink-0 flex-col items-end gap-1">
          <Badge tone={profile.role === 'owner_admin' ? 'info' : 'neutral'}>
            {ROLE_LABELS[profile.role]}
          </Badge>
          {revoked === null ? (
            <Badge tone="neutral">Access unknown</Badge>
          ) : revoked ? (
            <Badge tone="overdue">Access revoked</Badge>
          ) : null}
        </div>
      </div>

      {isManager ? (
        <div className="mt-3 border-t border-line pt-3">
          {/* Unknown: the summary says so, and there is nothing to change it
              with — see the note on the desktop row's Properties button. */}
          {assignedIds === null ? (
            <p className="text-sm text-ink-muted">{assignmentSummary(assignedIds)}</p>
          ) : c.editing ? (
            <>
              <p className="mb-2 text-sm font-medium text-ink">Which properties can they see?</p>
              <PropertyPicker
                properties={properties}
                selected={c.selected}
                onChange={c.setSelected}
              />
              {c.error ? (
                <div className="mt-3">
                  <ErrorNote>{c.error}</ErrorNote>
                </div>
              ) : null}
              <div className="mt-3 flex gap-2">
                <Button full disabled={c.busy} onClick={c.saveAssignments}>
                  {c.busy ? 'Saving…' : 'Save'}
                </Button>
                <Button variant="ghost" onClick={c.reset}>
                  Cancel
                </Button>
              </div>
            </>
          ) : (
            <>
              <p className="text-sm text-ink-muted">{assignmentSummary(assignedIds)}</p>
              <Button variant="secondary" full className="mt-2" onClick={() => c.setEditing(true)}>
                Change properties
              </Button>
            </>
          )}
        </div>
      ) : null}

      {!c.editing ? (
        <div className="mt-2">
          {c.error ? (
            <div className="mb-2">
              <ErrorNote>{c.error}</ErrorNote>
            </div>
          ) : null}
          <Button
            variant={revoked ? 'secondary' : 'danger'}
            full
            disabled={c.busy || revoked === null}
            onClick={() => revoked !== null && void c.toggleAccess(revoked)}
          >
            {c.busy
              ? 'Working…'
              : revoked === null
                ? 'Access status unavailable'
                : revoked
                  ? 'Restore access'
                  : 'Revoke access'}
          </Button>
        </div>
      ) : null}
    </Card>
  );
}
