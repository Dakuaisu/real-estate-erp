import { createHash, randomBytes } from 'node:crypto';

/** @param {{clientId: string, redirectUri: string, scope: string}} input */
export function makeDriveAuthorization({ clientId, redirectUri, scope }) {
  const state = randomBytes(32).toString('base64url');
  const verifier = randomBytes(32).toString('base64url');
  const params = new URLSearchParams({
    client_id: clientId,
    redirect_uri: redirectUri,
    response_type: 'code',
    scope,
    state,
    code_challenge: createHash('sha256').update(verifier, 'ascii').digest('base64url'),
    code_challenge_method: 'S256',
    access_type: 'offline',
    prompt: 'consent',
  });
  return { state, verifier, params };
}

/** @param {{method?: string, url?: string}} request @param {string} redirectUri @param {string} state */
export function readLoopbackCallback(request, redirectUri, state) {
  if (request.method !== 'GET' || !request.url) return { kind: 'ignore' };
  const expected = new URL(redirectUri);
  let url;
  try {
    url = new URL(request.url, expected);
  } catch {
    return { kind: 'ignore' };
  }
  if (url.origin !== expected.origin || url.pathname !== expected.pathname) return { kind: 'ignore' };
  const error = url.searchParams.get('error');
  const code = url.searchParams.get('code');
  if (!error && !code) return { kind: 'ignore' };
  if (url.searchParams.get('state') !== state) return { kind: 'bad_state' };
  return error ? { kind: 'error', error } : { kind: 'code', code };
}

/** @param {{code: string, clientId: string, clientSecret: string, redirectUri: string, verifier: string}} input */
export function driveTokenExchange({ code, clientId, clientSecret, redirectUri, verifier }) {
  return new URLSearchParams({
    code,
    client_id: clientId,
    client_secret: clientSecret,
    redirect_uri: redirectUri,
    grant_type: 'authorization_code',
    code_verifier: verifier,
  });
}
