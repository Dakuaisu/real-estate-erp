import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  advanceChase,
  clearChase,
  readChaseQueue,
  rewindChase,
  startChase,
} from './chase';

/*
 * The queue exists because the chase flow LEAVES THE PAGE — pressing Message
 * navigates the tab to WhatsApp, which is what keeps the app to one tab. React
 * state does not survive that, so every assertion below is really about what
 * the user sees after pressing Back.
 */
const store = new Map<string, string>();

beforeEach(() => {
  store.clear();
  vi.stubGlobal('window', {
    sessionStorage: {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => void store.set(k, v),
      removeItem: (k: string) => void store.delete(k),
    },
  });
});

afterEach(() => vi.unstubAllGlobals());

describe('the chase queue', () => {
  it('starts empty', () => {
    expect(readChaseQueue()).toEqual({ leaseIds: [], position: 0 });
  });

  it('keeps the order it was given, which is the list order — most overdue first', () => {
    startChase(['c', 'a', 'b']);
    expect(readChaseQueue().leaseIds).toEqual(['c', 'a', 'b']);
  });

  it('advances one at a time', () => {
    startChase(['a', 'b', 'c']);
    expect(advanceChase().position).toBe(1);
    expect(advanceChase().position).toBe(2);
    expect(readChaseQueue().position).toBe(2);
  });

  it('stops at the end rather than running past it', () => {
    startChase(['a', 'b']);
    advanceChase();
    advanceChase();
    expect(advanceChase().position).toBe(2);
  });

  it('rewinds for a mis-tap, and stops at the start', () => {
    startChase(['a', 'b']);
    advanceChase();
    expect(rewindChase().position).toBe(0);
    expect(rewindChase().position).toBe(0);
  });

  it('is forgotten when the round is abandoned', () => {
    startChase(['a', 'b']);
    clearChase();
    expect(readChaseQueue()).toEqual({ leaseIds: [], position: 0 });
  });

  /*
   * Everything below is about a value that has been tampered with or left by an
   * older version. A position past the end would render an undefined tenant and
   * crash the screen; a negative one would loop for ever.
   */
  it('clamps a position past the end', () => {
    store.set('rent-collections.chase', JSON.stringify({ leaseIds: ['a'], position: 99 }));
    expect(readChaseQueue().position).toBe(1);
  });

  it('clamps a negative position', () => {
    store.set('rent-collections.chase', JSON.stringify({ leaseIds: ['a'], position: -5 }));
    expect(readChaseQueue().position).toBe(0);
  });

  it('drops entries that are not ids', () => {
    store.set(
      'rent-collections.chase',
      JSON.stringify({ leaseIds: ['a', 42, null, 'b'], position: 0 }),
    );
    expect(readChaseQueue().leaseIds).toEqual(['a', 'b']);
  });

  it('starts again on malformed JSON rather than throwing inside a render', () => {
    store.set('rent-collections.chase', 'not json at all');
    expect(readChaseQueue()).toEqual({ leaseIds: [], position: 0 });
  });

  it('starts again when the stored shape is wrong', () => {
    store.set('rent-collections.chase', JSON.stringify({ nope: true }));
    expect(readChaseQueue()).toEqual({ leaseIds: [], position: 0 });
  });

  it('survives storage being disabled by policy', () => {
    vi.stubGlobal('window', {
      sessionStorage: {
        getItem() {
          throw new Error('blocked');
        },
        setItem() {
          throw new Error('blocked');
        },
        removeItem() {
          throw new Error('blocked');
        },
      },
    });
    expect(readChaseQueue()).toEqual({ leaseIds: [], position: 0 });
    expect(() => startChase(['a'])).not.toThrow();
    expect(() => clearChase()).not.toThrow();
  });
});
