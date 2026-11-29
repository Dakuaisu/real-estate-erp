import { describe, expect, it, vi } from 'vitest';
import { statementRentLine, unpaidRentMonthsOf } from './rent';
import type { RentPeriod } from './types';

describe('rent reminders use the billing date', () => {
  it('lists a month due at 01:00 IST, before UTC midnight', () => {
    vi.useFakeTimers();
    try {
      vi.setSystemTime(new Date('2026-09-01T01:00:00+05:30'));
      const period: RentPeriod = {
        id: 'reminder', lease_id: 'lease', period_start: '2026-09-01', period_end: '2026-09-30',
        due_date: '2026-09-01', settled_at: null, settled_by: null, note: null,
      };
      expect(unpaidRentMonthsOf([
        { ...period, due_date: '2026-10-01', period_start: '2026-10-01' },
        period,
        { ...period, due_date: '2026-08-01', period_start: '2026-08-01', settled_at: '2026-08-01T03:00:00Z' },
      ])).toEqual(['2026-09-01']);
    } finally {
      vi.useRealTimers();
    }
  });

  it('does not describe a raised future month as overdue on a statement', () => {
    const month = { period_start: '2026-09-01', due_date: '2026-09-05', received: false };
    expect(statementRentLine(month, '2026-09-01')).toContain('September 2026: not yet due');
  });
});
