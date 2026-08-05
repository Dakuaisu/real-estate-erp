import { createServerClient } from '@supabase/ssr';
import { cookies } from 'next/headers';

/**
 * Server-side Supabase client bound to the signed-in user's cookies, still using
 * the publishable key. Every query through it is subject to RLS exactly as the
 * browser client is.
 *
 * Server Actions and Route Handlers use THIS for all database work, so
 * authorization stays in RLS. The secret-key client (./admin) is only for the
 * handful of operations that genuinely cannot be done as the user.
 */
export async function createServerSupabase() {
  const cookieStore = await cookies();

  return createServerClient(
    process.env.NEXT_PUBLIC_SUPABASE_URL!,
    process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY!,
    {
      cookies: {
        getAll() {
          return cookieStore.getAll();
        },
        setAll(cookiesToSet) {
          try {
            cookiesToSet.forEach(({ name, value, options }) =>
              cookieStore.set(name, value, options),
            );
          } catch {
            // Called from a Server Component render, where cookies are
            // read-only. The middleware refreshes the session instead.
          }
        },
      },
    },
  );
}
