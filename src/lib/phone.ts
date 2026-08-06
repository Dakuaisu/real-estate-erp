/**
 * Phone helpers. Tenants' numbers are stored in E.164 with the leading '+'
 * because that is what WhatsApp needs (Build Spec Section 5 / 7.5), but staff in
 * the field will type a plain 10-digit number, so normalise on the way in.
 */

/** "98765 43210" / "098765 43210" / "+91 98765 43210" → "+919876543210" */
/** Indian mobile numbers begin 6, 7, 8 or 9. Landlines and shortcodes do not. */
const INDIAN_MOBILE = /^[6-9]\d{9}$/;

export function normaliseIndianPhone(input: string): string | null {
  const trimmed = input.trim();
  const digits = trimmed.replace(/[^\d]/g, '');

  /*
   * A leading + used to be taken at face value, and that sent people to Iran.
   *
   * '+9876543210' is a ten-digit Indian mobile with a stray plus in front. The
   * old test only asked whether it LOOKED like E.164 — and it does: +98 is a
   * valid country code, so it was stored as an Iranian number. Every WhatsApp
   * reminder to that tenant then went to a stranger abroad, or nowhere, and
   * nothing on any screen suggested the number was wrong.
   *
   * So a plus is checked against the two things it can legitimately be: an
   * Indian number with the country code, or a genuine foreign one. Ten digits
   * that are a valid Indian mobile are treated as the typo they are, because a
   * ten-digit +98 number is not dialable anyway — Iranian mobiles are longer.
   */
  if (trimmed.startsWith('+')) {
    if (digits.length === 12 && digits.startsWith('91')) {
      return INDIAN_MOBILE.test(digits.slice(2)) ? `+${digits}` : null;
    }
    if (INDIAN_MOBILE.test(digits)) return `+91${digits}`;
    return /^\+[1-9]\d{7,14}$/.test(`+${digits}`) ? `+${digits}` : null;
  }

  // Each of these used to accept any digits at all in the mobile position, so
  // '0123456789' became +911234567890 and a landline became a WhatsApp number.
  if (INDIAN_MOBILE.test(digits)) return `+91${digits}`;
  if (digits.length === 11 && digits.startsWith('0') && INDIAN_MOBILE.test(digits.slice(1))) {
    return `+91${digits.slice(1)}`;
  }
  if (digits.length === 12 && digits.startsWith('91') && INDIAN_MOBILE.test(digits.slice(2))) {
    return `+${digits}`;
  }
  return null;
}

/** +919876543210 → 98765 43210, for display. */
export function formatIndianPhone(e164: string): string {
  if (e164.startsWith('+91') && e164.length === 13) {
    const d = e164.slice(3);
    return `${d.slice(0, 5)} ${d.slice(5)}`;
  }
  return e164;
}
