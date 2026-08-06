import { describe, expect, it } from 'vitest';
import { formatIndianPhone, normaliseIndianPhone } from './phone';

/*
 * This module had no tests, and it is the one that decides where a WhatsApp
 * reminder goes. A wrong answer here is silent: the number looks fine on every
 * screen, and the tenant simply never hears from anybody.
 */
describe('normaliseIndianPhone', () => {
  it.each([
    ['9876543210', '+919876543210'],
    ['98765 43210', '+919876543210'],
    ['098765 43210', '+919876543210'],
    ['+91 98765 43210', '+919876543210'],
    ['919876543210', '+919876543210'],
    ['+919876543210', '+919876543210'],
    ['(98765) 43210', '+919876543210'],
    ['6123456789', '+916123456789'],
  ])('reads %s as %s', (input, expected) => {
    expect(normaliseIndianPhone(input)).toBe(expected);
  });

  /*
   * The bug this file was written for. '+9876543210' is a ten-digit Indian
   * mobile with a stray plus, and it passed the old E.164 shape test as country
   * code +98 — Iran. Every reminder to that tenant went abroad or nowhere, and
   * no screen ever suggested the number was wrong.
   */
  it('does not send a stray-plus Indian mobile to Iran', () => {
    expect(normaliseIndianPhone('+9876543210')).toBe('+919876543210');
    expect(normaliseIndianPhone('+9123456789')).not.toBe('+9123456789');
  });

  // Indian mobiles start 6-9. These paths used to accept any digits at all, so
  // a landline or a mistyped number became a WhatsApp destination.
  it.each(['1234567890', '0123456789', '5555555555', '01234567890', '911234567890'])(
    'refuses %s, which is not a mobile number',
    (input) => {
      expect(normaliseIndianPhone(input)).toBeNull();
    },
  );

  it.each(['', '   ', 'abcdefghij', '98765', '98765432101234567890'])(
    'refuses %s',
    (input) => {
      expect(normaliseIndianPhone(input)).toBeNull();
    },
  );

  it('still accepts a genuine foreign number with its country code', () => {
    expect(normaliseIndianPhone('+14155552671')).toBe('+14155552671');
    expect(normaliseIndianPhone('+442071838750')).toBe('+442071838750');
  });

  it('always returns something the E.164 constraint accepts', () => {
    const e164 = /^\+[1-9]\d{7,14}$/;
    for (const input of ['9876543210', '+91 98765 43210', '+14155552671', '098765 43210']) {
      const out = normaliseIndianPhone(input);
      expect(out).not.toBeNull();
      expect(e164.test(out as string)).toBe(true);
    }
  });
});

describe('formatIndianPhone', () => {
  it('groups an Indian number the way people read it', () => {
    expect(formatIndianPhone('+919876543210')).toBe('98765 43210');
  });

  it('leaves a foreign number alone rather than mangling it', () => {
    expect(formatIndianPhone('+14155552671')).toBe('+14155552671');
  });
});
