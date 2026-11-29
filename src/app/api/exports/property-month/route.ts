import { NextResponse } from 'next/server';
import writeExcelFile from 'write-excel-file/node';
import { friendlyDbError } from '@/lib/errors';
import { LIST_LIMIT } from '@/lib/query';
import { createServerSupabase } from '@/lib/supabase/server';
import type { PropertyMonthRow } from '@/lib/types';

/**
 * The month's collection sheet, as a real .xlsx.
 *
 * Server-side for one reason: the spreadsheet writer is about 100 kB of library
 * that would otherwise sit in the browser bundle of everybody who never exports
 * anything. Building it here keeps it off the client entirely.
 *
 * Authorization is RLS, as everywhere else. The rows are read through the
 * USER's session, so a property manager exporting a building outside their
 * assignments gets an empty sheet rather than somebody else's rents — the
 * function has no role logic in it at all.
 */

export const runtime = 'nodejs';
// A large sheet is a real amount of work, and the platform default is shorter
// than it needs. Explicit so a slow export fails as a request the caller can
// see, not as a blank gateway timeout.
export const maxDuration = 60;

// 01-12, not 00-99. `2026-99` passed the old shape test and reached Postgres as
// '2026-99-01', which fails with a date parse error rather than "choose a month".
const MONTH_RE = /^\d{4}-(0[1-9]|1[0-2])$/;

/** Header cells. One object, reused, so the row cannot drift out of alignment. */
const HEADER = {
  fontWeight: 'bold',
  backgroundColor: '#EFEEEC',
  align: 'center',
  wrap: true,
} as const;

const MONEY = '#,##0.00';
const UNITS = '#,##0.##';

type Column = {
  header: string;
  width: number;
  /** Excel number format, or undefined for text. */
  format?: string;
  value: (row: PropertyMonthRow) => string | number | null;
};

/*
 * The columns, in the order they were asked for. Keeping the header text and
 * the value in one place is what stops a column being renamed without its
 * figure moving with it.
 *
 * Money and meter readings arrive from PostgREST as strings, because numeric
 * does not fit in a JS number safely. They have to become real numbers here or
 * Excel stores them as text and every SUM in the sheet returns zero.
 */
const num = (v: string | number | null | undefined): number | null =>
  v === null || v === undefined || v === '' ? null : Number(v);

const COLUMNS: Column[] = [
  { header: 'Shop no', width: 12, value: (r) => r.unit_label },
  { header: 'Tenant', width: 26, value: (r) => r.tenant_name },
  { header: 'Mobile', width: 16, value: (r) => r.tenant_phone },
  { header: 'Meter opening', width: 13, format: UNITS, value: (r) => num(r.opening_reading) },
  { header: 'Meter closing', width: 13, format: UNITS, value: (r) => num(r.closing_reading) },
  { header: 'Units used', width: 11, format: UNITS, value: (r) => num(r.units_consumed) },
  { header: 'Rate per unit', width: 12, format: MONEY, value: (r) => num(r.rate_per_unit) },
  { header: 'Electricity', width: 13, format: MONEY, value: (r) => num(r.electricity_amount) },
  // A tick, not a figure — this system does not hold what rent is worth.
  // Blank means no rent month was raised for that unit.
  {
    header: 'Rent received',
    width: 14,
    value: (r) => (r.rent_received == null ? '' : r.rent_received ? 'Yes' : 'No'),
  },
  { header: 'Other charges', width: 13, format: MONEY, value: (r) => num(r.other_charges) },
  { header: 'Month total', width: 13, format: MONEY, value: (r) => num(r.month_total) },
  { header: 'Pending before', width: 14, format: MONEY, value: (r) => num(r.pending_before) },
  { header: 'Total due now', width: 14, format: MONEY, value: (r) => num(r.total_due) },
];

/** "2026-08" -> "August 2026", for the sheet tab and the file name. */
function monthLabel(month: string): string {
  const [year, mon] = month.split('-').map(Number);
  return new Date(Date.UTC(year, mon - 1, 1)).toLocaleDateString('en-IN', {
    month: 'long',
    year: 'numeric',
    timeZone: 'UTC',
  });
}

