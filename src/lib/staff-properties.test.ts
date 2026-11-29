import { expect, it } from 'vitest';
import { readCompleteStaffList, samePropertySet } from './staff-properties';

const properties = Array.from({ length: 651 }, (_, i) => `p${String(i).padStart(4, '0')}`);
const assignments = ['amy', 'bela'].flatMap((user) => properties.map((property) => ({ user, property })));
const key = (row: { user: string; property: string }) => `${row.user}/${row.property}`;

it('assembles both managers’ complete sets past 1,000 assignments and respects a lower server row cap', async () => {
  const rows = await readCompleteStaffList(async (from, to) => ({
    data: assignments.slice(from, Math.min(from + 135, to + 1)), count: assignments.length, error: null,
  }), key);
  expect(rows).toEqual(assignments);
  for (const user of ['amy', 'bela']) {
    const saved = rows.filter((row) => row.user === user).map((row) => row.property);
    expect(samePropertySet(saved, properties)).toBe(true);
    expect(samePropertySet(saved.slice(1), properties)).toBe(false);
  }
});

it('rejects a partial page sequence instead of exposing it as safe to edit', async () => {
  await expect(readCompleteStaffList(async (from) => ({
    data: from === 0 ? assignments.slice(0, 250) : [], count: assignments.length, error: null,
  }), key)).rejects.toThrow('complete list');
  await expect(readCompleteStaffList(async (from, to) => ({
    data: assignments.slice(from, to + 1), count: from === 0 ? assignments.length : assignments.length + 1, error: null,
  }), key)).rejects.toThrow('complete list');
});
