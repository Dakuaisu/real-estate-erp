import { describe, expect, it } from 'vitest';

import { safeNextPath } from './nav';

/*
 * `?next=` exists so that a /leases/{id} link shared in a WhatsApp thread still
 * lands on that lease after the sign-in it forced. It is also the classic shape
 * of an open redirect: a value that arrives in a URL and is handed straight to a
 * navigation.
 *
 * The strings below are not hypothetical. Each one is accepted by
 * `startsWith('/')`, which is the check people write first, and each one takes
 * the browser to another origin — where a copy of this login screen asks for the
 * password again, this time to somebody else's server.
 */

describe('safeNextPath', () => {
  it('keeps an ordinary path on this site', () => {
    expect(safeNextPath('/leases/6f0c1e2a')).toBe('/leases/6f0c1e2a');
    expect(safeNextPath('/')).toBe('/');
    expect(safeNextPath('/tenants?q=andheri')).toBe('/tenants?q=andheri');
  });

  it('refuses a protocol-relative URL', () => {
    // The browser reads everything after '//' as a host, not as a path.
    expect(safeNextPath('//evil.example')).toBeNull();
    expect(safeNextPath('//evil.example/login')).toBeNull();
  });

  it('refuses a backslash where a browser would read a slash', () => {
    expect(safeNextPath('/\\evil.example')).toBeNull();
    expect(safeNextPath('/\\/evil.example')).toBeNull();
  });

  it('refuses a tab smuggled in ahead of the slashes', () => {
    /*
     * Sent as `?next=/%09//evil.example`. searchParams.get() decodes it to a real
     * tab, and the URL parser strips tab and newline BEFORE resolving — so this
     * passes both prefix tests and still resolves to http://evil.example. This
     * is the case the origin comparison exists for.
     */
    expect(safeNextPath('/\t//evil.example')).toBeNull();
    expect(safeNextPath('/\n//evil.example')).toBeNull();
    expect(safeNextPath('/\r//evil.example')).toBeNull();
  });

  it('refuses anything that names its own scheme', () => {
    expect(safeNextPath('https://evil.example')).toBeNull();
    expect(safeNextPath('http://evil.example')).toBeNull();
    expect(safeNextPath('javascript:alert(1)')).toBeNull();
    expect(safeNextPath('data:text/html,<script>alert(1)</script>')).toBeNull();
  });

  it('refuses a relative path, which is not a destination we chose', () => {
    // Only paths the middleware could have written are honoured, and it writes
    // request.nextUrl.pathname, which always begins with a slash.
    expect(safeNextPath('leases/6f0c1e2a')).toBeNull();
    expect(safeNextPath('../admin')).toBeNull();
  });

  it('treats absent, empty and unparseable the same as unsafe', () => {
    expect(safeNextPath(null)).toBeNull();
    expect(safeNextPath(undefined)).toBeNull();
    expect(safeNextPath('')).toBeNull();
  });

  it('keeps a percent-encoded path that only looks alarming', () => {
    // %09 still encoded is a literal path segment, not a stripped tab. Rejecting
    // it would be a false positive, and false positives here silently send
    // people to the dashboard instead of where they were going.
    expect(safeNextPath('/%09/report')).toBe('/%09/report');
  });
});

/*
 * Dot segments. The guards test the INPUT; the function returns the URL
 * parser's normalisation of that input, and `..` is what pulls the two apart —
 * the parser can resolve a path with no leading `//` into one that has it.
 * Every case here returned a protocol-relative URL, which the browser reads as
 * a host, at the instant the user finished typing their password.
 *
 * The suite passed throughout, because it asserted the three shapes I thought
 * of and none of these.
 */
describe('safeNextPath and dot segments', () => {
  it.each([
    '/..//evil.example',
    '/./..//evil.example',
    '/a/../..//evil.example',
    '/..//..//evil.example',
    '/..///evil.example',
    '/%2e%2e//evil.example',
  ])('refuses %s', (raw) => {
    expect(safeNextPath(raw)).toBeNull();
  });

  it('still resolves harmless dot segments to a same-origin path', () => {
    expect(safeNextPath('/a/../leases')).toBe('/leases');
    expect(safeNextPath('/./properties')).toBe('/properties');
  });

  it('never returns anything a browser would read as a host', () => {
    const probes = [
      '/..//evil.example',
      '/./..//evil.example',
      '/a/../..//evil.example',
      '//evil.example',
      '/\\evil.example',
      '/leases/abc',
    ];
    for (const raw of probes) {
      const out = safeNextPath(raw);
      if (out !== null) {
        expect(out.startsWith('//')).toBe(false);
        expect(out.startsWith('/\\')).toBe(false);
      }
    }
  });
});
