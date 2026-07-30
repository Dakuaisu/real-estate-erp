/**
 * A no-op stand-in for the `server-only` package, used by Vitest alone.
 *
 * The real package throws on import so that a client bundle fails at build
 * time, which is exactly what lib/drive.ts and lib/supabase/admin.ts want. A
 * unit test is neither bundle, so it would only ever be tripping over a guard
 * meant for somebody else. See vitest.config.mts for the alias.
 */
export {};
