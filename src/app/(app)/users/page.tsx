'use client';

import { useCallback, useEffect, useRef, useState } from 'react';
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
import { LIST_LIMIT } from '@/lib/query';
import { readCompleteStaffList, samePropertySet } from '@/lib/staff-properties';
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
  const [properties, setProperties] = useState<PropertyOption[] | null>(null);
  const [loadingAssignments, setLoadingAssignments] = useState(true);
  const loadSequence = useRef(0);
  /** null means the lookup failed — not that nobody is revoked. */
  const [revoked, setRevoked] = useState<string[] | null>([]);
  const [error, setError] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);
  const [created, setCreated] = useState<string | null>(null);

  const load = useCallback(async () => {
    const request = ++loadSequence.current;
    setLoadingAssignments(true);
    const supabase = createClient();
    const [profileResult, assignmentResult, propertyResult, revokedResult] = await Promise.allSettled([
      supabase
        .from('profiles')
        .select('id, role, name, phone, email, created_at')
        .order('name')
        .limit(LIST_LIMIT),
      readCompleteStaffList<Assignment>(
        (from, to) => supabase.from('property_assignments')
          .select('user_id, property_id', { count: 'exact' }).order('user_id').order('property_id').range(from, to),
        (row) => `${row.user_id}/${row.property_id}`,
      ),
      readCompleteStaffList<PropertyOption>(
        (from, to) => supabase.from('properties').select('id, name', { count: 'exact' }).order('id').range(from, to),
        (row) => row.id,
      ),
      getRevokedUserIds(),
    ]);

    if (request !== loadSequence.current) return;
    if (profileResult.status === 'fulfilled' && !profileResult.value.error) {
      setProfiles((profileResult.value.data ?? []) as Profile[]);
      setError(null);
    } else {
      setError(friendlyDbError(profileResult.status === 'fulfilled' ? profileResult.value.error?.message : null));
    }
    setAssignments(assignmentResult.status === 'fulfilled' ? assignmentResult.value : null);
    setProperties(propertyResult.status === 'fulfilled'
      ? propertyResult.value.sort((a, b) => a.name.localeCompare(b.name)) : null);
    setLoadingAssignments(false);

    // Access is the one thing on this page that must not be guessed. If the Auth
    // API did not answer, the badges and the revoke button say so rather than
    // showing everybody as having access.
    setRevoked(revokedResult.status === 'fulfilled' && revokedResult.value.ok ? revokedResult.value.ids : null);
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

  const propertyOptions = properties ?? [];
  const propertyIds = new Set(propertyOptions.map((property) => property.id));
  const complete = !loadingAssignments && assignments !== null && properties !== null;
  function assignedIdsFor(userId: string): string[] | null {
    if (!complete || !assignments) return null;
    const ids = assignments.filter((row) => row.user_id === userId).map((row) => row.property_id);
    // A property can disappear between the two reads; do not open a picker
    // that cannot render an assignment included in the snapshot.
    return ids.every((id) => propertyIds.has(id)) ? ids : null;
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
        {!loadingAssignments && !complete ? (
          <ErrorState title="Could not load the complete property lists" action={<Button onClick={() => void load()}>Try again</Button>}>
            Property assignments cannot be edited until both lists finish loading.
          </ErrorState>
        ) : null}
        {created ? <SuccessNote>{created}</SuccessNote> : null}

        {creating ? (
          <NewStaffForm
            properties={propertyOptions}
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
                  properties={propertyOptions}
                  assignedIds={assignedIdsFor(profile.id)}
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
                      properties={propertyOptions}
                      assignedIds={assignedIdsFor(profile.id)}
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
  const [selected, setSelected] = useState<string[]>([]);
  const [editingFrom, setEditingFrom] = useState<string[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const canSave = assignedIds !== null && editingFrom !== null && samePropertySet(assignedIds, editingFrom);

  function changeEditing(open: boolean) {
    if (open && assignedIds === null) return;
    setError(null);
    setEditing(open);
    setSelected(open ? [...(assignedIds ?? [])] : []);
    setEditingFrom(open ? assignedIds : null);
  }

  async function saveAssignments() {
    if (busy || !canSave || !editingFrom) return;
    if (samePropertySet(editingFrom, selected)) {
      changeEditing(false);
      return;
    }

    setError(null);
    setBusy(true);
    // Recheck this manager's complete set before replacing it, even if the
    // page has not refetched since a different owner edited it.
    try {
      const supabase = createClient();
      const latest = await readCompleteStaffList<{ property_id: string }>(
        (from, to) => supabase.from('property_assignments').select('property_id', { count: 'exact' })
          .eq('user_id', profile.id).order('property_id').range(from, to),
        (row) => row.property_id,
      );
      if (!samePropertySet(editingFrom, latest.map((row) => row.property_id))) {
        setError('Assignments changed while you were editing. Cancel and reopen Properties before saving.');
        onChanged();
        return;
      }
      const result = await setPropertyAssignments(profile.id, selected);
      if (!result.ok) {
        setError(result.error);
        return;
      }
      changeEditing(false);
      onChanged();
    } catch {
      setError('Could not verify or save the assignments. Reload the list before trying again.');
    } finally {
      setBusy(false);
    }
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
    setEditing: changeEditing,
    canSave,
    selected,
    setSelected,
    busy,
    error,
    saveAssignments,
    toggleAccess,
    reset: () => changeEditing(false),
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
            {assignedIds !== null ? <PropertyPicker properties={properties} selected={c.selected} onChange={c.setSelected} /> : null}
            {!c.canSave ? <p className="text-sm text-ink-muted">Reopen Properties after the lists finish reloading.</p> : null}
            {c.error ? (
              <div className="mt-3">
                <ErrorNote>{c.error}</ErrorNote>
              </div>
            ) : null}
            <div className="mt-3 flex gap-2">
              <Button size="sm" disabled={c.busy || !c.canSave} onClick={c.saveAssignments}>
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
          {c.editing ? (
            <>
              <p className="mb-2 text-sm font-medium text-ink">Which properties can they see?</p>
              {assignedIds !== null ? <PropertyPicker
                properties={properties}
                selected={c.selected}
                onChange={c.setSelected}
              /> : null}
              {!c.canSave ? <p className="text-sm text-ink-muted">Reopen Properties after the lists finish reloading.</p> : null}
              {c.error ? (
                <div className="mt-3">
                  <ErrorNote>{c.error}</ErrorNote>
                </div>
              ) : null}
              <div className="mt-3 flex gap-2">
                <Button full disabled={c.busy || !c.canSave} onClick={c.saveAssignments}>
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
              {assignedIds !== null ? (
                <Button variant="secondary" full className="mt-2" onClick={() => c.setEditing(true)}>
                  Change properties
                </Button>
              ) : null}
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
