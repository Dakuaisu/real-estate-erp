'use client';

import { createBrowserClient } from '@supabase/ssr';

/**
 * Browser Supabase client. This is how nearly all data in the app is read and
 * written: the client talks to Supabase directly with the publishable key, and
 * Row-Level Security decides what comes back (Build Spec Section 2).
 *
 * Memoised, deliberately.
 *
 * This function is called inside render paths and event handlers all over the
 * app — the lease screen alone called it a dozen times — and each call used to
 * build a whole new client: a new auth instance, a new storage adapter, a fresh
 * read of the session cookie, and its own token-refresh timer. Several live
 * clients also means several of them racing to refresh the same session.
 *
 * One client per browser tab is what the library expects. Every caller keeps its
 * existing `createClient()` shape; they now all get the same instance.
 */
let browserClient: ReturnType<typeof createBrowserClient> | undefined;

export function createClient() {
  browserClient ??= createBrowserClient(
    process.env.NEXT_PUBLIC_SUPABASE_URL!,
    process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY!,
  );
  return browserClient;
}
