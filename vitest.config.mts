import { defineConfig } from 'vitest/config';

/*
 * The tests run in Asia/Kolkata, not in UTC.
 *
 * This is the whole point of the setup. The date bug these tests exist to catch
 * — `toISOString().slice(0, 10)` handing back yesterday — is invisible in UTC
 * and wrong for every user of this system, so a suite that runs in UTC would
 * have gone green on the broken code. Set here rather than in the npm script
 * because `TZ=... vitest` is a shell-ism that does not work in PowerShell, and
 * the person running these tests is on Windows.
 *
 * src/lib/dates.test.ts asserts the offset is actually +05:30 before it asserts
 * anything else, so if this ever stops taking effect the suite says so instead
 * of quietly testing the wrong thing.
 */
export default defineConfig({
  /*
   * `server-only` is a build-time tripwire, not runtime behaviour.
   *
   * Its Node entry throws on import so that a client bundle fails loudly, which
   * is the whole point of putting it in lib/drive.ts and lib/supabase/admin.ts.
   * Vitest is neither a client nor a server bundle, so the throw is noise here —
   * aliased to an empty module so the modules under test can be imported while
   * the guard keeps doing its job in `next build`.
   */
  resolve: { alias: { 'server-only': new URL('./src/test/server-only-stub.ts', import.meta.url).pathname } },
  test: {
    env: { TZ: 'Asia/Kolkata' },
    include: ['src/**/*.test.ts'],
  },
});
