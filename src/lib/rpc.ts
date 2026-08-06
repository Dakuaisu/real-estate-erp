'use client';

import { createClient } from '@/lib/supabase/client';
import { friendlyDbError } from '@/lib/errors';

/**
 * The bridge between Supabase and TanStack Query.
 *
 * Supabase RETURNS errors rather than throwing them, and TanStack Query decides
 * a query failed by whether it threw. Left alone, every failed request would be
 * cached as a successful `null` and the screen would show an empty list instead
 * of "could not load". These helpers turn a returned error into a thrown one,
 * with the message already made readable.
 */
export class QueryError extends Error {}

function raise(message: string | undefined): never {
  throw new QueryError(friendlyDbError(message));
}

/**
 * Calls an RPC and returns its result, throwing on failure.
 *
 * `limit` applies to the set-returning ones — the directories and the follow-up
 * list. PostgREST caps those anyway, silently; asking for a bound we picked is
 * what lets the screen know it has a partial list. See LIST_LIMIT in lib/query.
 * Leave it off for the RPCs that return a single jsonb document.
 */
export async function rpc<T>(
  name: string,
  args?: Record<string, unknown>,
  options?: { limit?: number },
): Promise<T> {
  const builder = createClient().rpc(name, args);
  const { data, error } =
    options?.limit == null ? await builder : await builder.limit(options.limit);
  if (error) raise(error.message);
  return data as T;
}

/** Runs a PostgREST query builder and returns rows, throwing on failure. */
export async function rows<T>(
  build: (client: ReturnType<typeof createClient>) => PromiseLike<{
    data: unknown;
    error: { message: string } | null;
  }>,
): Promise<T[]> {
  const { data, error } = await build(createClient());
  if (error) raise(error.message);
  return (data ?? []) as T[];
}

/**
 * Runs a query expected to return one row or none.
 *
 * `null` here means "not found, or not visible to you" — the two are deliberately
 * indistinguishable, because telling someone a record exists but is not theirs is
 * itself a disclosure.
 */
export async function maybeOne<T>(
  build: (client: ReturnType<typeof createClient>) => PromiseLike<{
    data: unknown;
    error: { message: string } | null;
  }>,
): Promise<T | null> {
  const { data, error } = await build(createClient());
  if (error) raise(error.message);
  return (data ?? null) as T | null;
}
