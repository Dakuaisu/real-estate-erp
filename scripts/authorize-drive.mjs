#!/usr/bin/env node
/**
 * One-time Google Drive authorization.
 *
 *   node scripts/authorize-drive.mjs
 *
 * Run this ONCE, on a machine with a browser, signed in as the Google account
 * that should own the document vault. It prints three values to paste into
 * Vercel and .env.local. Nobody on the staff ever sees this — one person
 * authorizes, and the refresh token is a server-side secret from then on.
 *
 * Before running, in the Google Cloud console (README section 4.1 has the long
 * version). Note that Google replaced "OAuth consent screen" with "Google Auth
 * Platform", so older guides send you to a page that no longer exists:
 *
 *   1. Google Auth Platform -> Get started
 *      App information, then Audience: External, then contact email.
 *
 *   2. Google Auth Platform -> Data access
 *      Add the scope https://www.googleapis.com/auth/drive
 *
 *   3. Google Auth Platform -> Audience -> PUBLISH APP
 *      The status must read "In production", not "Testing".
 *
 *      This is the step that gets skipped, and skipping it is not obvious for
 *      a week. Google: "Authorizations by a test user will expire seven days
 *      from the time of consent. If your OAuth client requests an offline
 *      access type and receives a refresh token, that token will also expire."
 *      A token minted while the app was in Testing keeps that seven-day life no
 *      matter what is changed afterwards, so publish BEFORE running this. The
 *      script refuses to continue until you confirm it.
 *
 *   4. Google Auth Platform -> Clients -> Create client -> Desktop app
 *      Note the client id and client secret.
 *
 * You will see a "Google hasn't verified this app" warning. That is expected:
 * the drive scope is restricted, and Google exempts apps used by only a few
 * users from verification. Click Advanced, then "Go to ... (unsafe)".
 */
import { createServer } from 'node:http';
import { createInterface } from 'node:readline/promises';
import { stdin, stdout, exit } from 'node:process';
import { spawn } from 'node:child_process';

const SCOPE = 'https://www.googleapis.com/auth/drive';
const AUTH_URL = 'https://accounts.google.com/o/oauth2/v2/auth';
const TOKEN_URL = 'https://oauth2.googleapis.com/token';

const rl = createInterface({ input: stdin, output: stdout });

function bail(message) {
  console.error(`\n${message}\n`);
  rl.close();
  exit(1);
}

async function ask(question) {
  return (await rl.question(question)).trim();
}

console.log('\nGoogle Drive authorization\n==========================\n');

const published = await ask(
  'Google Auth Platform -> Audience: does the publishing status read "In production"? [y/N] ',
);
if (published.toLowerCase() !== 'y') {
  bail(
    'Stopping. Publish the app first: Google Auth Platform -> Audience -> Publish app.\n\n' +
      'A token minted while the app is in Testing expires after seven days and cannot\n' +
      'be repaired afterwards — you would have to come back and do all of this again,\n' +
      'probably a week from now when uploads suddenly stop.',
  );
}

const clientId = await ask('OAuth client ID:     ');
const clientSecret = await ask('OAuth client secret: ');
if (!clientId || !clientSecret) bail('Both the client ID and the client secret are required.');

// A throwaway server on a random port catches the redirect. Google allows any
// loopback port for a Desktop-app client, so nothing has to be registered.
const server = createServer();
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const redirectUri = `http://127.0.0.1:${server.address().port}`;

const state = Math.random().toString(36).slice(2);
const authUrl =
  `${AUTH_URL}?` +
  new URLSearchParams({
    client_id: clientId,
    redirect_uri: redirectUri,
    response_type: 'code',
    scope: SCOPE,
    state,
    // Both of these are required, and each fails differently when missing.
    //
    //   access_type=offline  no refresh token is issued at all
    //   prompt=consent       a refresh token is issued only on the very FIRST
    //                        consent for this client; every later authorization
    //                        returns an access token and nothing else, which is
    //                        the single most common way an hour disappears here
    access_type: 'offline',
    prompt: 'consent',
  }).toString();

console.log('\nOpen this in a browser, signed in as the account that should own the vault:\n');
console.log(`  ${authUrl}\n`);

/*
 * Best effort — the URL is printed above either way, and pasting it works fine.
 *
 * Windows needs care here. `spawn('start', [url], { shell: true })` runs
 * `start <url>` through cmd.exe, and cmd treats & as a command separator — an
 * OAuth URL is nothing but & separators, so the browser would get everything up
 * to the first one and cmd would try to RUN the rest as commands. The URL has to
 * be quoted, and the quotes have to survive Node's own argument escaping, which
 * is what windowsVerbatimArguments is for. The empty "" before it is start's
 * title argument: without it, start reads the quoted URL as a window title and
 * opens nothing at all.
 */
