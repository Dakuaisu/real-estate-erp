'use client';

import { useParams, usePathname, useRouter, useSearchParams } from 'next/navigation';
import { keepPreviousData, useQuery } from '@tanstack/react-query';
import { useCallback, useMemo, useState } from 'react';
import { SkeletonDetail } from '@/components/skeletons';
import {
  Button,
  EmptyState,
  ErrorState,
  ExternalButtonLink,
  PageHeader,
  Panel,
  SuccessNote,
} from '@/components/ui';
import { formatDate, formatMoney, formatPeriod, todayInIndiaISO } from '@/lib/format';
import { formatIndianPhone } from '@/lib/phone';
import { keys } from '@/lib/query';
import { statementRentLine } from '@/lib/rent';
import { rpc } from '@/lib/rpc';
import {
  buildStatementMessage,
  handleWhatsAppLinkClick,
  waMeUrl,
  type StatementContext,
  type WhatsAppOutcome,
} from '@/lib/whatsapp';
import {
  DUE_KIND_LABELS,
  type StatementAgreement,
  type StatementLine,
  type TenantStatement,
} from '@/lib/types';

/** "2026-08" for the month containing today. */
function currentMonth(): string {
  return todayInIndiaISO().slice(0, 7);
}

/**
 * A complete "YYYY-MM", which is the only thing this page may ask the database
 * for.
 *
 * Two things arrive here that are not one. `<input type="month">` reports '' for
 * a field that is blank OR half-typed, and ?month= comes off the address bar,
 * where it can be empty or a word. Both used to travel straight into the query,
 * and '' is the dangerous one: it is falsy, so p_month went null and the RPC
 * returned the whole-account statement — under a toggle still reading "One
 * month", above a heading that had relabelled itself "Account statement". Those
 * two documents state different bottom lines on purpose (see below), and this
 * one is argued over with a tenant holding their own copy.
 *
 * It is also not nullish, so `forMonth ?? 'account'` did not catch it and the
 * state got its own cache entry keyed '' holding a second copy of the account
 * statement.
 */
function isMonthValue(value: string | null): value is string {
  return value !== null && /^\d{4}-(0[1-9]|1[0-2])$/.test(value);
}

/**
 * What a line is for. In month mode the period is the heading, so it is left off
 * the line; in account mode it is the only thing distinguishing one row from the
 * eleven others like it.
 */
function lineText(line: StatementLine, withPeriod: boolean): string {
  const what =
    line.kind === 'charge'
      ? (line.label ?? DUE_KIND_LABELS.charge)
      : (DUE_KIND_LABELS[line.kind] ?? 'Rent');

  const meter =
    line.kind === 'electricity' && line.units_consumed !== null && line.rate_per_unit !== null
      ? ` — ${line.units_consumed} units at ${formatMoney(line.rate_per_unit)}`
      : '';

  return withPeriod ? `${what} for ${formatPeriod(line.period_start)}${meter}` : `${what}${meter}`;
}

function place(a: StatementAgreement): string {
  return a.unit_label ? `${a.unit_label}, ${a.property_name ?? ''}`.trim() : (a.property_name ?? '');
}

/**
 * Everything the WhatsApp message needs, assembled from the statement.
 *
 * Lifted out of the render body and memoised at the call site. It maps every
 * agreement and every line, and each line runs lineText(), so for a tenant with
 * two shops and eighteen months of arrears this is a few dozen formatted strings
 * — and the message built from it is several KB. All of it was being rebuilt on
 * every render, including every toggle of the month/account switch, and the
 * message itself twice over: once for the WhatsApp link and once for the
 * preview panel below it.
 *
 * It depends on `data` alone — `isMonth` is read off `data.month` — which is
 * what makes the memo trivially correct.
 */
function statementContext(data: TenantStatement): StatementContext | null {
  if (!data.tenant_phone) return null;
  const isMonth = data.month !== null;
  return {
    tenantName: data.tenant_name,
    tenantPhone: data.tenant_phone,
    monthLabel: data.month ? formatPeriod(data.month) : null,
    agreements: data.agreements.map((a) => ({
      place: place(a),
      lines: a.lines.map(
        (l) => `${lineText(l, !isMonth)}: ${formatMoney(isMonth ? l.amount : l.outstanding)}`,
      ),
      rentLines: (a.rent_months ?? []).map((month) => statementRentLine(month, data.as_of)),
    })),
    totalCharged: Number(data.total_charged),
    totalStillDue: Number(data.total_still_due),
    totalOutstanding: Number(data.total_outstanding),
    oldestUnpaidDueDate: data.oldest_unpaid_due_date,
  };
}

