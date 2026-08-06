'use client';

import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { useState } from 'react';
import { GC_MS, STALE_MS } from '@/lib/query';

/**
 * The shared query cache.
 *
 * Created inside useState rather than at module scope: a module-level client is
 * shared across requests on the server, which would leak one user's data into
 * another's render. Per-component state gives each browser tab its own.
 *
 * Defaults worth knowing:
 *
 *   retry: 1        — a genuine failure here is usually a permission error or a
 *                     dead connection, and retrying three times just makes the
 *                     user wait three times as long to be told.
 *   refetchOnWindowFocus — on. Field staff leave this open on a phone all day and
 *                     come back to it; quietly refreshing on return is exactly
 *                     the behaviour they expect from a collections list.
 */
export function QueryProvider({ children }: { children: React.ReactNode }) {
  const [client] = useState(
    () =>
      new QueryClient({
        defaultOptions: {
          queries: {
            staleTime: STALE_MS,
            gcTime: GC_MS,
            retry: 1,
            refetchOnWindowFocus: true,
            refetchOnReconnect: true,
          },
        },
      }),
  );

  return <QueryClientProvider client={client}>{children}</QueryClientProvider>;
}
