import { createServerClient } from '@supabase/ssr';
import { NextResponse, type NextRequest } from 'next/server';
// Relative, not '@/lib/nav': src/lib/session.test.ts imports this file directly
// and vitest is not configured with the tsconfig path aliases.
import { safeNextPath } from './lib/nav';

const PUBLIC_PATHS = ['/login'];

/**
 * Refreshes the Supabase session cookie on every request and keeps
 * unauthenticated visitors on the login screen.
 *
 * This is a session/routing concern only — it is NOT an authorization layer.
 * What a signed-in user can see or change is decided entirely by RLS in the
 * database (Build Spec Section 2 / 4).
 */
export async function middleware(request: NextRequest) {
  let response = NextResponse.next({ request });

  const supabase = createServerClient(
    process.env.NEXT_PUBLIC_SUPABASE_URL!,
    process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY!,
    {
      cookies: {
        getAll() {
          return request.cookies.getAll();
        },
        setAll(cookiesToSet) {
          cookiesToSet.forEach(({ name, value }) => request.cookies.set(name, value));
          response = NextResponse.next({ request });
          cookiesToSet.forEach(({ name, value, options }) =>
            response.cookies.set(name, value, options),
          );
        },
      },
    },
  );

  const { pathname } = request.nextUrl;
  const isPublic = PUBLIC_PATHS.some((p) => pathname === p || pathname.startsWith(`${p}/`));

  /*
   * Which question to ask depends on who checks the answer after us.
   *
   * On a protected path we are not the last word: the (app) layout calls
   * getUser() before it renders anything, because it needs the caller's id to
   * read their profile. So here we can take the cheap answer — getClaims()
   * verifies the token's signature locally against the project's public key and
   * asks the auth server nothing. If it is wrong, the layout catches it one
   * moment later. That is what keeps a network round trip off the front of every
   * single navigation in the app.
   *
   * On /login we ARE the last word. Nothing downstream re-checks, so a wrong
   * "yes" here does not get corrected — it bounces the visitor to a page that
   * bounces them straight back.
   *
   * And a wrong "yes" is entirely possible, because a locally verified token
   * only proves the token was issued and has not expired. It cannot prove the
   * session still exists. Reset the database, delete the user, sign out from
   * another device, and the browser is still holding a perfectly valid,
   * correctly signed, unexpired JWT for a user the server no longer has. Then
   * the layout sends them to /login, we send them back to /, and the browser
   * gives up with ERR_TOO_MANY_REDIRECTS.
   *
   * So: optimistic where somebody re-checks, authoritative where nobody does.
   * The round trip is paid on one page rather than on every navigation, and only
   * when a session cookie is actually present — with no cookie at all, getUser()
   * answers locally too.
   */
  const confirmed = isPublic ? await confirmedUser(supabase) : await claimedUser(supabase);

  /*
   * The auth server has told us this session is dead — not that it could not be
   * reached, which is a different thing and must not cost anyone their session.
   * Drop the cookie rather than leaving a token that can only fail: otherwise
   * every page they open pays a round trip to be told the same thing again.
   *
   * BEFORE the redirects, not after. This block used to sit below them, where a
   * dead session on a protected path could never reach it — claimedUser() falls
   * through to confirmedUser() when there are no claims, so `rejected` was
   * correctly set and then thrown away by the `return` two lines above it. The
   * visitor was sent to /login still holding the dead cookie, and /login paid a
   * second round trip to learn what this request already knew. redirectTo()
   * copies response.cookies onto the redirect, so clearing here clears on the
   * way out too.
   */
  if (confirmed.rejected) {
    clearAuthCookies(request, response);
  }

  if (!confirmed.userId && !isPublic) {
    /*
     * Carry where they were going. A /leases/{id} link shared in a WhatsApp
     * thread is opened on a cold session more often than not, and this used to
     * throw the path away and land them on the dashboard — from which the only
     * route back is to find the message again and tap it a second time.
     *
     * '/' is left off because it is where they would go anyway, and a clean URL
     * is one fewer thing on the login screen. The path is validated on the way
     * out as well as on the way in: nextUrl.pathname is normally ours, but it is
     * built from the request line, and there is no reason to write something
     * into a URL that we would refuse to read back.
     */
    const target = safeNextPath(pathname);
    const next = target && target !== '/' ? `?next=${encodeURIComponent(target)}` : '';
    return redirectTo(`/login${next}`, request, response);
  }

  if (confirmed.userId && isPublic) {
    // Already signed in and on /login — usually a stale tab, or a second tap on
    // the shared link after signing in elsewhere. Honour the same parameter, so
    // that path finishes the journey too.
    const next = safeNextPath(request.nextUrl.searchParams.get('next'));
    return redirectTo(next ?? '/', request, response);
  }

  return response;
}

/**
 * The cheap check: is there a validly signed, unexpired token?
 *
 * getClaims() verifies against the project's public key, fetched once and
 * cached. That is only possible on a project using asymmetric JWT signing keys;
 * one still on the legacy shared secret cannot be verified without asking the
 * server, and the library handles that by asking — so this is never less correct
 * than getUser(), only sometimes faster.
 */