/**
 * One statement, two modes.
 *
 * A month, or the whole account. These began as two pages and two buttons, which
 * was two names for one act — you pick a tenant and produce a statement, and the
 * only question is what it covers.
 *
 * Both cover every agreement the caller can see, so a tenant with two shops gets
 * one sheet with a subtotal each.
 *
 * The difference that matters is the bottom line, and it is not cosmetic. A
 * month's total is what the month CHARGED; for a tenant in arrears that is not
 * what they owe. So month mode says "Total for August" and, only when the two
 * differ, states the account balance separately. Account mode's total IS what
 * they owe and says so. Calling either by the other's name would be wrong in a
 * way that surfaces in an argument with a tenant.
 *
 * Nothing is stored when this is opened, nothing is numbered, and it is not an
 * invoice (Section 11).
 */
export default function TenantStatementPage() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const pathname = usePathname();
  const searchParams = useSearchParams();
  const tenantId = params.id;
  const [copyResult, setCopyResult] = useState<WhatsAppOutcome | null>(null);

  /*
   * Which statement this is, in the URL.
   *
   * ?month= was already READ here and never written back, which meant the sheet
   * on screen could not be refreshed, bookmarked, or sent to the accountant —
   * the one thing anybody wants to do with a statement. Writing it costs a
   * router.replace and makes the address bar say what the page is showing.
   *
   * replace, not push, for the same reason as the list filters: stepping through
   * four months to find the one you want must not put four entries in the way of
   * getting back to the tenant.
   */
  const setStatement = useCallback(
    (changes: Record<string, string | null>) => {
      const next = new URLSearchParams(searchParams.toString());
      for (const [key, value] of Object.entries(changes)) {
        if (value === null) next.delete(key);
        else next.set(key, value);
      }
      const qs = next.toString();
      router.replace(qs ? `${pathname}?${qs}` : pathname, { scroll: false });
    },
    [router, pathname, searchParams],
  );

  /*
   * Account mode is the default, so it writes nothing at all and the plain
   * /tenants/{id}/statement stays plain. `?month=` on its own still means month
   * mode, because that is the shape of every statement link sent before this
   * page learned to write one — but only when it names a month. A `?month=` that
   * is blank or unparseable is treated as absent rather than obeyed, the same
   * way the list screens ignore a filter value they have no option for.
   */
  const modeParam = searchParams.get('mode');
  const urlMonth = searchParams.get('month');
  const linkedMonth = isMonthValue(urlMonth) ? urlMonth : null;
  const mode: 'month' | 'account' =
    modeParam === 'month' || (modeParam === null && linkedMonth !== null) ? 'month' : 'account';

  /*
   * The month field keeps its own copy — it is an input, and React does not
   * promise a value updated inside a transition (which is what router.replace
   * dispatches) reaches one in time. Same reason as the search box on the tenant
   * list; the note there has the detail.
   */
  const [month, setMonth] = useState(() => linkedMonth ?? currentMonth());

  /*
   * And the statement keeps a second copy, because the box and the document are
   * not the same thing.
   *
   * The box is allowed to be empty for as long as somebody is retyping it — that
   * is what a month input does between segments. The document is not: a
   * statement covering nothing is not a statement, and the moment this went ''
   * the page silently produced the account statement instead (see isMonthValue).
   * So a blank box means "still choosing", the last month actually chosen stays
   * on screen, and the toggle and the heading cannot end up naming different
   * documents.
   */
  const [chosenMonth, setChosenMonth] = useState(month);

  function showMonth(value: string) {
    setMonth(value);
    // A half-typed or cleared box is not a request for a different statement, so
    // nothing else moves: no mode change, no URL rewrite, no refetch.
    if (!isMonthValue(value)) return;
    setChosenMonth(value);
    /*
     * The month is written even when it is the month we are in — the one place
     * the "leave the default out of the URL" rule is wrong. That default is not
     * a constant, it is "whenever you open this", so a link saying only
     * ?mode=month is a September statement in September and an August one in
     * August. That is not something you can send to an accountant.
     */
    setStatement({ mode: 'month', month: value });
  }

  function showAccount() {
    setStatement({ mode: null, month: null });
  }

  const forMonth = mode === 'month' ? chosenMonth : null;

  const { data, error, isPending } = useQuery({
    queryKey: [...keys.tenant(tenantId), 'statement', forMonth ?? 'account'],
    queryFn: () =>
      rpc<TenantStatement | null>('get_tenant_statement', {
        p_tenant_id: tenantId,
        // null is not "no month chosen", it is the request for the account
        // statement — which is why forMonth is a month or null and never ''.
        p_month: forMonth !== null ? `${forMonth}-01` : null,
      }),
    /*
     * The month picker is part of the query key, so every step of the spinner
     * used to drop the whole page back to a skeleton. Scrubbing through months
     * is a normal thing to do here — that is what the control is for — and the
     * flash made it feel broken. Holding the previous statement on screen while
     * the next one loads is one line and changes nothing about correctness: the
     * data is still refetched, it is just not replaced by nothing first.
     */
    placeholderData: keepPreviousData,
  });

  // Both derived from `data` alone, and both expensive enough to be worth it.
  // See statementContext() above.
  const context = useMemo(() => (data ? statementContext(data) : null), [data]);
  const message = useMemo(() => (context ? buildStatementMessage(context) : ''), [context]);
  const whatsappHref = useMemo(
    () => (context ? waMeUrl(context.tenantPhone, message) : ''),
    [context, message],
  );

  const header = (
    <PageHeader
      title="Statement"
      subtitle={data?.tenant_name ?? undefined}
      breadcrumbs={[
        { label: 'Tenants', href: '/tenants' },
        { label: data?.tenant_name ?? 'Tenant', href: `/tenants/${tenantId}` },
        { label: 'Statement' },
      ]}
      backHref={`/tenants/${tenantId}`}
    />
  );

  const controls = (
    <div className="mb-4 flex flex-wrap items-end gap-3 print:hidden">
      <div className="flex flex-col gap-1">
        <span className="text-sm font-medium text-ink">Covering</span>
        <div className="inline-flex rounded-control border border-line bg-surface p-0.5">
          {/*
            Switched back on with the month the statement is for, not whatever is
            in the box — the box may be mid-edit, and a toggle that refuses to
            switch because a field it is not attached to is blank is a dead
            button. Pressing it also puts that month back in the box.
          */}
          <ModeButton active={mode === 'month'} onClick={() => showMonth(chosenMonth)}>
            One month
          </ModeButton>
          <ModeButton active={mode === 'account'} onClick={showAccount}>
            Everything pending
          </ModeButton>
        </div>
      </div>

      {mode === 'month' ? (
        <label className="flex flex-col gap-1">
          <span className="text-sm font-medium text-ink">Month</span>
          <input
            type="month"
            value={month}
            onChange={(e) => showMonth(e.target.value)}
            className="h-10 rounded-control border border-line bg-surface px-3 text-[0.9375rem] text-ink focus:border-accent focus:outline-none focus:ring-2 focus:ring-accent/20"
          />
        </label>
      ) : null}
    </div>
  );

  if (isPending) {
    return (
      <div className="max-w-3xl">
        {header}
        {controls}
        <SkeletonDetail />
      </div>
    );
  }

  if (error) {
    return (
      <div className="max-w-3xl">
        {header}
        {controls}
        <ErrorState title="Could not prepare the statement">{error.message}</ErrorState>
      </div>
    );
  }

  if (!data) {
    return (
      <div className="max-w-3xl">
        {header}
        <EmptyState title="Not available">
          This tenant either does not exist or is not one of yours.
        </EmptyState>
      </div>
    );
  }

  const isMonth = data.month !== null;
  const monthLabel = data.month ? formatPeriod(data.month) : null;

  const charged = Number(data.total_charged);
  const stillDue = Number(data.total_still_due);
  const outstanding = Number(data.total_outstanding);
  const credit = Number(data.total_credit);

  /** The figure this statement is about, and what to call it. */
  const headlineAmount = isMonth ? charged : outstanding;
  const headlineLabel = isMonth ? `Electricity and charges for ${monthLabel}` : 'Electricity and charges still due';

  const nothingToShow = data.agreements.length === 0;
  /*
    Nothing on the sheet AND agreements exist that this reader cannot reach.
    Distinguishes "settled" from "not mine to say" — see the empty state below.
  */
  const statement = data;
  const allHidden = nothingToShow && (data.hidden_lease_count ?? 0) > 0;

  return (
    <div className="max-w-3xl">
      <div className="print:hidden">{header}</div>
      {controls}

      <div className="mb-4 flex flex-wrap items-center gap-3 print:hidden">
        <Button variant="secondary" disabled={nothingToShow} onClick={() => window.print()}>
          Print or save as PDF
        </Button>
        {context && !nothingToShow ? (
          <ExternalButtonLink
            href={whatsappHref}
            /*
              Same fast path as the reminder buttons: a plain left click opens
              web.whatsapp.com/send directly, in the one shared WhatsApp tab,
              instead of going through wa.me's "Continue to Chat" page. The href
              stays wa.me so modified clicks and a JavaScript failure still work.
              A statement is the longest message the app sends, which makes the
              two saved page loads worth the most here.
            */
            onClick={(event) => handleWhatsAppLinkClick(event, context.tenantPhone, message, setCopyResult)}
            variant="whatsapp"
            aria-label={`Send this statement to ${data.tenant_name} on WhatsApp`}
          >
            Send on WhatsApp
          </ExternalButtonLink>
        ) : null}
        <span className="text-sm text-ink-muted" aria-live="polite">
          {copyResult === 'copied' ? 'Copied to clipboard.' : copyResult === 'blocked' ? 'Could not copy the statement.' : null}
        </span>
      </div>

      {nothingToShow ? (
        /*
          A statement is deliberately scoped to the agreements the reader can
          reach — a manager holding one of three units gets a statement for that
          one, by design. What is NOT allowed is asserting payment on the
          strength of a scope. With every agreement on somebody else's property
          there is nothing here to add up, and "has paid everything raised
          against them" would be a claim about money this reader cannot see.
        */
        allHidden ? (
          <EmptyState title="No agreements you can see">
            {statement.hidden_lease_count === 1
              ? 'This tenant’s agreement is on a property you do not manage, so there is no statement to draw here.'
              : `This tenant’s ${statement.hidden_lease_count} agreements are on properties you do not manage, so there is no statement to draw here.`}
          </EmptyState>
        ) : (
          <EmptyState
            title={isMonth ? `No entries for ${monthLabel}` : 'No pending items'}
          >
            {isMonth
              ? 'No rent, electricity or charges were raised for this tenant that month. Pick another month above.'
              : 'There are no due rent reminders or unpaid bills on this statement.'}
          </EmptyState>
        )
      ) : (
        <article className="rounded-panel border border-line bg-surface p-6 print:rounded-none print:border-0 print:p-0">
          <header className="border-b border-line pb-4">
            <h1 className="text-xl font-semibold tracking-tight text-ink">
              {isMonth ? `Statement for ${monthLabel}` : 'Account statement'}
            </h1>
            <dl className="mt-3 grid grid-cols-1 gap-x-6 gap-y-1 text-[0.9375rem] sm:grid-cols-2">
              <Row label="Tenant" value={data.tenant_name} />
              <Row label="As at" value={formatDate(data.as_of)} />
              {data.tenant_phone ? (
                <Row label="Mobile" value={formatIndianPhone(data.tenant_phone)} />
              ) : null}
              {!isMonth && data.oldest_unpaid_due_date ? (
                <Row
                  label="Oldest amount due since"
                  value={formatDate(data.oldest_unpaid_due_date)}
                />
              ) : null}
            </dl>
          </header>

          {data.agreements.map((agreement) => (
            <section key={agreement.lease_id} className="mt-5">
              <h2 className="text-[0.9375rem] font-semibold text-ink">{place(agreement)}</h2>

              {(agreement.rent_months ?? []).length > 0 ? (
                <ul className="mt-2 space-y-1 text-[0.9375rem] text-ink">
                  {agreement.rent_months.map((month) => (
                    <li key={month.period_start}>{statementRentLine(month, data.as_of)}</li>
                  ))}
                </ul>
              ) : null}

              {agreement.lines.length > 0 ? <table className="mt-2 w-full text-[0.9375rem]">
                <thead>
                  <tr className="border-b border-line text-left">
                    <th className="pb-2 font-semibold text-ink-muted">What for</th>
                    <th className="pb-2 text-right font-semibold text-ink-muted">Charged</th>
                    <th className="pb-2 text-right font-semibold text-ink-muted">Received</th>
                    <th className="pb-2 text-right font-semibold text-ink-muted">Still due</th>
                  </tr>
                </thead>
                <tbody>
                  {agreement.lines.map((line) => (
                    <tr key={line.rent_due_id} className="border-b border-line last:border-b-0">
                      <td className="py-2 text-ink">{lineText(line, !isMonth)}</td>
                      <td className="numeric py-2 text-right text-ink-muted">
                        {formatMoney(line.amount)}
                      </td>
                      <td className="numeric py-2 text-right text-ink-muted">
                        {Number(line.covered) > 0 ? formatMoney(line.covered) : '—'}
                      </td>
                      <td className="numeric py-2 text-right font-medium text-ink">
                        {formatMoney(line.outstanding)}
                      </td>
                    </tr>
                  ))}
                </tbody>
                <tfoot>
                  <tr className="border-t border-line">
                    <td colSpan={3} className="pt-2 font-medium text-ink-muted">
                      {isMonth
                        ? `Bills for ${monthLabel}`
                        : `Bills still due on ${place(agreement)}`}
                    </td>
                    <td className="numeric pt-2 text-right font-semibold text-ink">
                      {formatMoney(isMonth ? agreement.charged : agreement.outstanding)}
                    </td>
                  </tr>
                </tfoot>
              </table> : null}
            </section>
          ))}

          {headlineAmount > 0 ? (
            <div className="mt-6 flex items-baseline justify-between border-t-2 border-line pt-3">
              <span className="font-semibold text-ink">{headlineLabel}</span>
              <span className="numeric text-lg font-semibold text-ink">{formatMoney(headlineAmount)}</span>
            </div>
          ) : null}

          {isMonth && stillDue < charged ? (
            <div className="mt-1.5 flex items-baseline justify-between text-[0.9375rem]">
              <span className="text-ink-muted">Received against {monthLabel}</span>
              <span className="numeric text-ink-muted">− {formatMoney(charged - stillDue)}</span>
            </div>
          ) : null}

          {/*
            The account balance, stated rather than implied. A month's total is
            not what a tenant in arrears owes, and the gap between the two is
            precisely what a statement gets argued about.
          */}
          {isMonth && outstanding > stillDue ? (
            <div className="mt-3 rounded-control border border-line bg-sunken px-3 py-2.5 text-[0.9375rem]">
              <div className="flex items-baseline justify-between">
                <span className="font-medium text-ink">
                  Electricity and charges still due on the account, including earlier months
                </span>
                <span className="numeric font-semibold text-ink">{formatMoney(outstanding)}</span>
              </div>
              {data.oldest_unpaid_due_date ? (
                <p className="mt-1 text-sm text-ink-muted">
                  The oldest amount has been due since {formatDate(data.oldest_unpaid_due_date)}.
                </p>
              ) : null}
            </div>
          ) : null}

          {/*
            Credit sits apart from the total on purpose: money paid ahead on one
            shop does not reduce what is owed on another (ASSUMPTIONS 3.14).
          */}
          {credit > 0 ? (
            <div className="mt-4">
              <SuccessNote>
                <span className="font-semibold">{formatMoney(credit)} paid in advance.</span> It
                will be used against future electricity and charges on the same agreement, and is not deducted from
                the totals above.
              </SuccessNote>
            </div>
          ) : null}
        </article>
      )}

      {context && !nothingToShow ? (
        <Panel title="What the WhatsApp message will say" className="mt-5 print:hidden">
          <pre className="whitespace-pre-wrap break-words font-sans text-[0.9375rem] text-ink-muted">
            {message}
          </pre>
        </Panel>
      ) : null}
    </div>
  );
}

function ModeButton({
  active,
  onClick,
  children,
}: {
  active: boolean;
  onClick: () => void;
  children: React.ReactNode;
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      aria-pressed={active}
      className={`min-h-9 rounded-[calc(var(--radius-control)-2px)] px-3 text-sm font-medium transition-colors ${
        active ? 'bg-accent text-white' : 'text-ink-muted hover:text-ink'
      }`}
    >
      {children}
    </button>
  );
}

function Row({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex gap-2">
      <dt className="text-ink-muted">{label}:</dt>
      <dd className="font-medium text-ink">{value}</dd>
    </div>
  );
}
