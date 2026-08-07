'use client';

import { useEffect, useState } from 'react';
import { Button, ExternalButtonLink } from '@/components/ui';
import {
  buildReminderMessage,
  buildWhatsAppLink,
  openWhatsApp,
  type ReminderContext,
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
 * Modified clicks are left entirely alone.
 *
 * Cmd/Ctrl-click, Shift-click and middle-click all mean "I want this somewhere
 * of my choosing" — hijacking them into the shared tab would be worse than the
 * interstitial this replaces. Only an ordinary left click is redirected.
 */
function whatsAppClickHandler(
  phone: string,
  message: string,
  onCopied?: () => void,
) {
  return (event: React.MouseEvent<HTMLAnchorElement>) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) {
      return;
    }
    // Acted on first, prevented second: on a blocked popup we do nothing at all
    // and let the anchor's own href carry the click, rather than leaving this
    // tab sitting there having apparently ignored the press.
    const outcome = openWhatsApp(phone, message);
    if (outcome === 'blocked') return;
    event.preventDefault();
    if (outcome === 'copied') onCopied?.();
  };
}

/**
 * "Copied" for two seconds, then back.
 *
 * A copy is the one outcome with nothing to show for itself — no tab appears,
 * no page changes — so without this the button looks broken to anyone who has
 * chosen that route.
 */
function useCopiedFlash(): [boolean, () => void] {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const t = window.setTimeout(() => setCopied(false), 2000);
    return () => window.clearTimeout(t);
  }, [copied]);
  return [copied, () => setCopied(true)];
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
  const [copied, flash] = useCopiedFlash();
  const onClick = whatsAppClickHandler(
    context.tenantPhone,
    buildReminderMessage(context),
    flash,
  );

  return (
    <ExternalButtonLink
      href={buildWhatsAppLink(context)}
      onClick={onClick}
      variant="whatsapp"
      full={full}
      size={size}
      aria-label={`Message ${context.tenantName} on WhatsApp`}
    >
      {copied ? 'Copied' : 'Message'}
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
  const [copied, flash] = useCopiedFlash();
  const onClick = whatsAppClickHandler(context.tenantPhone, message, flash);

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
          onClick={onClick}
          variant="whatsapp"
          className="sm:flex-1"
          aria-label={`Message ${context.tenantName} on WhatsApp`}
        >
          {copied ? 'Copied — paste it into WhatsApp' : 'Message on WhatsApp'}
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
