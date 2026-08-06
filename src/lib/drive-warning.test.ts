import { describe, expect, it } from 'vitest';
import { driveWarningMessage } from './drive-warning';

/*
 * This module exists because the wording used to travel in the URL and get
 * rendered into a banner the application vouches for. These tests are about the
 * two properties that matter: a real code says the right thing, and anything
 * else says nothing at all.
 */
describe('driveWarningMessage', () => {
  it.each(['link', 'reconnect', 'later'] as const)('has wording for %s', (code) => {
    expect(driveWarningMessage(code, 'property')).toBeTruthy();
    expect(driveWarningMessage(code, 'tenant')).toBeTruthy();
  });

  it('says the folder will be made later ONLY when that is true', () => {
    expect(driveWarningMessage('later', 'property')).toContain('first time a document is uploaded');
    // The reason this file exists: an expired refresh token does not sort itself
    // out on the next upload, and telling somebody it will is a lie.
    expect(driveWarningMessage('reconnect', 'property')).not.toContain(
      'first time a document is uploaded',
    );
    expect(driveWarningMessage('reconnect', 'property')).toContain('reconnected');
  });

  it('speaks about the right subject', () => {
    expect(driveWarningMessage('later', 'property')).toContain('property');
    expect(driveWarningMessage('later', 'tenant')).toContain('tenant');
  });

  it.each([
    'Your account has been suspended. Call 1800-000-000 to restore access.',
    '<b>urgent</b>',
    'LATER',
    'reconnect ',
    '',
    null,
    undefined,
  ])('renders nothing for %s', (code) => {
    expect(driveWarningMessage(code as string | null | undefined, 'property')).toBeNull();
  });
});
