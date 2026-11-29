import 'server-only';
import { createClient } from '@supabase/supabase-js';

/**
 * Supabase client holding SUPABASE_SECRET_KEY. It BYPASSES RLS, so its use is
 * kept to the two things that cannot be done as the signed-in user:
 *
 *   1. creating and banning auth users (Build Spec Section 7.7)
 *   2. writing back a Drive folder id onto a property/tenant row after the
 *      folder is lazily created during an upload (Section 8) — a property
 *      manager has no update grant on master data
 *
 * Never import this from a client component. It throws if the secret key is
 * missing rather than silently degrading to the publishable key.
 */
export function createAdminClient() {
  const secretKey = process.env.SUPABASE_SECRET_KEY;
  if (!secretKey) {
    throw new Error('SUPABASE_SECRET_KEY is not set — server-only admin actions are unavailable.');
  }

  return createClient(process.env.NEXT_PUBLIC_SUPABASE_URL!, secretKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });
}
