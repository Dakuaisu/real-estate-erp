'use client';

import { useState } from 'react';
import {
  Badge,
  Button,
  EmptyState,
  ErrorNote,
  Field,
  Panel,
  Select,
  TextInput,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { normaliseIndianPhone } from '@/lib/phone';
import { formatIndianPhone } from '@/lib/phone';
import { createClient } from '@/lib/supabase/client';
import { LEASE_PARTY_ROLE_LABELS, LEASE_PARTY_ROLE_OPTIONS, type LeaseParty, type LeasePartyRole } from '@/lib/types';

/**
 * Everyone else on the agreement.
 *
 * The primary tenant is deliberately not in this list — they are the party the
 * balance is owed by, they appear at the top of the lease, and duplicating them
 * here would invite two answers to "who do we chase". These are the co-lessees,
 * occupants, guarantors, co-owners and contacts around them.
 *
 * Handed its people rather than fetching them: they arrive with the rest of the
 * lease in one call.
 */
export function LeasePartiesPanel({
  leaseId,
  parties,
  canManage,
  isOwnerAdmin,
  onChanged,
}: {
  leaseId: string;
  parties: LeaseParty[];
  canManage: boolean;
  isOwnerAdmin: boolean;
  onChanged: () => void;
}) {
  const [error, setError] = useState<string | null>(null);
  const [adding, setAdding] = useState(false);
  const [removing, setRemoving] = useState<string | null>(null);

  // See the note on the same handler in LeaseDepositPanel: the button used to
  // stay live while its own delete was in flight.
  async function remove(party: LeaseParty) {
    if (removing) return;

    /*
     * The button is one tap from the name it deletes and there is no undo. What
     * goes with the row is the ID proof and the phone number, which came off a
     * paper agreement that may be the only other copy — a guarantor removed by
     * mistake is not re-enterable from anything on this screen. So the dialog
     * names the person and their role, because on an agreement with a co-lessee
     * and an occupant of the same household the rows are otherwise adjacent and
     * alike.
     */
    const confirmed = window.confirm(
      `Remove ${party.name} (${LEASE_PARTY_ROLE_LABELS[party.role]}) from this agreement? This cannot be undone.`,
    );
    if (!confirmed) return;

    setError(null);
    setRemoving(party.id);

    const { error: deleteError } = await createClient()
      .from('lease_parties')
      .delete()
      .eq('id', party.id);

    setRemoving(null);
    if (deleteError) {
      setError(friendlyDbError(deleteError.message));
      return;
    }
    onChanged();
  }

  return (
    <Panel
      title="People on this agreement"
      description="Co-lessees, occupants, guarantors and contacts. The tenant above is the party who owes the rent."
      padded={false}
      actions={
        canManage && !adding ? (
          <Button variant="secondary" size="sm" onClick={() => setAdding(true)}>
            Add a person
          </Button>
        ) : undefined
      }
      footer={
        adding ? (
          <AddPartyForm
            leaseId={leaseId}
            onCancel={() => setAdding(false)}
            onSaved={() => {
              setAdding(false);
              onChanged();
            }}
          />
        ) : undefined
      }
    >
      {error ? (
        <div className="p-4">
          <ErrorNote>{error}</ErrorNote>
        </div>
      ) : null}

      {parties.length === 0 ? (
        <div className="p-4">
          <EmptyState title="Nobody else recorded">
            Add the other people named on the agreement — anyone sharing the tenancy, living there,
            standing guarantor, or worth ringing when the tenant cannot be reached.
          </EmptyState>
        </div>
      ) : (
        <ul className="divide-y divide-line">
          {parties.map((party) => (
            <li key={party.id} className="px-4 py-3 md:px-5">
              <div className="flex flex-wrap items-start justify-between gap-x-4 gap-y-2">
                <div className="min-w-0">
                  <p className="flex flex-wrap items-center gap-2 font-semibold text-ink">
                    {party.name}
                    <Badge tone="neutral">{LEASE_PARTY_ROLE_LABELS[party.role]}</Badge>
                  </p>
                  <p className="mt-0.5 text-sm text-ink-muted">
                    {party.phone ? (
                      <a href={`tel:${party.phone}`} className="numeric rounded-sm hover:text-ink">
                        {formatIndianPhone(party.phone)}
                      </a>
                    ) : null}
                    {party.phone && party.email ? ' · ' : ''}
                    {party.email}
                    {!party.phone && !party.email ? 'No contact details on file' : ''}
                  </p>
                  {party.id_proof_type || party.id_proof_number ? (
                    <p className="mt-0.5 text-sm text-ink-subtle">
                      {[party.id_proof_type, party.id_proof_number].filter(Boolean).join(' · ')}
                    </p>
                  ) : null}
                  {party.note ? (
                    <p className="mt-0.5 text-sm text-ink-subtle">{party.note}</p>
                  ) : null}
                </div>
                {isOwnerAdmin ? (
                  <Button
                    variant="ghost"
                    size="sm"
                    disabled={removing !== null}
                    onClick={() => void remove(party)}
                  >
                    Remove
                  </Button>
                ) : null}
              </div>
            </li>
          ))}
        </ul>
      )}
    </Panel>
  );
}

function AddPartyForm({
  leaseId,
  onCancel,
  onSaved,
}: {
  leaseId: string;
  onCancel: () => void;
  onSaved: () => void;
}) {
  const [role, setRole] = useState<LeasePartyRole>('occupant');
  const [name, setName] = useState('');
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [idType, setIdType] = useState('');
  const [idNumber, setIdNumber] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);

    /*
     * `required` stops an empty box, not a box holding three spaces — easy
     * enough to leave behind on a phone. Those spaces are trimmed off just below
     * before the insert, so what reaches the database is '' and
     * lease_parties_name_not_blank refuses it: a round trip spent, and an answer
     * about a constraint instead of about the field, over a form that looks
     * correctly filled in. Checked here for the same reasons the tenant forms
     * check it.
     */
    const trimmedName = name.trim();
    if (!trimmedName) {
      setError('Please enter their full name.');
      return;
    }

    // A guarantor on a paper agreement may be a name and nothing else, so a
    // blank number is fine — but a number that was typed has to be usable.
    let normalised: string | null = null;
    if (phone.trim()) {
      normalised = normaliseIndianPhone(phone);
      if (!normalised) {
        setError('Enter a valid mobile number — 10 digits, or with country code like +919876543210.');
        return;
      }
    }

    setBusy(true);
    const { error: saveError } = await createClient().from('lease_parties').insert({
      lease_id: leaseId,
      role,
      name: trimmedName,
      phone: normalised,
      email: email.trim() || null,
      id_proof_type: idType.trim() || null,
      id_proof_number: idNumber.trim() || null,
    });

    setBusy(false);
    if (saveError) {
      setError(friendlyDbError(saveError.message));
      return;
    }
    onSaved();
  }

  return (
    <form onSubmit={submit} className="space-y-4">
      <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
        <Field label="Their role" required>
          <Select value={role} onChange={(e) => setRole(e.target.value as LeasePartyRole)}>
            {LEASE_PARTY_ROLE_OPTIONS.map(([value, label]) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </Select>
        </Field>

        <Field label="Full name" required>
          <TextInput value={name} onChange={(e) => setName(e.target.value)} required autoFocus />
        </Field>

        <Field label="Mobile number" hint="Optional.">
          <TextInput
            inputMode="tel"
            value={phone}
            onChange={(e) => setPhone(e.target.value)}
            placeholder="9876543210"
          />
        </Field>

        <Field label="Email" hint="Optional.">
          <TextInput type="email" value={email} onChange={(e) => setEmail(e.target.value)} />
        </Field>

        <Field label="ID proof type" hint="Optional.">
          <TextInput
            value={idType}
            onChange={(e) => setIdType(e.target.value)}
            placeholder="e.g. Aadhaar"
          />
        </Field>

        <Field label="ID proof number" hint="Optional.">
          <TextInput value={idNumber} onChange={(e) => setIdNumber(e.target.value)} />
        </Field>
      </div>

      {error ? <ErrorNote>{error}</ErrorNote> : null}

      <div className="flex gap-2">
        <Button type="submit" size="sm" disabled={busy}>
          {busy ? 'Saving…' : 'Add them'}
        </Button>
        <Button type="button" variant="ghost" size="sm" onClick={onCancel}>
          Cancel
        </Button>
      </div>
    </form>
  );
}
