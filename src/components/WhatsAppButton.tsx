'use client';

import { useEffect, useState } from 'react';
import { Button, ExternalButtonLink } from '@/components/ui';
import {
  buildReminderMessage,
  buildWhatsAppLink,
  handleWhatsAppLinkClick,
  type ReminderContext,
  type WhatsAppOutcome,
} from '@/lib/whatsapp';

/**
 * WhatsApp click-to-chat only (Build Spec Section 7.5).
 *
 * These build a wa.me URL and nothing else. There is no WhatsApp Business API, no
 * BSP, no message sending, no delivery or read tracking — the staff member reviews
 * the pre-filled text in WhatsApp and sends it themselves. That is the whole
 * feature, deliberately (Section 11).
 *
 * The href is always the wa.me link, so middle-click, right-click → open in new
 * tab, and any JavaScript failure all still work. On top of that, a plain left
 * click hands the chat to the WhatsApp DESKTOP APP, falling back to
 * web.whatsapp.com only when no app answers. See lib/whatsapp.ts: the app is
 * both the fastest route and the only one that does not leave a browser tab per
 * reminder, because a named tab cannot be reused once WhatsApp Web severs the
 * browsing context group.
 */

/**
 * "Copied" for two seconds, then back.
 *
 * A copy is the one outcome with nothing to show for itself — no tab appears,
 * no page changes — so without this the button looks broken to anyone who has
 * chosen that route.
 */
function useCopyFlash() {
  const [result, setResult] = useState<WhatsAppOutcome | null>(null);
  useEffect(() => {
    if (!result) return;
    const t = window.setTimeout(() => setResult(null), 2000);
    return () => window.clearTimeout(t);
  }, [result]);
  return [result, setResult] as const;
}

/**
 * Plain action, for a list row where a preview disclosure would be noise.
 */
export function WhatsAppLink({
  context,
  full = false,
  size = 'md',
}: {
  context: ReminderContext;
  full?: boolean;
  size?: 'md' | 'sm';
}) {
  const [copyResult, flash] = useCopyFlash();

  return (
    <ExternalButtonLink
      href={buildWhatsAppLink(context)}
      onClick={(event) => handleWhatsAppLinkClick(event, context.tenantPhone, buildReminderMessage(context), flash)}
      variant="whatsapp"
      full={full}
      size={size}
      aria-label={`Message ${context.tenantName} on WhatsApp`}
    >
      {copyResult === 'copied' ? 'Copied' : copyResult === 'blocked' ? 'Could not copy' : 'Message'}
    </ExternalButtonLink>
  );
}

/**
 * Action plus a preview of exactly what will be pre-filled. Used on detail
 * screens, where there is room and where checking the wording before opening
 * WhatsApp is worth a tap.
 */
export function WhatsAppButton({ context }: { context: ReminderContext }) {
  const [preview, setPreview] = useState(false);
  const message = buildReminderMessage(context);
  const [copyResult, flash] = useCopyFlash();

  /*
   * Which route this opens — the app or WhatsApp Web — is a per-BROWSER choice
   * and lives on the Settings screen, not here. It was briefly a toggle in this
   * panel, which put a rarely-changed preference permanently beside an action
   * used many times a day, on the busiest screen in the app.
   */

  return (
    <div className="space-y-2">
      <div className="flex flex-col gap-2 sm:flex-row">
        <ExternalButtonLink
          href={buildWhatsAppLink(context)}
          onClick={(event) => handleWhatsAppLinkClick(event, context.tenantPhone, message, flash)}
          variant="whatsapp"
          className="sm:flex-1"
          aria-label={`Message ${context.tenantName} on WhatsApp`}
        >
          {copyResult === 'copied'
            ? 'Copied — paste it into WhatsApp'
            : copyResult === 'blocked' ? 'Could not copy — try again' : 'Message on WhatsApp'}
        </ExternalButtonLink>
        <Button
          type="button"
          variant="secondary"
          onClick={() => setPreview((v) => !v)}
          aria-expanded={preview}
          aria-controls="whatsapp-preview"
        >
          {preview ? 'Hide message' : 'Preview message'}
        </Button>
      </div>

      {preview ? (
        <p
          id="whatsapp-preview"
          className="whitespace-pre-wrap rounded-control border border-line bg-sunken px-3 py-2.5 text-sm text-ink-muted"
        >
          {message}
        </p>
      ) : null}

    </div>
  );
}
