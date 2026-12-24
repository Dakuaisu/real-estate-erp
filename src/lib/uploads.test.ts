import { describe, expect, it } from 'vitest';
import { checkUploadContents, checkUploadType, fileExtension } from './uploads';

/*
 * The allowlist exists to keep executables and scripts out of a Drive folder
 * several people browse directly, and it is checked on the server so the browser
 * cannot skip it. These tests are about the one way it could be skipped anyway.
 */
describe('checkUploadType', () => {
  it('accepts the ordinary case', () => {
    expect(checkUploadType('agreement.pdf', 'application/pdf').ok).toBe(true);
  });

  it('accepts a CSV with the type Windows gives it when Excel is installed', () => {
    expect(checkUploadType('tenants.csv', 'application/vnd.ms-excel')).toEqual({ ok: true });
  });

  it('rejects an extension that is not on the list', () => {
    expect(checkUploadType('payload.exe', 'application/octet-stream').ok).toBe(false);
  });

  it('rejects a blocked MIME type whatever the name says', () => {
    expect(checkUploadType('notes.txt', 'text/html').ok).toBe(false);
  });

  it('rejects a name and a MIME type that disagree', () => {
    expect(checkUploadType('scan.pdf', 'image/png').ok).toBe(false);
  });

  /*
   * The membership test used `extension in ALLOWED`, and `in` walks the
   * prototype chain. Every name below therefore PASSED the allowlist, and the
   * request then died on an uncaught TypeError further down — a framework 500
   * with no reference number for the user to quote.
   *
   * Nothing was ever stored, but only because the next check happened to throw
   * on the same prototype lookup. That is a coincidence, not a control, and
   * DocumentPanel calls checkUploadType on its own with nothing behind it.
   */
  it.each(['constructor', '__proto__', 'toString', 'valueOf', 'hasOwnProperty'])(
    'rejects .%s, which Object.prototype would otherwise vouch for',
    (extension) => {
      const result = checkUploadType(`payload.${extension}`, 'application/octet-stream');
      expect(result.ok).toBe(false);
    },
  );
});

describe('checkUploadContents', () => {
  it('passes a real PDF', () => {
    const head = new Uint8Array([0x25, 0x50, 0x44, 0x46, 0x2d]); // %PDF-
    expect(checkUploadContents('agreement.pdf', head).ok).toBe(true);
  });

  it('catches a file whose bytes are not what its name claims', () => {
    const head = new Uint8Array([0x89, 0x50, 0x4e, 0x47]); // PNG magic
    expect(checkUploadContents('agreement.pdf', head).ok).toBe(false);
  });

  it('allows an extension it has no signature for', () => {
    expect(checkUploadContents('notes.txt', new Uint8Array([1, 2, 3])).ok).toBe(true);
  });

  /*
   * Same prototype hazard on the other side. SIGNATURES['constructor'] is a
   * function — truthy, so the "no signature known, allow it" guard was skipped —
   * and expected.some then threw because a constructor has no .some.
   */
  it.each(['constructor', '__proto__', 'toString'])(
    'does not throw on .%s',
    (extension) => {
      expect(() =>
        checkUploadContents(`payload.${extension}`, new Uint8Array([1, 2, 3])),
      ).not.toThrow();
    },
  );
});

describe('fileExtension', () => {
  it('reads the last extension, lowercased', () => {
    expect(fileExtension('Scan.Final.PDF')).toBe('pdf');
  });

  it('is empty for a dotfile or a name with no dot', () => {
    expect(fileExtension('.gitignore')).toBe('');
    expect(fileExtension('receipt')).toBe('');
  });
});
