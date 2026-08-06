import { describe, expect, it } from 'vitest';

import { isSessionRejected } from '../middleware';

/*
 * Whether the auth cookie gets dropped comes down to one question: did the
 * server say NO, or did it fail to answer?
 *
 * Getting it wrong is expensive both ways. Too eager, and a thirty-second
 * Supabase blip signs the whole company out. Too reluctant, and a dead cookie is
 * carried for ever — which is what was happening: after `supabase db reset` the
 * browser holds a session for a user that no longer exists, and every page load
 * asked the auth server again and logged another "Invalid Refresh Token".
 *
 * The status codes below are not invented. They were measured against a real
 * GoTrue response for each case, which is the whole point — "no session at all"
 * and "session rejected" are BOTH 400, so the earlier test of
 * `status === 401 || status === 403` never fired for the commonest case.
 */

describe('isSessionRejected', () => {
  it('treats an outright refusal as a refusal', () => {
    expect(isSessionRejected({ status: 401 })).toBe(true);
    expect(isSessionRejected({ status: 403 })).toBe(true);
  });

  it('recognises a dead session that arrives as a 400', () => {
    // Measured: this is exactly what getUser() returns after the database has
    // been reset out from under a live browser.
    expect(isSessionRejected({ status: 400, code: 'refresh_token_not_found' })).toBe(true);
    expect(isSessionRejected({ status: 400, code: 'refresh_token_already_used' })).toBe(true);
    expect(isSessionRejected({ status: 400, code: 'session_not_found' })).toBe(true);
    expect(isSessionRejected({ status: 400, code: 'session_expired' })).toBe(true);
    expect(isSessionRejected({ status: 400, code: 'bad_jwt' })).toBe(true);
    expect(isSessionRejected({ status: 400, code: 'user_not_found' })).toBe(true);
    expect(isSessionRejected({ status: 400, code: 'user_banned' })).toBe(true);
  });

  it('does not mistake an unreachable server for a refusal', () => {
    // AuthRetryableFetchError: status 0, no code. Clearing here would sign
    // everybody out over a blip.
    expect(isSessionRejected({ status: 0 })).toBe(false);
    expect(isSessionRejected({ status: 500 })).toBe(false);
    expect(isSessionRejected({ status: 502 })).toBe(false);
    expect(isSessionRejected({ status: 504 })).toBe(false);
  });

  it('does not treat "there was no session" as a rejection', () => {
    // AuthSessionMissingError: 400, no code — the same status as a dead session,
    // which is why the code has to be consulted.
    expect(isSessionRejected({ status: 400 })).toBe(false);
    expect(isSessionRejected({ status: 400, code: undefined })).toBe(false);
  });

  it('is cautious about codes it has never seen', () => {
    // A newer auth server may send codes this build does not know. Unknown means
    // "do not throw the session away".
    expect(isSessionRejected({ status: 400, code: 'some_future_code' })).toBe(false);
    expect(isSessionRejected({ status: 429, code: 'over_request_rate_limit' })).toBe(false);
  });

  it('has an answer when there is no error at all', () => {
    expect(isSessionRejected(null)).toBe(false);
  });
});
