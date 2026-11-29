const PAGE_SIZE = 250;

/**
 * List before updating. Keyset paging neither skips rows whose predecessors
 * acquire folders nor assumes that a short page means the server is done.
 * @param {import('@supabase/supabase-js').SupabaseClient} supabase
 * @param {'properties' | 'tenants'} table
 * @returns {Promise<{id: string, name: string}[]>}
 */
export async function listMissingFolders(supabase, table) {
  const rows = [];
  let after = null;
  for (;;) {
    let query = supabase.from(table).select('id, name').is('drive_folder_id', null).order('id').limit(PAGE_SIZE);
    if (after !== null) query = query.gt('id', after);
    const { data, error } = await query;
    if (error || !data) throw new Error(error?.message ?? 'No response');
    if (data.length === 0) return rows;
    rows.push(...data);
    after = data[data.length - 1].id;
  }
}
