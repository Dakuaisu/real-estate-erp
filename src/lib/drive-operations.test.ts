import { createClient } from '@supabase/supabase-js';
import { expect, it } from 'vitest';
import { listMissingFolders } from '../../scripts/lib/drive-folder-pages.mjs';
import { driveTokenExchange, makeDriveAuthorization, readLoopbackCallback } from '../../scripts/lib/drive-oauth.mjs';

it('finds every missing folder past the row cap using the PostgREST client with a synthetic transport', async () => {
  const rows = Array.from({ length: 1203 }, (_, i) => ({ id: String(i).padStart(4, '0'), name: `Tenant ${i}` }));
  const client = createClient('http://127.0.0.1:1', 'synthetic-token', {
    auth: { autoRefreshToken: false, persistSession: false },
    global: { fetch: async (input) => {
      const url = new URL(String(input));
      expect(url.pathname).toBe('/rest/v1/tenants');
      expect(url.searchParams.get('drive_folder_id')).toBe('is.null');
      expect(url.searchParams.get('order')).toBe('id.asc');
      const cursor = url.searchParams.get('id')?.slice(3) ?? '';
      const limit = Math.min(Number(url.searchParams.get('limit')), 75);
      return Response.json(rows.filter((row) => row.id > cursor).slice(0, limit));
    } },
  });
  expect(await listMissingFolders(client, 'tenants')).toEqual(rows);
});

const redirectUri = 'http://127.0.0.1:12345';
const authInput = { clientId: 'fixture-id', redirectUri, scope: 'fixture-scope' };

it('uses fresh state and keeps the S256 verifier private until the token exchange', async () => {
  const auth = makeDriveAuthorization(authInput);
  expect(makeDriveAuthorization(authInput).state).not.toBe(auth.state);
  expect(auth.state).toMatch(/^[A-Za-z\d_-]{43}$/);
  expect(auth.verifier).toMatch(/^[A-Za-z\d_-]{43}$/);
  expect(auth.params.get('state')).toBe(auth.state);
  expect(auth.params.get('code_challenge_method')).toBe('S256');
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(auth.verifier));
  expect(auth.params.get('code_challenge')).toBe(Buffer.from(digest).toString('base64url'));
  expect(auth.params.toString()).not.toContain(auth.verifier);
  const exchange = driveTokenExchange({ ...authInput, clientSecret: 'fixture-secret', code: 'fixture-code', verifier: auth.verifier });
  expect(exchange.get('code_verifier')).toBe(auth.verifier);
  expect(exchange.get('redirect_uri')).toBe(redirectUri);
});

it('ignores unrelated requests and only accepts a matching-state code or error', () => {
  const callback = (url: string) => readLoopbackCallback({ url, method: 'GET' }, redirectUri, 'expected');
  expect(callback('/favicon.ico')).toEqual({ kind: 'ignore' });
  expect(callback('/?state=expected')).toEqual({ kind: 'ignore' });
  expect(callback('/wrong-path?state=expected&code=fixture-code')).toEqual({ kind: 'ignore' });
  expect(callback('/?state=wrong&error=access_denied')).toEqual({ kind: 'bad_state' });
  expect(callback('/?state=expected&code=fixture-code')).toEqual({ kind: 'code', code: 'fixture-code' });
  expect(callback('/?state=expected&error=access_denied')).toEqual({ kind: 'error', error: 'access_denied' });
});
