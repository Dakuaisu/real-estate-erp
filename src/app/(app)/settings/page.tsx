'use client';

import { useEffect, useState } from 'react';
import { Field, Fieldset, PageHeader, Panel, Radio } from '@/components/ui';
import { readWhatsAppRoute, writeWhatsAppRoute, type WhatsAppRoute } from '@/lib/whatsapp';

/**
 * Settings that belong to this browser, not to the account.
 *
 * Nothing here is stored in the database, and that is the point rather than a
 * shortcut. How WhatsApp opens depends on what is installed on THE MACHINE IN
 * FRONT OF YOU — a manager on a Windows 7 laptop and an owner on a new Mac need
 * different answers to the same question, and they may well share a login. A
 * per-account setting would make one of them wrong every time.
 *
 * So it lives in this browser's local storage. Signing out does not clear it,
 * and neither does anybody else's choice on another machine.
 *
 * Available to every role. There is nothing to authorise: no read, no write, no
 * data. Putting it behind owner_admin would only mean staff could not fix a
 * setting that governs their own laptop.
 */
export default function SettingsPage() {
  return (
    <div className="max-w-2xl">
      <PageHeader
        title="Settings"
        subtitle="These apply to this browser only"
        breadcrumbs={[{ label: 'Settings' }]}
      />
      <WhatsAppRouteSetting />
    </div>
  );
}

function WhatsAppRouteSetting() {
  /*
   * null until after mount, and the panel renders its choices only once it is
   * known. localStorage does not exist while this renders on the server, so
   * seeding state from it would make the first client render disagree with the
   * server's markup and React would discard the tree.
   */
  const [route, setRoute] = useState<WhatsAppRoute | null>(null);

  useEffect(() => setRoute(readWhatsAppRoute()), []);

  function choose(next: WhatsAppRoute) {
    writeWhatsAppRoute(next);
    setRoute(next);
  }

  return (
    <Panel
      title="Sending reminders"
      description="Where a reminder opens when you press Message on an agreement."
    >
      <Fieldset>
        <Field label="Open WhatsApp in" className="md:col-span-2">
          {route === null ? (
            <p className="text-sm text-ink-subtle">Loading…</p>
          ) : (
            <div className="space-y-3">
              <Radio
                name="whatsapp-route"
                value="web-new-tab"
                checked={route === 'web-new-tab'}
                onChange={() => choose('web-new-tab')}
                label="A new tab, each time"
                hint="Opens the conversation in a new browser tab with the message already written. Simple, but WhatsApp does not let one tab be reused, so chasing twenty tenants leaves twenty tabs."
              />
              <Radio
                name="whatsapp-route"
                value="web-same-tab"
                checked={route === 'web-same-tab'}
                onChange={() => choose('web-same-tab')}
                label="This tab, and Back to return"
                hint="This tab goes to WhatsApp Web. Send, then press your browser's Back button to come straight back to where you were. Exactly one tab, always."
              />
              <Radio
                name="whatsapp-route"
                value="copy"
                checked={route === 'copy'}
                onChange={() => choose('copy')}
                label="Just copy the message"
                hint="Opens nothing at all — the message goes to your clipboard. Best if you already keep WhatsApp Web open in a pinned tab: switch to it, find the tenant, paste. You find the chat yourself."
              />
              <Radio
                name="whatsapp-route"
                value="app"
                checked={route === 'app'}
                onChange={() => choose('app')}
                label="The WhatsApp desktop app"
                hint="Fastest, and opens no browser tab — but only where the app is installed. It needs Windows 10 or newer, or a Mac; there is no WhatsApp desktop app for Windows 7. Choosing it without the app makes Message appear to do nothing."
              />
            </div>
          )}
        </Field>
      </Fieldset>

      {/*
        Said plainly rather than left to be discovered. The desktop option is the
        only one that can silently do nothing, and the person most likely to pick
        it is the person who has just read that it is faster.
      */}
      <p className="mt-4 border-t border-line pt-4 text-sm text-ink-muted">
        Reminders always skip WhatsApp&rsquo;s &ldquo;Continue to Chat&rdquo; page and go straight to
        the conversation. On a phone they open the WhatsApp app directly, whatever is chosen here.
      </p>
      {/*
        Said plainly because it is the question people arrive with, and because
        the honest answer is not obvious: browsers give a page no way to find,
        list or attach to a tab it did not open — only an extension can. The one
        handle a page does get is severed by a header WhatsApp sends.
      */}
      <p className="mt-2 text-sm text-ink-muted">
        A web page cannot find a WhatsApp tab you already have open, or reuse one it opened earlier
        — browsers do not allow it, and nothing here can change that. The two middle options above
        are the ones that keep your tabs under control.
      </p>
    </Panel>
  );
}
