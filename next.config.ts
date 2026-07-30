import type { NextConfig } from 'next';

/*
 * Response headers.
 *
 * There were none, which meant the app was framable. The two irreversible
 * actions in the product — logging a payment and revoking a staff account —
 * both sit behind a single button on a page that could be loaded into a
 * transparent iframe on any site. frame-ancestors 'none' is the one that
 * matters most here; the rest are the ordinary set.
 *
 * The CSP is narrow about where scripts and connections may come from:
 *
 *   script-src   'self' plus 'unsafe-inline' and 'unsafe-eval'. Next.js App
 *                Router inlines its bootstrap and its flight data as inline
 *                <script>, so a nonce-less policy without 'unsafe-inline' does
 *                not render the app at all — this is a measured concession, not
 *                a theoretical one. Tightening it means adopting a nonce, which
 *                requires middleware to generate one per request and every
 *                inline script to carry it.
 *   style-src    'self' 'unsafe-inline'. Tailwind compiles to a file, but React
 *                still writes inline style attributes.
 *   connect-src  'self' plus Supabase, which is where every read and write
 *                goes. Nothing else is contacted from the browser.
 *   img-src      data: and blob: for images built in the page, https: because
 *                Drive thumbnails come from Google hosts.
 *   frame-src / object-src   none. Nothing is embedded.
 *
 * The Supabase origin is read from the same variable the browser client uses,
 * so moving the project cannot leave this policy pointing at the old host. See
 * the note on connectSrc for what happens when that variable is missing.
 */
const connectSrc = (() => {
  const raw = process.env.NEXT_PUBLIC_SUPABASE_URL;
  try {
    const url = new URL(raw!);
    // wss: as well — realtime upgrades over the same host.
    return `'self' ${url.origin} wss://${url.host}`;
  } catch {
    /*
     * Next evaluates headers() at BUILD time and bakes the result into the
     * routes manifest, so this reads the build environment, not the runtime one.
     * On Vercel the variable is present during the build and the tight policy is
     * what ships.
     *
     * When it is not, the fallback is deliberately permissive rather than tight.
     * A connect-src that names no Supabase host would block every read and write
     * the app makes, from a header, with the only symptom a browser console the
     * user never opens — an app that loads and does nothing. That is a far worse
     * failure than a broader policy, so the build says so loudly and carries on.
     */
    console.warn(
      '\n[next.config] NEXT_PUBLIC_SUPABASE_URL is not set for this build.\n' +
        '[next.config] The Content-Security-Policy will fall back to connect-src https:.\n' +
        '[next.config] Set it in the build environment to get the narrow policy.\n',
    );
    return "'self' https: wss:";
  }
})();

const csp = [
  "default-src 'self'",
  /*
   * 'unsafe-eval' in development only.
   *
   * React Refresh and the dev overlay need it; a production build does not, and
   * shipping it means the CSP no longer stops an injected string being executed
   * as code — which is most of what a script-src is for. It was in both because
   * one constant served both, and nothing failed in production to say otherwise.
   */
  `script-src 'self' 'unsafe-inline'${process.env.NODE_ENV === 'development' ? " 'unsafe-eval'" : ''}`,
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' data: blob: https:",
  "font-src 'self' data:",
  `connect-src ${connectSrc}`,
  "frame-ancestors 'none'",
  "frame-src 'none'",
  "object-src 'none'",
  "base-uri 'self'",
  "form-action 'self'",
].join('; ');

const nextConfig: NextConfig = {
  async headers() {
    return [
      {
        source: '/:path*',
        headers: [
          { key: 'Content-Security-Policy', value: csp },
          // Redundant beside frame-ancestors, and kept because older browsers
          // honour this one and not the CSP directive.
          { key: 'X-Frame-Options', value: 'DENY' },
          { key: 'X-Content-Type-Options', value: 'nosniff' },
          { key: 'Referrer-Policy', value: 'strict-origin-when-cross-origin' },
          {
            key: 'Strict-Transport-Security',
            value: 'max-age=63072000; includeSubDomains; preload',
          },
          // Nothing in this app uses any of these.
          {
            key: 'Permissions-Policy',
            value: 'camera=(), microphone=(), geolocation=(), interest-cohort=()',
          },
        ],
      },
    ];
  },
};

export default nextConfig;
