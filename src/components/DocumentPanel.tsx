'use client';

import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useRef, useState } from 'react';
import {
  Button,
  EmptyState,
  ErrorNote,
  ErrorState,
  ExternalButtonLink,
  Panel,
  SuccessNote,
  controlClass,
} from '@/components/ui';
import { SkeletonCards } from '@/components/skeletons';
import { friendlyDbError } from '@/lib/errors';
import { createClient } from '@/lib/supabase/client';
import { formatDate, formatInstantDate } from '@/lib/format';
import { STALE, keys } from '@/lib/query';
import { rows as fetchRows } from '@/lib/rpc';
import { UPLOAD_ACCEPT_ATTRIBUTE, checkUploadType, fileExtension } from '@/lib/uploads';
import type { DocumentEntityType, DocumentRow } from '@/lib/types';

/**
 * Document vault panel for a property or a tenant (Build Spec Section 7.6).
 *
 * The list comes from the `documents` table so staff can see what is on file
 * without leaving the app. Uploading goes through a Route Handler because the
 * Google service account key must stay server-side; "Open in Drive" is just a
 * link to the stored folder id, with no API call.
 *
 * Drive is kept visually quiet: each row is a file name and a date with the link
 * on the name itself, and the folder link sits once in the panel header rather
 * than repeating down the list.
 */

/** Vercel's serverless request body cap sits just above 4.5 MB. */
const MAX_UPLOAD_BYTES = 4 * 1024 * 1024;

