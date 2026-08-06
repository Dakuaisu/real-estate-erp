'use client';

import { useEffect } from 'react';
import { Button, ErrorState } from '@/components/ui';

/**
 * The signed-in area's error boundary.
 *
 * There was none anywhere in the app, which meant a throw in any page — a null
 * that should not have been null, a shape the API returned that the screen did
 * not expect — replaced the whole application with Next's default error screen.
 * From there the only way back is a full reload, and on this app a full reload
 * means downloading the bundle again, re-authenticating the cookie, re-fetching
 * everything. One bad row cost the user their whole session.
 *
 * This keeps the shell — the nav, the header, the signed-in state — and offers
 * `reset()`, which re-renders the route's tree without a reload. If the failure
 * was transient, that is genuinely all it takes.
 *
 * The message is deliberately not `error.message`: that text comes from
 * Postgres and PostgREST and names tables, columns and constraints, which is the
 * same reason friendlyDbError() exists. `error.digest` is the reference Next
 * writes to the server log for a server-side throw, so it is worth showing when
 * there is one — it is the only thread back to the actual cause.
 */
export default function AppError({
  error,
  reset,
}: {
  error: Error & { digest?: string };
  reset: () => void;
}) {
  useEffect(() => {
    // The one place the detail is allowed to exist. Same reasoning as
    // logUnmapped() in lib/errors.ts.
    console.error('[app/error]', error);
  }, [error]);

  return (
    <ErrorState
      title="Something on this page stopped working"
      action={<Button onClick={reset}>Try this page again</Button>}
    >
      <p>
        The rest of the app is still fine — this screen ran into something it could not handle. Try
        it again, and if it keeps happening, move on and tell whoever looks after the system.
      </p>
      {error.digest ? <p className="mt-2">Reference: {error.digest}</p> : null}
    </ErrorState>
  );
}
