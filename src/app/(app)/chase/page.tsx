'use client';

import Link from 'next/link';
import { useQuery } from '@tanstack/react-query';
import { useCallback, useEffect, useState } from 'react';
import { SkeletonForm } from '@/components/skeletons';
import {
  Button,
  ButtonLink,
  EmptyState,
  ErrorState,
  PageHeader,
  Panel,
} from '@/components/ui';
import { advanceChase, clearChase, readChaseQueue, rewindChase } from '@/lib/chase';
import { formatDate, formatMoney } from '@/lib/format';
import { LIST_LIMIT, keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import type { FollowUpRow } from '@/lib/types';
import { buildReminderMessage, openWhatsApp } from '@/lib/whatsapp';

/**
 * Chase everyone on the follow-up list, one after another.
 *
 * The cost of chasing twenty tenants was never the twenty messages. It was the
 * twenty round trips: find the tenant, open them, press Message, send, come
 * back, remember who you had already done, find the next one. This screen
 * removes all of that except the sending.
 *
 * This tab stays where it is. WhatsApp opens in a second tab and every reminder
 * after the first re-points that same tab, so a round of chasing leaves two tabs
 * open rather than twenty-one. Switch back here and the next tenant is already
 * on screen — there is no Back button in the loop and nothing to remember.
 *
 * Nothing is recorded. The queue lives in this tab's sessionStorage and is gone
 * when the tab closes. A stored history of who was reminded and when would be
 * the beginning of the reminder cycles Section 11 rules out, and this is not
 * that: it is a place-marker for one sitting.
 */
export default function ChasePage() {

  /*
   * Read after mount, and again on `pageshow`.
   *
   * The position now advances in React, because this page is never left — so
   * `pageshow` is belt and braces rather than the mechanism: it covers the user
   * who navigates away to log a payment and comes back, where a browser
   * restoring this page from the back/forward cache does not re-run effects and
   * would otherwise show a stale position.
   */
  const [queue, setQueue] = useState<{ leaseIds: string[]; position: number } | null>(null);
  // A copy shows nothing on screen by itself, so the flow has to say so or it
  // reads as a dead button.
  const [copied, setCopied] = useState(false);

  const refresh = useCallback(() => setQueue(readChaseQueue()), []);

  useEffect(() => {
    refresh();
    const onShow = () => refresh();
    window.addEventListener('pageshow', onShow);
    return () => window.removeEventListener('pageshow', onShow);
  }, [refresh]);

  /*
   * The same key and the same call the follow-up list makes, so arriving here
   * from it finds every row already in the cache and this screen draws with no
   * wait. The queue holds ids only; the figures are read from here, which also
   * means a payment logged mid-round is reflected on the next tenant rather
   * than a snapshot taken when chasing began.
   */
  const { data, error, isPending, refetch } = useQuery({
    queryKey: keys.followUp,
    queryFn: () => rpc<FollowUpRow[]>('get_follow_up_today', undefined, { limit: LIST_LIMIT }),
  });

  const header = <PageHeader title="Chasing" backHref="/" breadcrumbs={[{ label: 'Chasing' }]} />;

  if (error && !data) {
    return (
      <div className="max-w-2xl">
        {header}
        <ErrorState
          title="Could not load the follow-up list"
          action={<Button onClick={() => void refetch()}>Try again</Button>}
        >
          {error.message}
        </ErrorState>
      </div>
    );
  }

  if (isPending || queue === null) {
    return (
      <div className="max-w-2xl">
        {header}
        <SkeletonForm fields={3} label="Loading" />
      </div>
    );
  }

  const rows = data ?? [];
  const total = queue.leaseIds.length;

  if (total === 0) {
    return (
      <div className="max-w-2xl">
        {header}
        <EmptyState
          title="Nothing to chase"
          action={<ButtonLink href="/">Back to the follow-up list</ButtonLink>}
        >
          Start from the follow-up list — the button there queues everybody on it.
        </EmptyState>
      </div>
    );
  }

  if (queue.position >= total) {
    return (
      <div className="max-w-2xl">
        {header}
        <EmptyState
          title={`Finished — ${total} ${total === 1 ? 'tenant' : 'tenants'}`}
          action={
            <ButtonLink
              href="/"
              onClick={() => {
                clearChase();
              }}
            >
              Back to the follow-up list
            </ButtonLink>
          }
        >
          You have been through the whole list. The follow-up list will drop each tenant as their
          payment is recorded.
        </EmptyState>
      </div>
    );
  }

  const leaseId = queue.leaseIds[queue.position];
  const row = rows.find((r) => r.lease_id === leaseId);

  /*
   * A tenant who has fallen off the list since chasing began — most often
   * because somebody has just recorded their payment. Skipping past them is the
   * only sensible reading, and saying so is better than a blank card.
   */
  if (!row) {
    return (
      <div className="max-w-2xl">
        {header}
        <Progress position={queue.position} total={total} />
        <Panel title="No longer on the list">
          <p className="text-sm text-ink-muted">
            This tenant has come off the follow-up list since you started — usually because their
            payment has been recorded.
          </p>
          <div className="mt-4">
            <Button onClick={() => setQueue(advanceChase())}>Next tenant</Button>
          </div>
        </Panel>
      </div>
    );
  }

  const context = {
    tenantName: row.tenant_name,
    tenantPhone: row.tenant_phone,
    propertyName: row.property_name,
    unitLabel: row.unit_label,
    totalOutstanding: Number(row.total_outstanding),
    oldestUnpaidDueDate: row.oldest_unpaid_due_date,
    expectedPaymentDate: row.expected_payment_date,
  };
  const message = buildReminderMessage(context);

  function send() {
    /*
     * Open first, and only move on if it actually opened.
     *
     * openWhatsApp returns false when the browser blocked the popup, and
     * advancing then would skip somebody who was never messaged — which is the
     * one failure here that costs money rather than time. The window.open call
     * has to happen inside the click for the browser to allow it at all, so
     * this ordering is forced as well as correct.
     */
    const outcome = openWhatsApp(context.tenantPhone, message);
    if (outcome === 'blocked') return;
    if (outcome === 'copied') setCopied(true);
    setQueue(advanceChase());
  }

  return (
    <div className="max-w-2xl">
      {header}
      <Progress position={queue.position} total={total} />

      <Panel
        title={row.tenant_name}
        description={`${row.unit_label}, ${row.property_name}`}
        actions={
          <span className="numeric text-base font-semibold text-critical">
            {formatMoney(row.total_outstanding)}
          </span>
        }
      >
        <p className="text-sm text-ink-muted">
          {row.expected_payment_date
            ? `Said they would pay by ${formatDate(row.expected_payment_date)}.`
            : row.oldest_unpaid_due_date
              ? `Oldest amount due since ${formatDate(row.oldest_unpaid_due_date)}.`
              : 'Payment outstanding.'}
        </p>

        <p className="mt-3 whitespace-pre-wrap rounded-control border border-line bg-sunken px-3 py-2.5 text-sm text-ink-muted">
          {message}
        </p>

        <div className="mt-4 flex flex-col gap-2 sm:flex-row">
          <Button variant="whatsapp" className="sm:flex-1" onClick={send}>
            Message on WhatsApp
          </Button>
          <Button variant="secondary" onClick={() => setQueue(advanceChase())}>
            Skip
          </Button>
        </div>

        {/*
          Said outright, because a person who does not know it will hunt for a
          Back button that is not part of this loop.
        */}
        <p className="mt-3 text-xs text-ink-subtle">
          {copied
            ? 'Message copied. Paste it into WhatsApp, then come back — the next tenant is already showing.'
            : 'Send it in WhatsApp, then come back here — the next tenant will already be showing. Change how WhatsApp opens in Settings.'}
        </p>
      </Panel>

      <div className="mt-4 flex items-center gap-4">
        {queue.position > 0 ? (
          <Button variant="ghost" size="sm" onClick={() => setQueue(rewindChase())}>
            Back one
          </Button>
        ) : null}
        <Link
          href="/"
          onClick={() => clearChase()}
          className="rounded-sm text-sm font-medium text-ink-muted underline-offset-2 hover:text-ink hover:underline"
        >
          Stop chasing
        </Link>
        <ButtonLink href={`/leases/${row.lease_id}`} variant="ghost" size="sm">
          Open agreement
        </ButtonLink>
      </div>
    </div>
  );
}

function Progress({ position, total }: { position: number; total: number }) {
  const done = position;
  const pct = total === 0 ? 0 : Math.round((done / total) * 100);
  return (
    <div className="mb-4">
      <div className="flex items-baseline justify-between">
        <span className="text-sm font-medium text-ink">
          {done + 1} of {total}
        </span>
        <span className="text-sm text-ink-subtle">{done} done</span>
      </div>
      {/*
        aria-hidden on the bar itself: the line above already states the
        position in words, and a progressbar role here would have a screen
        reader announce the same fact twice on every step.
      */}
      <div aria-hidden className="mt-1.5 h-1.5 overflow-hidden rounded-full bg-sunken">
        <div className="h-full rounded-full bg-accent transition-all" style={{ width: `${pct}%` }} />
      </div>
    </div>
  );
}