export function DocumentPanel({
  entityType,
  entityId,
  driveFolderId,
  canUpload,
  outOfScope = false,
}: {
  entityType: DocumentEntityType;
  entityId: string;
  driveFolderId: string | null;
  canUpload: boolean;
  /**
   * The caller can see this record but is outside the scope the document
   * policies use — a tenant leasing only on another manager's property, since
   * 20260810000100. documents_select is still my_tenant_ids(), so the query
   * succeeds and returns nothing, which is a FILTERED read, not an empty one.
   * Without this the panel would answer "No documents yet" for a tenant whose
   * ID proof is on file with somebody else.
   */
  outOfScope?: boolean;
}) {

  const [folderId, setFolderId] = useState(driveFolderId);
  const [uploading, setUploading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [justUploaded, setJustUploaded] = useState<string | null>(null);
  const fileInput = useRef<HTMLInputElement>(null);

  const { data: documents, error: loadError, refetch } = useQuery({
    queryKey: keys.documents(entityType, entityId),
    staleTime: STALE.masterData,
    queryFn: () =>
      fetchRows<DocumentRow>((c) =>
        c
          .from('documents')
          // Explicit, so a column added to `documents` later cannot silently
          // enlarge every response this panel makes.
          .select('id, entity_type, entity_id, drive_file_id, file_name, expires_on, uploaded_by, uploaded_at')
          .eq('entity_type', entityType)
          .eq('entity_id', entityId)
          .order('uploaded_at', { ascending: false }),
      ),
  });

  async function upload(file: File) {
    setError(null);
    setJustUploaded(null);

    if (file.size > MAX_UPLOAD_BYTES) {
      setError('That file is too large. Please upload a file under 4 MB.');
      return;
    }

    // Same check the Route Handler runs; done here too so the person finds out
    // before waiting for an upload.
    const typeCheck = checkUploadType(file.name, file.type);
    if (!typeCheck.ok) {
      setError(typeCheck.error);
      return;
    }

    setUploading(true);
    const body = new FormData();
    body.set('entity_type', entityType);
    body.set('entity_id', entityId);
    body.set('file', file);

    try {
      const response = await fetch('/api/documents/upload', { method: 'POST', body });
      const result = (await response.json()) as {
        error?: string;
        file_name?: string;
        drive_folder_id?: string;
      };

      if (!response.ok) {
        setError(result.error ?? 'Upload failed. Please try again.');
        return;
      }

      if (result.drive_folder_id) setFolderId(result.drive_folder_id);
      setJustUploaded(result.file_name ?? file.name);
      await refetch();
    } catch {
      setError('Upload failed. Please check your connection and try again.');
    } finally {
      setUploading(false);
      if (fileInput.current) fileInput.current.value = '';
    }
  }

  return (
    <Panel
      title="Documents"
      description={documents?.length ? `${documents.length} on file` : undefined}
      actions={
        folderId ? (
          <ExternalButtonLink
            href={`https://drive.google.com/drive/folders/${folderId}`}
            variant="secondary"
            size="sm"
          >
            Open Drive folder
          </ExternalButtonLink>
        ) : null
      }
      padded={false}
    >
      {/*
        * The error branch has to come first. `documents` is undefined both while
        * the query is in flight AND after it has settled in error, so testing
        * only for undefined left this panel showing loading skeletons for ever —
        * no message, no retry, on both the property and the tenant screen.
        */}
      {loadError ? (
        <div className="p-4">
          <ErrorState
            title="Could not load documents"
            action={<Button onClick={() => void refetch()}>Try again</Button>}
          >
            {/*
            * Not friendlyDbError(...) — lib/rpc.ts already mapped this before it
            * threw, and mapping a mapped message destroys it: 22 of the 23
            * sentences friendlyDbError can produce match none of its own
            * branches and fall through to "Something went wrong (ref …)".
            * The one that matters most here is the dropped signal —
            * "Could not reach the server. Check your connection and try again."
            * is exactly what a manager on 4G needs to see, and it was the thing
            * being thrown away.
            */}
            {loadError.message}
          </ErrorState>
        </div>
      ) : documents === undefined ? (
        <div className="p-4">
          <SkeletonCards rows={2} label="Loading documents" />
        </div>
      ) : documents.length === 0 ? (
        <div className="p-4">
          {outOfScope ? (
            <EmptyState title="Not yours to see">
              Any documents this tenant has are held by the manager of the properties they lease.
              They become visible here if they take a unit on one of yours.
            </EmptyState>
          ) : (
            <EmptyState title="No documents yet">
              Agreements, ID proofs and cheque images uploaded here are stored in Google Drive and
              listed for the whole team.
            </EmptyState>
          )}
        </div>
      ) : (
        <ul className="divide-y divide-line">
          {documents.map((doc) => (
            <li key={doc.id}>
              <a
                href={`https://drive.google.com/file/d/${doc.drive_file_id}/view`}
                target="_blank"
                rel="noopener noreferrer"
                className="flex items-center gap-3 px-4 py-3 transition-colors hover:bg-sunken md:px-5"
              >
                <span
                  aria-hidden
                  className="grid size-8 shrink-0 place-items-center rounded-control border border-line bg-sunken text-[0.625rem] font-semibold uppercase text-ink-subtle"
                >
                  {fileExtension(doc.file_name) || 'file'}
                </span>
                <span className="min-w-0 flex-1">
                  <span className="block truncate text-sm font-medium text-ink">
                    {doc.file_name}
                  </span>
                  {/* ink-muted, not ink-subtle: the expiry date is the whole
                      reason `documents.expires_on` exists, and a date nobody
                      can read is a licence that lapses. */}
                  <span className="numeric block text-xs text-ink-muted">
                    Added {formatInstantDate(doc.uploaded_at)}
                    {doc.expires_on ? ` · expires ${formatDate(doc.expires_on)}` : ''}
                  </span>
                </span>
                <span aria-hidden className="shrink-0 text-sm text-ink-subtle">
                  ↗
                </span>
              </a>

              {canUpload ? <ExpiryRow doc={doc} onSaved={() => void refetch()} /> : null}
            </li>
          ))}
        </ul>
      )}

      {canUpload || error ? (
        <div className="space-y-2 border-t border-line px-4 py-3 md:px-5">
          {canUpload ? (
            <>
              <input
                ref={fileInput}
                type="file"
                accept={UPLOAD_ACCEPT_ATTRIBUTE}
                className="sr-only"
                onChange={(event) => {
                  const file = event.target.files?.[0];
                  if (file) void upload(file);
                }}
              />
              <Button
                type="button"
                variant="secondary"
                full
                disabled={uploading}
                onClick={() => fileInput.current?.click()}
              >
                {uploading ? 'Uploading…' : 'Upload document'}
              </Button>
              <p className="text-xs text-ink-subtle">
                PDF, image, Word, Excel, CSV or text. Up to 4 MB.
              </p>
              {/*
                Without this the panel simply has no folder button and no reason
                given, which reads as a missing feature rather than a folder that
                does not exist yet.
              */}
              {!folderId ? (
                <p className="text-xs text-ink-subtle">
                  The Google Drive folder for this record is created with the first upload — the
                  button to open it appears then.
                </p>
              ) : null}
            </>
          ) : null}
          {justUploaded ? <SuccessNote>Saved {justUploaded} to Drive.</SuccessNote> : null}
          {error ? <ErrorNote>{error}</ErrorNote> : null}
        </div>
      ) : null}
    </Panel>
  );
}

/**
 * Set or clear a document's expiry date.
 *
 * This is the write that `documents.expires_on` was added for in
 * 20260731000100 and that `get_expiring_soon()` has been reading ever since —
 * and until 20260804000300 there was no UPDATE policy on `documents` at all, so
 * with RLS on the column could not be written by anybody, including the owner.
 * The document_expiry branch of "Coming up" has therefore never once fired: an
 * agreement or an ID proof could expire and nothing would say so.
 *
 * Same two roles as uploading, which is what documents_update permits: whoever
 * may attach a document may maintain it. There is deliberately no delete control
 * to sit beside it: Section 7.6 asks for upload, list and "open in Drive" only,
 * and ASSUMPTIONS 4.4 records that as a decision rather than an omission. The
 * database keeps a delete policy for the owner alone, for the row that genuinely
 * has to go — but deleting the row would not touch the file, which lives in
 * Drive and is removed there, so an in-app delete would hide paperwork while
 * leaving it exactly where it was.
 */
function ExpiryRow({ doc, onSaved }: { doc: DocumentRow; onSaved: () => void }) {
  const queryClient = useQueryClient();
  const [open, setOpen] = useState(false);
  const [value, setValue] = useState(doc.expires_on ?? '');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function save(next: string | null) {
    if (busy) return;
    setBusy(true);
    setError(null);

    const { error: saveError } = await createClient()
      .from('documents')
      .update({ expires_on: next })
      .eq('id', doc.id);

    setBusy(false);
    if (saveError) {
      setError(friendlyDbError(saveError.message));
      return;
    }

    /*
     * The list this panel refetches is not the screen this write is for.
     *
     * get_expiring_soon() reads documents.expires_on for the whole of its
     * document_expiry branch, and "Coming up" is cached at STALE.slow — ten
     * minutes. So the date somebody sets here to make an expiring agreement
     * visible did not appear on the one screen that exists to surface it, for
     * long enough to conclude it had not saved and set it again.
     *
     * upcomingAll rather than one window: each window is its own query key and
     * any of them could be the one mounted. Clearing a date matters just as
     * much — that removes a row from the same list.
     */
    void queryClient.invalidateQueries({ queryKey: keys.upcomingAll });

    /*
     * Back to what was just stored, not to what was typed.
     *
     * `value` is seeded from the prop once and this component is never
     * remounted (ExpiryRow is not keyed), so after clearing a date the input
     * still held the cleared value. Reopening the row offered the date back as
     * though the clear had not saved, and pressing Save wrote it straight back —
     * putting the document back on "Coming up". Cancel already resynced, which
     * is what makes the save path an oversight rather than a decision.
     */
    setValue(next ?? '');
    setOpen(false);
    onSaved();
  }

  if (!open) {
    return (
      <div className="px-4 pb-1 md:px-5 md:pb-3">
        {/*
          A line of underlined text with no padding around it is a ~20px target,
          and this is the only way into the expiry write anywhere in the app —
          miss it and the agreement never gets a date, which is how "Coming up"
          stays quiet about a lease that has already run out. 44px on a phone,
          natural size once there is a mouse, same as the Back link in
          PageHeader. The negative margin cancels the padding so the words do not
          move sideways, and the wrapper hands its bottom padding to the button
          on mobile only, so desktop rows are exactly as they were.
        */}
        <button
          type="button"
          className="-mx-2 inline-flex min-h-11 items-center rounded-sm px-2 text-xs font-medium text-ink-subtle underline underline-offset-2 hover:text-ink md:min-h-0"
          onClick={() => setOpen(true)}
        >
          {doc.expires_on ? 'Change expiry date' : 'Set an expiry date'}
        </button>
      </div>
    );
  }

  return (
    <div className="space-y-2 px-4 pb-3 md:px-5">
      <div className="flex flex-wrap items-end gap-2">
        <label className="flex flex-col gap-1">
          <span className="text-xs font-medium text-ink">Expires on</span>
          {/*
            One of only two controls in the app not built from the shared styles,
            and it showed: a lighter border, its own padding, and a `text-sm`
            that never applied because the 16px control floor in globals.css sits
            outside every cascade layer and wins. Routed through controlClass so
            the next person is not reading a class list that lies to them.
            `false` because it sits inline beside Save and Cancel and has to keep
            the picker's own width rather than fill the row.
          */}
          <input
            type="date"
            value={value}
            onChange={(event) => setValue(event.target.value)}
            className={controlClass(false)}
          />
        </label>
        <Button size="sm" disabled={busy} onClick={() => void save(value || null)}>
          {busy ? 'Saving…' : 'Save'}
        </Button>
        {doc.expires_on ? (
          <Button variant="ghost" size="sm" disabled={busy} onClick={() => void save(null)}>
            Clear
          </Button>
        ) : null}
        <Button
          variant="ghost"
          size="sm"
          disabled={busy}
          onClick={() => {
            setValue(doc.expires_on ?? '');
            setOpen(false);
          }}
        >
          Cancel
        </Button>
      </div>
      {error ? <ErrorNote>{error}</ErrorNote> : null}
    </div>
  );
}
