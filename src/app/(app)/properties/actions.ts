'use server';

import { ensureEntityFolder, friendlyDriveError } from '@/lib/drive';
import { friendlyDbError, logUnmapped } from '@/lib/errors';
import { parseMoney } from '@/lib/format';
import { createServerSupabase } from '@/lib/supabase/server';
import type { PropertyType } from '@/lib/types';
import type { DriveWarningCode } from '@/lib/drive-warning';

/**
 * Property creation runs as a Server Action for one reason only: creating the
 * property's Google Drive subfolder needs GOOGLE_SERVICE_ACCOUNT_KEY, which must
 * never reach the browser (Build Spec Section 3 / 8).
 *
 * The database insert itself goes through the user's own session, so RLS decides
 * whether they may create a property — this action performs no permission check
 * of its own.
 */

export type CreateResult =
  | { ok: true; id: string; warning?: string; warningCode?: DriveWarningCode }
  | { ok: false; error: string };

/*
 * CAM charges, typed by a person. `12,000` and `₹12,000` are both ordinary ways
 * to write it here, and Number() reads both as NaN — which this function then
 * turned into null, so the figure was dropped at creation with no message.
 * parseMoney is the same parser every other money field in the app uses.
 */
function numberOrNull(value: FormDataEntryValue | null): number | null {
  return parseMoney(String(value ?? ''));
}

export async function createProperty(formData: FormData): Promise<CreateResult> {
  const name = String(formData.get('name') ?? '').trim();
  const type = String(formData.get('type') ?? '') as PropertyType;
  const address = String(formData.get('address') ?? '').trim();

  if (!name) return { ok: false, error: 'Please enter a property name.' };
  if (!['residential', 'commercial', 'industrial'].includes(type)) {
    return { ok: false, error: 'Please choose a property type.' };
  }

  // Type-specific extras. Only commercial collects CAM / escalation terms
  // (Section 7.1); everything else keeps the form as short as possible.
  const typeSpecific: Record<string, unknown> = {};
  if (type === 'commercial') {
    const cam = numberOrNull(formData.get('cam_charges'));
    const camTerms = String(formData.get('cam_terms') ?? '').trim();
    const escalation = String(formData.get('escalation_clause') ?? '').trim();
    if (cam !== null) typeSpecific.cam_charges = cam;
    if (camTerms) typeSpecific.cam_terms = camTerms;
    if (escalation) typeSpecific.escalation_clause = escalation;
  }

  const supabase = await createServerSupabase();
  const { data, error } = await supabase
    .from('properties')
    .insert({
      name,
      type,
      address: address || null,
      type_specific_fields: typeSpecific,
    })
    .select('id')
    .single();

  if (error || !data) return { ok: false, error: friendlyDbError(error?.message) };

  // Auto-create the Drive subfolder (Section 7.6). A Drive failure must not lose
  // the property: the folder is created lazily on first upload instead, so this
  // degrades to a warning rather than an error.
  try {
    const folderId = await ensureEntityFolder('property', data.id, name);

    // Supabase returns query errors, it does not throw them, so this has to be
    // inspected — otherwise a failed write reports the folder as created.
    const { error: folderError } = await supabase
      .from('properties')
      .update({ drive_folder_id: folderId })
      .eq('id', data.id);

    if (folderError) {
      return {
        ok: true,
        id: data.id,
        warning:
          'The property was saved and its Drive folder was created, but the link to it could not be stored. "Open in Drive" will start working after the first document upload.',
        warningCode: 'link' as const,
      };
    }

    return { ok: true, id: data.id };
  } catch (cause) {
    /*
     * A Drive failure must not lose the property, so this stays a warning either
     * way — but a dead refresh token is not a transient blip and "it will be
     * created on first upload" would be a lie about it. Name the ones that have
     * an answer, and log the rest.
     */
    const message = cause instanceof Error ? cause.message : 'Unknown error';
    const named = friendlyDriveError(message);
    logUnmapped('properties/createDriveFolder', message);

    return {
      ok: true,
      id: data.id,
      warning: named
        ? `The property was saved, but its Google Drive folder could not be created. ${named}`
        : 'The property was saved, but its Google Drive folder could not be created. It will be created the first time a document is uploaded.',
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
