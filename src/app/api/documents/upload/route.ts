import { NextResponse } from 'next/server';
import {
  deleteDriveFile,
  driveFolderUrl,
  ensureEntityFolder,
  friendlyDriveError,
  uploadFileToFolder,
} from '@/lib/drive';
import { friendlyDbError, logUnmapped } from '@/lib/errors';
import { SNIFF_BYTES, checkUploadContents, checkUploadType } from '@/lib/uploads';
import { createAdminClient } from '@/lib/supabase/admin';
import { createServerSupabase } from '@/lib/supabase/server';
import type { DocumentEntityType } from '@/lib/types';

/**
 * Document upload (Build Spec Section 8).
 *
 *   browser -> this Route Handler -> Google Drive files.create -> documents row
 *
 * The Route Handler exists purely to hold GOOGLE_SERVICE_ACCOUNT_KEY server-side.
 * Authorization is still RLS:
 *
 *   * the entity is looked up through the USER's session, so a property manager
 *     asking about a property outside their assignments gets nothing back and is
 *     refused before Drive is ever touched
 *   * the documents row is inserted through the USER's session too, so
 *     documents_insert has the final say
 *
 * The secret key appears once, and only to write back a lazily created Drive
 * folder id onto master data — something a property manager has no grant for.
 */

export const runtime = 'nodejs';

/**
 * Long enough for a 4 MB file over a bad connection, plus the Drive write.
 *
 * Without this the platform default applies — ten to fifteen seconds depending
 * on plan — and this route routinely needs more than that: the browser→server
 * leg alone can take twenty or thirty seconds on 4G in a stairwell, before the
 * three Supabase calls and the upload to Google.
 *
 * Being killed part-way is not a clean failure. It produces exactly the state
 * the rollback further down was written to prevent: the file reaches Drive, the
 * documents insert never runs, and the compensating deleteDriveFile never runs
 * either, leaving an invisible orphan in a shared vault that nothing in the
 * application will ever mention again.
 */
export const maxDuration = 60;

/** Serverless request bodies are capped around 4.5 MB; refuse early and clearly. */
const MAX_UPLOAD_BYTES = 4 * 1024 * 1024;

function bad(status: number, error: string) {
  return NextResponse.json({ error }, { status });
}

