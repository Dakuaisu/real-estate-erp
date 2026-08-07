'use client';

import { useState } from 'react';
import { Button, ErrorNote, Panel, controlClass } from '@/components/ui';

/** "2026-08" for the month containing today, in the browser's own calendar. */
function currentMonth(): string {
  const now = new Date();
  return `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, '0')}`;
}

/**
 * Download a month of this property as a spreadsheet.
 *
 * One row per unit — shop number, tenant, mobile, the meter readings the
 * electricity was worked out from, the rent, what was owed from before, and the
 * total owed now. Vacant units are in it too, blank, so the sheet reads like the
 * building rather than like a list of tenants.
 *
 * The file is built on the server (`/api/exports/property-month`), so the
 * spreadsheet library never reaches this bundle. Fetched rather than linked
 * because a plain <a download> cannot show you why it failed: a manager
 * exporting a building they are not assigned to needs to be told that, not
 * handed a zero-byte file.
 */
export function MonthSheetExport({ propertyId }: { propertyId: string }) {
  const [month, setMonth] = useState(currentMonth);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function download() {
    setError(null);
    setBusy(true);
    try {
      const response = await fetch(
        `/api/exports/property-month?propertyId=${encodeURIComponent(propertyId)}&month=${month}`,
      );

      if (!response.ok) {
        const body = (await response.json().catch(() => null)) as { error?: string } | null;
        setError(body?.error ?? 'The sheet could not be prepared. Please try again.');
        return;
      }

      /*
       * The file name is on the response, not invented here — the server already
       * worked it out from the property and the month, and two places deciding
       * it is two places to get it wrong.
       */
      const disposition = response.headers.get('content-disposition') ?? '';
      const encoded = /filename\*=UTF-8''([^;]+)/.exec(disposition)?.[1];
      const plain = /filename="([^"]+)"/.exec(disposition)?.[1];
      const name = encoded ? decodeURIComponent(encoded) : (plain ?? 'collection-sheet.xlsx');

      const blob = await response.blob();
      const url = URL.createObjectURL(blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = name;
      document.body.appendChild(link);
      link.click();
      link.remove();

      /*
       * Revoked on a later tick, not this one.
       *
       * Chromium and WebKit start reading the blob asynchronously after click(),
       * so revoking in the same tick races the read they have only just begun.
       * It usually wins; on a larger sheet over a slower disk it intermittently
       * does not, and the failure is an empty or zero-byte download — the exact
       * outcome this component's careful filename handling exists to avoid, and
       * one nobody would reproduce on demand. A timeout costs nothing: the URL is
       * released either way, a second later.
       */
      setTimeout(() => URL.revokeObjectURL(url), 60_000);
    } catch {
      setError('Could not reach the server. Check your connection and try again.');
    } finally {
      setBusy(false);
    }
  }

  return (
    <Panel
      title="Month sheet"
      description="Every unit for one month — readings, electricity, rent and what is still owed — as a spreadsheet."
    >
      <div className="flex flex-wrap items-end gap-3">
        <label className="flex flex-col gap-1">
          <span className="text-sm font-medium text-ink">Month</span>
          {/*
            The other hand-rolled control: a lighter border than every other
            field, its own padding, a bespoke focus ring instead of the app-wide
            one, and an `h-10` and a `text-[0.9375rem]` that both lost silently
            to the unlayered control rules in globals.css. Routed through
            controlClass so it is the same field as the rest and says so.
            `false` because it sits inline beside the download button.
          */}
          <input
            type="month"
            value={month}
            onChange={(e) => setMonth(e.target.value)}
            className={controlClass(false)}
          />
        </label>
        <Button variant="secondary" disabled={busy || !month} onClick={() => void download()}>
          {busy ? 'Preparing…' : 'Download for Excel'}
        </Button>
      </div>

      {error ? (
        <div className="mt-3">
          <ErrorNote>{error}</ErrorNote>
        </div>
      ) : null}
    </Panel>
  );
}
