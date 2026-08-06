/**
 * Why a record saved but its Drive folder did not — as a code, not a sentence.
 *
 * The wording used to travel in the URL as ?drive_warning=<text> and was
 * rendered straight into a banner. That let anybody who could get a staff member
 * to open a link put words of their choosing inside a notice the application
 * vouches for — "your account is suspended, call this number" in the same
 * styling as everything else on the page. It is rendered as a text node, so not
 * XSS; spoofing on a screen people trust is reason enough.
 *
 * The code keeps the distinction that actually mattered. An expired refresh
 * token is not a transient blip, and the generic "it will be created the first
 * time a document is uploaded" is a lie about it — which is the whole reason the
 * text was surfaced in the first place. The wording now lives here, where the
 * person sending the link cannot choose it.
 */
export type DriveWarningCode = 'link' | 'reconnect' | 'later';

const MESSAGES: Record<DriveWarningCode, { property: string; tenant: string }> = {
  link: {
    property:
      'The property was saved and its Drive folder was created, but the link to it could not be stored. "Open in Drive" will start working after the first document upload.',
    tenant:
      'The tenant was saved and their Drive folder was created, but the link to it could not be stored. "Open in Drive" will start working after the first document upload.',
  },
  reconnect: {
    property:
      'The property was saved, but its Google Drive folder could not be created. Google Drive needs to be reconnected — ask an administrator to re-authorise it.',
    tenant:
      'The tenant was saved, but their Google Drive folder could not be created. Google Drive needs to be reconnected — ask an administrator to re-authorise it.',
  },
  later: {
    property:
      'The property was saved, but its Google Drive folder could not be created. It will be created the first time a document is uploaded.',
    tenant:
      'The tenant was saved, but their Google Drive folder could not be created. It will be created the first time a document is uploaded.',
  },
};

/**
 * The message for a code, or null when the value is not one we issued.
 *
 * Unrecognised means the URL was hand-written, so nothing is shown at all —
 * silence is the right answer to a made-up code, and it is what stops this
 * being an open text field again.
 */
export function driveWarningMessage(
  code: string | null | undefined,
  subject: 'property' | 'tenant',
): string | null {
  if (!code) return null;
  return code in MESSAGES ? MESSAGES[code as DriveWarningCode][subject] : null;
}
