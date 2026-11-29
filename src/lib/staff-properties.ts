const PAGE_SIZE = 250;

type Page<T> = { data: T[] | null; count: number | null; error: { message: string } | null };

/** A replacement editor must never accept a partial list. Callers order by a unique key. */
export async function readCompleteStaffList<T>(
  fetchPage: (from: number, to: number) => PromiseLike<Page<T>>,
  key: (row: T) => string,
): Promise<T[]> {
  const rows: T[] = [];
  const seen = new Set<string>();
  let total: number | null = null;
  do {
    const { data, count, error } = await fetchPage(rows.length, rows.length + PAGE_SIZE - 1);
    if (error) throw new Error(error.message);
    if (!data || count === null || (total !== null && count !== total)
      || count < rows.length + data.length || (data.length === 0 && rows.length < count)) {
      throw new Error('The complete list could not be read. Try again.');
    }
    total = count;
    for (const item of data) {
      const id = key(item);
      if (seen.has(id)) throw new Error('The list changed while it was being read. Try again.');
      seen.add(id);
      rows.push(item);
    }
  } while (rows.length < total);
  return rows;
}

export function samePropertySet(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  const ids = new Set(a);
  return b.every((id) => ids.has(id));
}
