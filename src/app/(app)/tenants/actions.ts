'use server';

import { ensureEntityFolder, friendlyDriveError } from '@/lib/drive';
import { friendlyDbError, logUnmapped } from '@/lib/errors';
import { normaliseIndianPhone } from '@/lib/phone';
import { createServerSupabase } from '@/lib/supabase/server';
import type { DriveWarningCode } from '@/lib/drive-warning';

/**
 * Tenant creation is a Server Action for the same single reason as properties:
 * the Drive subfolder needs the service account key (Build Spec Section 3 / 8).
 * Authorization is still RLS — the insert runs as the signed-in user.
 */

export type CreateResult =
  | { ok: true; id: string; warning?: string; warningCode?: DriveWarningCode }
  | { ok: false; error: string };

export async function createTenant(formData: FormData): Promise<CreateResult> {
  const name = String(formData.get('name') ?? '').trim();
  const phoneInput = String(formData.get('phone') ?? '');
  const email = String(formData.get('email') ?? '').trim();

  if (!name) return { ok: false, error: 'Please enter the tenant name.' };

  const phone = normaliseIndianPhone(phoneInput);
  if (!phone) {
    return {
      ok: false,
      error: 'Enter a valid mobile number — 10 digits, or with country code like +919876543210.',
    };
  }

  const supabase = await createServerSupabase();
  const { data, error } = await supabase
    .from('tenants')
    .insert({ name, phone, email: email || null })
    .select('id')
    .single();

  if (error || !data) return { ok: false, error: friendlyDbError(error?.message) };

  try {
    const folderId = await ensureEntityFolder('tenant', data.id, name);

    // Supabase returns query errors, it does not throw them, so this has to be
    // inspected — otherwise a failed write reports the folder as created.
    const { error: folderError } = await supabase
      .from('tenants')
      .update({ drive_folder_id: folderId })
      .eq('id', data.id);

    if (folderError) {
      return {
        ok: true,
        id: data.id,
        warning:
          'The tenant was saved and their Drive folder was created, but the link to it could not be stored. "Open in Drive" will start working after the first document upload.',
        warningCode: 'link' as const,
      };
    }

    return { ok: true, id: data.id };
  } catch (cause) {
    /*
     * A Drive failure must not lose the tenant, so this stays a warning either
     * way — but a dead refresh token is not a transient blip and "it will be
     * created on first upload" would be a lie about it. Name the ones that have
     * an answer, and log the rest.
     */
    const message = cause instanceof Error ? cause.message : 'Unknown error';
    const named = friendlyDriveError(message);
    logUnmapped('tenants/createDriveFolder', message);

    return {
      ok: true,
      id: data.id,
      warning: named
        ? `The tenant was saved, but their Google Drive folder could not be created. ${named}`
        : 'The tenant was saved, but their Google Drive folder could not be created. It will be created the first time a document is uploaded.',
      /*
       * A CODE travels in the URL, not the sentence.
       *
       * The sentence used to be passed through ?drive_warning= and rendered
       * verbatim, which let anybody put arbitrary text inside a banner the app
       * vouches for — "call this number to restore access" in the same styling
       * as everything else on the page. Not XSS; it is rendered as a text node.
       * Spoofing is enough of a reason on its own.
       *
       * The code carries the DISTINCTION that mattered — a dead refresh token
       * is not a transient blip, and telling somebody it will sort itself out
       * on first upload would be a lie — while the wording stays in the app,
       * where it cannot be chosen by whoever sent the link.
       */
      warningCode: (named ? 'reconnect' : 'later') as DriveWarningCode,
    };
  }
}
