import { createServer, type Server } from 'node:http';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

import { buildDriveAuth, driveAuthMode, friendlyDriveError } from './drive';

/*
 * The point of these tests is the handshake, not the constructor.
 *
 * Under OAuth-user auth the app holds a refresh token and NO access token, and
 * relies on google-auth-library to notice that and exchange one for the other on
 * the first request. Every way of getting that wrong looks fine at a glance:
 * setting an empty access token suppresses the exchange, omitting the client
 * secret makes the exchange fail, passing the credentials to the constructor
 * instead of setCredentials silently does nothing. So rather than assert that
 * the right function was called, these point the token endpoint at a stub server
 * and watch a real request go out and a real Bearer header come back.
 */

let tokenServer: Server;
let tokenUrl: string;
let received: Array<Record<string, string>> = [];
let nextResponse: { status: number; body: unknown } = {
  status: 200,
  body: { access_token: 'minted-access-token', expires_in: 3599, token_type: 'Bearer' },
};

beforeAll(async () => {
  tokenServer = createServer((req, res) => {
    let raw = '';
    req.on('data', (c) => (raw += c));
    req.on('end', () => {
      received.push(Object.fromEntries(new URLSearchParams(raw)));
      res.writeHead(nextResponse.status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(nextResponse.body));
    });
  });
  await new Promise<void>((resolve) => tokenServer.listen(0, '127.0.0.1', resolve));
  const address = tokenServer.address();
  const port = typeof address === 'object' && address ? address.port : 0;
  tokenUrl = `http://127.0.0.1:${port}/token`;
});

afterAll(async () => {
  await new Promise<void>((resolve) => tokenServer.close(() => resolve()));
});

function withOAuthEnv() {
  process.env.GOOGLE_DRIVE_AUTH_MODE = '';
  process.env.GOOGLE_OAUTH_CLIENT_ID = 'client-id-123';
  process.env.GOOGLE_OAUTH_CLIENT_SECRET = 'client-secret-456';
  process.env.GOOGLE_OAUTH_REFRESH_TOKEN = 'the-refresh-token';
  delete process.env.GOOGLE_SERVICE_ACCOUNT_KEY;
}

describe('the OAuth refresh handshake', () => {
  it('turns a refresh token into a usable access token, with no access token to start from', async () => {
    withOAuthEnv();
    received = [];
    nextResponse = {
      status: 200,
      body: { access_token: 'minted-access-token', expires_in: 3599, token_type: 'Bearer' },
    };

    const auth = buildDriveAuth({ endpoints: { oauth2TokenUrl: tokenUrl } });

    // Nothing is set beyond the refresh token — this is the state the app boots
    // in on every cold start.
    expect(auth.credentials.access_token).toBeFalsy();
    expect(auth.credentials.refresh_token).toBe('the-refresh-token');

    const headers = await auth.getRequestHeaders();

    // A real exchange happened, with the three things Google needs.
    expect(received).toHaveLength(1);
    expect(received[0].grant_type).toBe('refresh_token');
    expect(received[0].refresh_token).toBe('the-refresh-token');
    expect(received[0].client_id).toBe('client-id-123');
    expect(received[0].client_secret).toBe('client-secret-456');

    // And the client now has something to authenticate a Drive call with.
    const authorization =
      headers instanceof Headers ? headers.get('authorization') : (headers as Record<string, string>).authorization;
    expect(authorization).toBe('Bearer minted-access-token');
  });

  it('reuses the token it already has instead of refreshing on every call', async () => {
    withOAuthEnv();
    received = [];

    const auth = buildDriveAuth({ endpoints: { oauth2TokenUrl: tokenUrl } });
    await auth.getRequestHeaders();
    await auth.getRequestHeaders();
    await auth.getRequestHeaders();

    // Three Drive calls, one exchange. Refreshing per request would work but
    // would put a round trip in front of every upload.
    expect(received).toHaveLength(1);
  });

  it('surfaces a dead refresh token as invalid_grant', async () => {
    withOAuthEnv();
    received = [];
    nextResponse = {
      status: 400,
      body: { error: 'invalid_grant', error_description: 'Token has been expired or revoked.' },
    };

    const auth = buildDriveAuth({ endpoints: { oauth2TokenUrl: tokenUrl } });

    await expect(auth.getRequestHeaders()).rejects.toThrow(/invalid_grant/i);
  });
});

describe('driveAuthMode', () => {
  const saved = { ...process.env };
  afterAll(() => {
    process.env = { ...saved };
  });

  function clear() {
    delete process.env.GOOGLE_DRIVE_AUTH_MODE;
    delete process.env.GOOGLE_OAUTH_CLIENT_ID;
    delete process.env.GOOGLE_OAUTH_CLIENT_SECRET;
    delete process.env.GOOGLE_OAUTH_REFRESH_TOKEN;
    delete process.env.GOOGLE_SERVICE_ACCOUNT_KEY;
  }

  it('does what it is told when it is told', () => {
    clear();
    process.env.GOOGLE_SERVICE_ACCOUNT_KEY = '{"client_email":"a","private_key":"b"}';
    process.env.GOOGLE_DRIVE_AUTH_MODE = 'oauth';
    expect(driveAuthMode()).toBe('oauth');

    process.env.GOOGLE_DRIVE_AUTH_MODE = 'service_account';
    expect(driveAuthMode()).toBe('service_account');
  });

  it('infers from what is configured when it is not told', () => {
    // Deploying the code before finishing the Google setup must not break
    // uploads, and setting the OAuth variables must not appear to do nothing.
    clear();
    process.env.GOOGLE_SERVICE_ACCOUNT_KEY = '{"client_email":"a","private_key":"b"}';
    expect(driveAuthMode()).toBe('service_account');

    process.env.GOOGLE_OAUTH_REFRESH_TOKEN = 'a-token';
    expect(driveAuthMode()).toBe('oauth');
  });

  it('says what is missing when nothing is configured', () => {
    clear();
    expect(() => driveAuthMode()).toThrow(/GOOGLE_OAUTH_REFRESH_TOKEN/);
    expect(() => driveAuthMode()).toThrow(/GOOGLE_SERVICE_ACCOUNT_KEY/);
  });

  it('refuses a mode it does not recognise rather than guessing', () => {
    clear();
    process.env.GOOGLE_OAUTH_REFRESH_TOKEN = 'a-token';
    process.env.GOOGLE_DRIVE_AUTH_MODE = 'oauth2';
    expect(() => driveAuthMode()).toThrow(/must be 'oauth' or 'service_account'/);
  });
});

describe('friendlyDriveError', () => {
  it('says what to do about a dead token', () => {
    expect(friendlyDriveError('invalid_grant: Token has been expired or revoked.')).toContain(
      're-authorize',
    );
  });

  it('names the failure this migration exists to prevent', () => {
    expect(
      friendlyDriveError('The user\'s Drive storage quota has been exceeded. storageQuotaExceeded'),
    ).toContain('out of space');
  });

  it('leaves anything it does not recognise to the caller', () => {
    // null, not a guess: the caller logs the detail and shows a generic message
    // with a reference. Drive error text can carry the service-account identity
    // and root folder ids.
    expect(friendlyDriveError('some unforeseen googleapis failure')).toBeNull();
    expect(friendlyDriveError(null)).toBeNull();
    expect(friendlyDriveError('')).toBeNull();
  });
});