async function claimedUser(supabase: SupabaseLike): Promise<AuthCheck> {
  const { data } = await supabase.auth.getClaims();
  if (data?.claims?.sub) return { userId: data.claims.sub as string, rejected: false };

  // No claims can mean an expired token that getSession() has since refreshed,
  // so fall through to the authoritative check rather than assuming the worst.
  return confirmedUser(supabase);
}

/** The authoritative check: does the auth server still recognise this session? */
async function confirmedUser(supabase: SupabaseLike): Promise<AuthCheck> {
  const { data, error } = await supabase.auth.getUser();
  if (data.user) return { userId: data.user.id, rejected: false };

  return { userId: null, rejected: isSessionRejected(error) };
}

/**
 * Did the auth server say NO, or did it fail to answer?
 *
 * The difference decides whether the cookie is dropped, and getting it wrong is
 * expensive in both directions: clear too eagerly and a Supabase blip signs
 * everybody out; clear too rarely and a dead cookie is carried for ever, paying
 * a network round trip on every single request to be told the same thing.
 *
 * Status alone cannot tell them apart. Measured against a real GoTrue response
 * for each case:
 *
 *     no cookie at all              status 400  code -                        AuthSessionMissingError
 *     stale cookie, session dead    status 400  code refresh_token_not_found  AuthApiError
 *     server unreachable            status 0    code -                        AuthRetryableFetchError
 *
 * The first and second are both 400. Only the CODE separates them — which is
 * why the earlier version of this function, which tested `status === 401 ||
 * status === 403`, never fired at all for the commonest case in development.
 * After `supabase db reset` the browser holds a cookie for a user that no longer
 * exists, and every page load logged another "Invalid Refresh Token: Refresh
 * Token Not Found" because nothing ever threw the cookie away.
 *
 * The codes below are the ones that mean this session is finished and no retry
 * will change that. Anything else — a timeout, DNS, a 500, an unrecognised code
 * from a newer server — is not a rejection.
 */
const DEAD_SESSION_CODES = new Set([
  'refresh_token_not_found',
  'refresh_token_already_used',
  'session_not_found',
  'session_expired',
  'bad_jwt',
  'user_not_found',
  'user_banned',
]);

export function isSessionRejected(error: { status?: number; code?: string } | null): boolean {
  if (!error) return false;
  if (error.status === 401 || error.status === 403) return true;
  return error.code != null && DEAD_SESSION_CODES.has(error.code);
}

type AuthCheck = { userId: string | null; rejected: boolean };
type SupabaseLike = ReturnType<typeof createServerClient>;

/**
 * A redirect built from scratch does not inherit the Set-Cookie headers written
 * while we were checking the session — so if the token was refreshed on this
 * request, the rotated pair would be thrown away and the browser would go on
 * presenting a refresh token the server has already consumed. Carry them over.
 */
function redirectTo(target: string, request: NextRequest, response: NextResponse) {
  const url = request.nextUrl.clone();

  /*
   * `target` carries its own query now (?next=…), so the search string can no
   * longer just be blanked — but neither can the caller's string be assigned to
   * url.pathname, which would percent-encode the '?' and produce a path with a
   * literal question mark in it. Resolving it against the current URL splits it
   * the way the browser would, and drops whatever query the ORIGINAL request had,
   * which is the behaviour this line has always had.
   *
   * Same-origin by construction: every target is either a literal in this file or
   * a value safeNextPath() has cleared. The base only supplies an origin for the
   * parser — every target is an absolute path, so it decides nothing.
   */
  const resolved = new URL(target, request.url);
  url.pathname = resolved.pathname;
  url.search = resolved.search;
  url.hash = resolved.hash;

  const redirect = NextResponse.redirect(url);
  for (const cookie of response.cookies.getAll()) redirect.cookies.set(cookie);
  return redirect;
}

/** Expire whatever Supabase wrote, chunk suffixes and all. */
function clearAuthCookies(request: NextRequest, response: NextResponse) {
  for (const { name } of request.cookies.getAll()) {
    if (!name.startsWith('sb-')) continue;
    if (!name.includes('-auth-token') && !name.includes('-code-verifier')) continue;
    response.cookies.set(name, '', { maxAge: 0, path: '/' });
  }
}

export const config = {
  // `api` is excluded on purpose: Route Handlers check the session themselves and
  // must be able to answer with a JSON error. Redirecting them to /login would
  // hand the browser an HTML page where it expects JSON.
  //
  // Everything else in this list is an asset. Each request that reaches the
  // middleware pays for a cookie parse and a token verification, and a page that
  // pulls in a dozen chunks and a font was paying it a dozen times over for
  // files that have no session to check.
  // One string literal, not a concatenation: Next.js reads this statically at
  // build time and refuses anything it cannot evaluate without running the file.
  matcher: [
    '/((?!api|_next/static|_next/image|_next/webpack-hmr|favicon.ico|robots.txt|sitemap.xml|.*\\.(?:svg|png|jpg|jpeg|gif|webp|ico|css|js|map|woff|woff2|ttf|otf)$).*)',
  ],
};