/** Excel refuses : \ / ? * [ ] in a sheet name, and caps it at 31 characters. */
function safeSheetName(name: string): string {
  return name.replace(/[:\\/?*[\]]/g, ' ').slice(0, 31);
}

function bad(status: number, error: string) {
  return NextResponse.json({ error }, { status });
}

export async function GET(request: Request) {
  const url = new URL(request.url);
  const propertyId = url.searchParams.get('propertyId') ?? '';
  const month = url.searchParams.get('month') ?? '';

  if (!propertyId) return bad(400, 'Which property?');
  if (!MONTH_RE.test(month)) return bad(400, 'Choose a month first.');

  const supabase = await createServerSupabase();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) return bad(401, 'Please sign in again.');

  // Read through the user's own session: this is the access check.
  const { data: property, error: propertyError } = await supabase
    .from('properties')
    .select('id, name')
    .eq('id', propertyId)
    .maybeSingle();

  if (propertyError) return bad(400, friendlyDbError(propertyError.message));
  if (!property) return bad(403, 'You do not have access to that property.');

  /*
   * Bounded, like every other list in the app.
   *
   * This was the one set-returning call with no limit, which is worse here than
   * anywhere else: past PostgREST's own max_rows the sheet silently loses units
   * and then appends a totals row that looks authoritative. A spreadsheet that
   * is quietly short is more dangerous than one that refuses to open.
   */
  const { data, error } = await supabase
    .rpc('get_property_month_sheet', {
      p_property_id: propertyId,
      p_month: `${month}-01`,
    })
    .limit(LIST_LIMIT);

  if (error) return bad(400, friendlyDbError(error.message));

  const rows = (data ?? []) as PropertyMonthRow[];

  // Refused rather than truncated. There is no way to caveat a figure inside a
  // spreadsheet that somebody will read a month later with no context.
  if (rows.length >= LIST_LIMIT) {
    return bad(
      413,
      `This property has more units than one sheet can carry (${LIST_LIMIT}). Export it in parts, or ask for this limit to be raised.`,
    );
  }
  const label = monthLabel(month);

  const sheet: unknown[][] = [
    COLUMNS.map((c) => ({ value: c.header, ...HEADER })),
    ...rows.map((row) =>
      COLUMNS.map((c) => {
        const value = c.value(row);
        if (value === null) return null;
        return typeof value === 'number'
          ? { value, type: Number, format: c.format }
          : { value, type: String };
      }),
    ),
  ];

  /*
   * A totals row, because the first thing anyone does with a collection sheet is
   * add up the last column. Written as a real SUM() formula rather than a
   * computed number so it stays right if a row is edited in Excel afterwards.
   */
  if (rows.length > 0) {
    const last = rows.length + 1;
    sheet.push(
      COLUMNS.map((c, i) => {
        if (i === 0) return { value: 'Total', fontWeight: 'bold' };
        if (!c.format || i < 7) return null;
        const col = String.fromCharCode(65 + i);
        return {
          type: 'Formula',
          value: `SUM(${col}2:${col}${last})`,
          format: c.format,
          fontWeight: 'bold',
        };
      }),
    );
  }

  const file = await writeExcelFile(sheet as never, {
    columns: COLUMNS.map((c) => ({ width: c.width })),
    sheet: safeSheetName(label),
  });
  const buffer = await file.toBuffer();

  const fileName = `${property.name} — ${label}.xlsx`.replace(/[/\\?%*:|"<>]/g, '-');

  return new NextResponse(new Uint8Array(buffer), {
    headers: {
      'content-type': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      // filename* carries the real name; filename is the ASCII fallback for
      // older clients, which is why the em dash is spelled out there.
      'content-disposition':
        `attachment; filename="${fileName.replace(/[^\x20-\x7e]/g, '-')}"; ` +
        `filename*=UTF-8''${encodeURIComponent(fileName)}`,
      'cache-control': 'no-store',
    },
  });
}
