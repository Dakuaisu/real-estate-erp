import { describe, expect, it } from 'vitest';

import nextConfig from '../../next.config';

/*
 * next.config.ts had no headers() at all, so every response went out with no
 * CSP, no frame-ancestors, no HSTS and no nosniff. The app was framable, and the
 * two irreversible actions in the product — logging a payment and revoking a
 * staff account — are each one button on a page that could have been loaded into
 * a transparent iframe.
 *
 * These assert the config object rather than a live response, which is the part
 * that can regress silently: a live check needs a built server and a Supabase
 * project, and would be skipped in exactly the situations where somebody has
 * been editing this file.
 */

async function headerMap() {
  const groups = await nextConfig.headers!();
  const all = groups.flatMap((g) => g.headers);
  return new Map(all.map((h) => [h.key, h.value]));
}

describe('security headers', () => {
  it('applies to every path', async () => {
    const groups = await nextConfig.headers!();
    expect(groups).toHaveLength(1);
    expect(groups[0].source).toBe('/:path*');
  });

  it('refuses to be framed, twice over', async () => {
    const h = await headerMap();
    expect(h.get('Content-Security-Policy')).toContain("frame-ancestors 'none'");
    // Older browsers honour the legacy header and not the CSP directive.
    expect(h.get('X-Frame-Options')).toBe('DENY');
  });

  it('carries the rest of the ordinary set', async () => {
    const h = await headerMap();
    expect(h.get('X-Content-Type-Options')).toBe('nosniff');
    expect(h.get('Referrer-Policy')).toBe('strict-origin-when-cross-origin');
    expect(h.get('Strict-Transport-Security')).toContain('max-age=');
    expect(h.get('Permissions-Policy')).toContain('geolocation=()');
  });

  it('locks down what the page may load and where it may talk', async () => {
    const csp = (await headerMap()).get('Content-Security-Policy')!;
    expect(csp).toContain("default-src 'self'");
    expect(csp).toContain("object-src 'none'");
    expect(csp).toContain("frame-src 'none'");
    expect(csp).toContain("base-uri 'self'");
    expect(csp).toContain("form-action 'self'");
    expect(csp).toContain("connect-src 'self'");
  });

  it('always names a connect-src, and never a wildcard', async () => {
    /*
     * The Supabase origin is read from NEXT_PUBLIC_SUPABASE_URL at build time.
     * When it is absent the policy falls back to https:, on purpose — a
     * connect-src naming no Supabase host would block every read and write the
     * app makes, from a header, with no symptom but an empty screen. What must
     * never happen is a bare wildcard.
     */
    const csp = (await headerMap()).get('Content-Security-Policy')!;
    expect(csp).toMatch(/connect-src [^;]+/);
    expect(csp).not.toContain('connect-src *');
    expect(csp).not.toContain("connect-src 'self' *;");
  });
});
