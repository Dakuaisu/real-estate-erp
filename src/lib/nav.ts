/**
 * Where to send somebody after they sign in — or null when the answer cannot be
 * trusted.
 *
 * `?next=` is written by the middleware and read back by the login screen, which
 * means it makes a round trip through the address bar. An address bar is the one
 * thing you can put in front of somebody in a WhatsApp message, so this value is
 * attacker-controlled and has to be treated that way: a redirect that leaves the
 * site drops a user who has just typed their password onto a page that can look
 * exactly like this one and ask for it again.
 *
 * Every case below is a string a naive `startsWith('/')` accepts:
 *
 *     //evil.example        protocol-relative — the browser reads it as a host
 *     /\evil.example        backslash; the URL parser normalises it to a slash
 *     /%09//evil.example    a tab, stripped BEFORE parsing, leaving //evil.example
 *
 * The last one is why the two cheap prefix tests are not the end of it. The URL
 * parser removes tab and newline characters before it resolves anything, and
 * `searchParams.get()` has already turned `%09` back into a real tab by the time
 * we see it — so the string that reaches this function looks like a path and the
 * string the browser acts on is a host. Resolving against a base and comparing
 * the origin is the only check that sees what the browser will see.
 *
 * Exported for src/lib/nav.test.ts, which asserts each of those.
 */

/** Any absolute base works — nothing is fetched, only the origin is compared. */
const BASE = 'http://same-origin.invalid';

export function safeNextPath(raw: string | null | undefined): string | null {
  if (!raw || !raw.startsWith('/')) return null;
  // Obvious enough to state outright, before anything clever happens.
  if (raw.startsWith('//') || raw.startsWith('/\\')) return null;

  try {
    const resolved = new URL(raw, BASE);
    if (resolved.origin !== BASE) return null;

    const next = `${resolved.pathname}${resolved.search}${resolved.hash}`;

    /*
     * The same two tests again, against the value actually being RETURNED.
     *
     * This is the whole bug, and it is worth being precise about because the
     * function above it reads as though it is already careful. The guards tested
     * `raw`; the return value is the parser's normalisation of `raw`; those are
     * different strings, and only the second one is ever acted on. Dot segments
     * are what pull them apart — the parser resolves `..` against the base and
     * can produce a leading `//` from an input that had none:
     *
     *     "/..//evil.example"       ->  "//evil.example"
     *     "/./..//evil.example"     ->  "//evil.example"
     *     "/a/../..//evil.example"  ->  "//evil.example"
     *
     * `resolved.origin` does not catch it, because at that point the string is
     * still a same-origin URL object; it only becomes a host when the browser
     * parses the returned string afresh in router.replace(). So the check has to
     * happen on the way out, not on the way in.
     *
     * This is precisely the attack the docblock above says this function exists
     * to stop — pre-authentication, no account needed, and deliverable in a
     * WhatsApp message to staff who are used to receiving links that way.
     * nav.test.ts asserted the three inputs I thought of and passed throughout.
     */
    if (next.startsWith('//') || next.startsWith('/\\')) return null;

    return next;
  } catch {
    return null;
  }
}