export async function POST(request: Request) {
  const supabase = await createServerSupabase();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) return bad(401, 'Please sign in again.');

  let form: FormData;
  try {
    form = await request.formData();
  } catch {
    return bad(400, 'That upload could not be read. Please try again.');
  }

  const entityType = String(form.get('entity_type') ?? '') as DocumentEntityType;
  const entityId = String(form.get('entity_id') ?? '');
  const file = form.get('file');

  if (entityType !== 'property' && entityType !== 'tenant') {
    return bad(400, 'Unknown document type.');
  }
  if (!entityId) return bad(400, 'Missing the record this document belongs to.');
  if (!(file instanceof File) || file.size === 0) return bad(400, 'Please choose a file.');
  if (file.size > MAX_UPLOAD_BYTES) {
    return bad(413, 'That file is too large. Please upload a file under 4 MB.');
  }

  // Checked here, not just in the browser, so it cannot be skipped.
  const typeCheck = checkUploadType(file.name, file.type);
  if (!typeCheck.ok) return bad(415, typeCheck.error);

  // And again against the bytes, because the name and the MIME type above are
  // both strings the client chose. See checkUploadContents.
  const body = Buffer.from(await file.arrayBuffer());
  const contentCheck = checkUploadContents(file.name, body.subarray(0, SNIFF_BYTES));
  if (!contentCheck.ok) return bad(415, contentCheck.error);

  /*
   * Who may WRITE, asked before Google Drive is touched.
   *
   * The RLS-gated read below is a read check, and properties_select and
   * tenants_select both grant portfolio-wide read to an accountant — a role
   * that documents_insert then refuses. So an accountant POSTing straight to
   * this route used to pass the gate, create a Drive folder, upload a real file,
   * and only be refused at the database. The file was deleted again on that
   * path, but the FOLDER was not: the write-back is skipped by the early return,
   * so a stray folder was left in the shared vault. And if the delete itself
   * failed, so was the file — invisible to every screen in the app, visible to
   * everyone with Drive access.
   *
   * current_app_role() is one cheap read and it settles it before anything
   * outside this system happens.
   */
  const { data: role, error: roleError } = await supabase.rpc('my_role');
  if (roleError) {
    return bad(400, friendlyDbError(roleError.message));
  }
  if (role !== 'owner_admin' && role !== 'property_manager') {
    return bad(403, 'You do not have permission to upload documents.');
  }

  // RLS-gated read: this is the access check. If the caller cannot see the
  // property/tenant, there is no row here to find.
  const table = entityType === 'property' ? 'properties' : 'tenants';
  const { data: entity, error: entityError } = await supabase
    .from(table)
    .select('id, name, drive_folder_id')
    .eq('id', entityId)
    .maybeSingle();

  if (entityError) return bad(400, friendlyDbError(entityError.message));
  if (!entity) return bad(403, 'You do not have access to that record.');

  /*
   * For a TENANT the read above stopped being an access check on 10 August.
   * tenants_select is portfolio-wide now (20260810000100) so that every manager
   * can find any tenant and attach them to a unit — but the document policies
   * deliberately stayed on my_tenant_ids(), so seeing a tenant no longer means
   * being allowed to file anything against them.
   *
   * Without this the route would fall straight into ensureEntityFolder() for a
   * tenant it cannot write to, CREATE a folder in the shared vault, upload the
   * file, and only then be refused by documents_insert — leaving the folder
   * behind, because the write-back below is skipped by the early return. That is
   * the same failure the role check above was added to stop, arriving by a
   * different door.
   *
   * is_my_tenant() delegates to my_tenant_ids(), so it cannot drift from the
   * policy that will actually judge the insert.
   */
  if (entityType === 'tenant') {
    const { data: mine, error: scopeError } = await supabase.rpc('is_my_tenant', {
      p_tenant_id: entity.id,
    });
    if (scopeError) return bad(400, friendlyDbError(scopeError.message));
    if (!mine) {
      return bad(
        403,
        'You can see this tenant, but you cannot file documents against them until they hold an agreement on one of your properties.',
      );
    }
  }

  let folderId = entity.drive_folder_id as string | null;
  let folderWasCreated = false;

  try {
    if (!folderId) {
      folderId = await ensureEntityFolder(entityType, entity.id, entity.name);
      folderWasCreated = true;
    }

    const uploaded = await uploadFileToFolder(
      folderId,
      file.name,
      file.type || 'application/octet-stream',
      body,
    );

    // Insert as the user so documents_insert authorises it.
    const { error: insertError } = await supabase.from('documents').insert({
      entity_type: entityType,
      entity_id: entity.id,
      drive_file_id: uploaded.id,
      file_name: uploaded.name,
      uploaded_by: user.id,
    });

    if (insertError) {
      // The file is already in Drive but the app has no record of it, so it would
      // never appear in any list and nobody would know to remove it. Take it back
      // out rather than leaving an invisible orphan in a shared folder.
      const removed = await deleteDriveFile(uploaded.id);
      return bad(
        403,
        removed
          ? friendlyDbError(insertError.message)
          : `${friendlyDbError(insertError.message)} The file reached Google Drive but could not be recorded, and could not be removed automatically — please delete "${uploaded.name}" from the Drive folder by hand.`,
      );
    }

    // Persist the folder id so "Open in Drive" works from now on. Needs the
    // secret key: property managers cannot update master data.
    //
    // Supabase returns errors rather than throwing them, so the try/catch alone
    // would have reported success on a failed write.
    if (folderWasCreated) {
      try {
        const { error: folderError } = await createAdminClient()
          .from(table)
          .update({ drive_folder_id: folderId })
          .eq('id', entity.id);

        if (folderError) {
          console.error(
            `documents/upload: stored the file but could not save drive_folder_id on ${table} ${entity.id}: ${folderError.message}`,
          );
        }
      } catch (cause) {
        // Not fatal for this upload: the folder is found again by name next time.
        console.error(`documents/upload: could not save drive_folder_id: ${String(cause)}`);
      }
    }

    return NextResponse.json({
      file_name: uploaded.name,
      drive_file_id: uploaded.id,
      drive_folder_id: folderId,
      folder_url: driveFolderUrl(folderId),
    });
  } catch (cause) {
    const message = cause instanceof Error ? cause.message : 'Unknown error';

    /*
     * Two Drive failures have an answer worth giving. A dead refresh token
     * (invalid_grant) needs somebody to re-authorize and will not fix itself, so
     * "please try again" is the wrong advice. storageQuotaExceeded means the
     * account holding the vault cannot own files — the exact failure the move
     * off the service account exists to prevent. Both are logged in full either
     * way.
     */
    const named = friendlyDriveError(message);
    if (named) {
      logUnmapped('documents/upload', message);
      return bad(502, named);
    }

    /*
     * Everything else: Drive's own error text can carry the service-account
     * identity and root folder ids, and it means nothing to the person who tried
     * to upload a scan. It goes to the server log with a reference they can
     * quote.
     */
    const ref = logUnmapped('documents/upload', message);
    return bad(502, `Google Drive could not accept the file. Please try again. (ref ${ref})`);
  }
}