try {
  if (process.platform === 'win32') {
    spawn('cmd', ['/c', 'start', '""', `"${authUrl}"`], {
      detached: true,
      stdio: 'ignore',
      windowsVerbatimArguments: true,
    }).unref();
  } else {
    const opener = process.platform === 'darwin' ? 'open' : 'xdg-open';
    spawn(opener, [authUrl], { detached: true, stdio: 'ignore' }).unref();
  }
} catch {
  // Ignore: the user can paste it.
}

console.log('Waiting for the browser to come back…');

const code = await new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error('Timed out after five minutes.')), 5 * 60_000);

  server.on('request', (req, res) => {
    const url = new URL(req.url, redirectUri);
    const err = url.searchParams.get('error');
    const got = url.searchParams.get('code');
    const gotState = url.searchParams.get('state');

    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
    res.end(
      `<!doctype html><meta charset="utf-8"><title>Drive authorization</title>` +
        `<body style="font:16px/1.5 system-ui;padding:3rem;max-width:32rem">` +
        `<h1 style="font-size:1.25rem">${err || !got ? 'Authorization failed' : 'Done'}</h1>` +
        `<p>${err || !got ? 'Go back to the terminal — it will tell you what to do.' : 'You can close this tab and return to the terminal.'}</p>`,
    );

    clearTimeout(timer);
    if (err) return reject(new Error(`Google returned: ${err}`));
    if (!got) return reject(new Error('No authorization code came back.'));
    if (gotState !== state) return reject(new Error('State mismatch — start again.'));
    resolve(got);
  });
});

server.close();

const response = await fetch(TOKEN_URL, {
  method: 'POST',
  headers: { 'content-type': 'application/x-www-form-urlencoded' },
  body: new URLSearchParams({
    code,
    client_id: clientId,
    client_secret: clientSecret,
    redirect_uri: redirectUri,
    grant_type: 'authorization_code',
  }),
});

const tokens = await response.json();

if (!response.ok) {
  bail(`Google refused the exchange (${response.status}): ${tokens.error_description ?? tokens.error}`);
}

if (!tokens.refresh_token) {
  bail(
    'Google returned an access token but NO refresh token.\n\n' +
      'That happens when this Google account has already granted this client before —\n' +
      'the refresh token is only issued on the first consent unless prompt=consent is\n' +
      'honoured. Revoke the app at\n\n' +
      '    https://myaccount.google.com/permissions\n\n' +
      'and run this script again.',
  );
}

// Prove the token works before telling anyone it does, and say whose Drive it
// opens — getting the wrong Google account signed in at consent time is easy and
// silent otherwise.
const probe = await fetch(TOKEN_URL, {
  method: 'POST',
  headers: { 'content-type': 'application/x-www-form-urlencoded' },
  body: new URLSearchParams({
    client_id: clientId,
    client_secret: clientSecret,
    refresh_token: tokens.refresh_token,
    grant_type: 'refresh_token',
  }),
});
const probed = await probe.json();
if (!probe.ok) {
  bail(`The refresh token did not work on first use: ${probed.error_description ?? probed.error}`);
}

const about = await fetch(
  'https://www.googleapis.com/drive/v3/about?fields=user(emailAddress),storageQuota(limit,usage)',
  { headers: { authorization: `Bearer ${probed.access_token}` } },
);
const info = await about.json();

const limit = info?.storageQuota?.limit;
const usage = info?.storageQuota?.usage;
const gb = (n) => `${(Number(n) / 1024 ** 3).toFixed(2)} GB`;

console.log('\n----------------------------------------------------------------');
console.log('Authorized as:  ', info?.user?.emailAddress ?? '(unknown)');
console.log(
  'Drive storage:  ',
  limit ? `${gb(usage ?? 0)} of ${gb(limit)} used` : 'no quota limit reported',
);
if (!limit || Number(limit) === 0) {
  console.log(
    '\n  WARNING: this account reports no storage of its own, which is exactly the\n' +
      '  problem this migration exists to fix. Check you consented as a real Google\n' +
      '  user and not as something else.',
  );
}
console.log('----------------------------------------------------------------\n');
console.log('Put these in .env.local and in Vercel (Production, Preview, Development).');
console.log('All three are server-side secrets. None of them gets NEXT_PUBLIC_.\n');
console.log(`GOOGLE_OAUTH_CLIENT_ID=${clientId}`);
console.log(`GOOGLE_OAUTH_CLIENT_SECRET=${clientSecret}`);
console.log(`GOOGLE_OAUTH_REFRESH_TOKEN=${tokens.refresh_token}`);
console.log('');
console.log('Then confirm it end to end:  npm run drive:check\n');

rl.close();
