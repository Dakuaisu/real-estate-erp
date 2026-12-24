/**
 * What may be put in the document vault.
 *
 * The vault holds lease agreements, ID proofs, cheque images and the like. An
 * allowlist keeps executables and scripts out of a Drive folder that several
 * people share, and it is checked on the server so the browser cannot skip it
 * (Build Spec Section 8's trade-off means anyone with direct Drive access sees
 * these files, which is a reason to be careful about what lands there).
 *
 * Extension AND reported MIME type both have to be acceptable. Browsers are
 * inconsistent about the MIME type they attach — some send an empty string, some
 * send application/octet-stream for a perfectly ordinary PDF — so an unrecognised
 * MIME type is tolerated as long as the extension is on the list, but a MIME type
 * that is positively disallowed is refused whatever the file is called.
 */

/** extension -> the MIME types normally seen with it */
const ALLOWED: Record<string, string[]> = {
  pdf: ['application/pdf'],
  jpg: ['image/jpeg'],
  jpeg: ['image/jpeg'],
  png: ['image/png'],
  heic: ['image/heic', 'image/heif'],
  webp: ['image/webp'],
  doc: ['application/msword'],
  docx: ['application/vnd.openxmlformats-officedocument.wordprocessingml.document'],
  xls: ['application/vnd.ms-excel'],
  xlsx: ['application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'],
  // Browsers on Windows take the type from the registry, where Excel claims .csv.
  csv: ['text/csv', 'application/csv', 'application/vnd.ms-excel'],
  txt: ['text/plain'],
};

/** Refused even when the extension looks harmless. */
const BLOCKED_MIME_PREFIXES = [
  'application/x-msdownload',
  'application/x-msdos-program',
  'application/x-sh',
  'application/x-executable',
  'application/vnd.microsoft.portable-executable',
  'text/html',
  'application/javascript',
  'text/javascript',
  'application/x-httpd-php',
];

export const ALLOWED_EXTENSIONS = Object.keys(ALLOWED);

/** For the file picker's accept attribute. */
export const UPLOAD_ACCEPT_ATTRIBUTE = ALLOWED_EXTENSIONS.map((e) => `.${e}`).join(',');

/** Human list for error messages: "PDF, JPG, PNG … or TXT". */
export function allowedExtensionsSentence(): string {
  const upper = ALLOWED_EXTENSIONS.map((e) => e.toUpperCase());
  return `${upper.slice(0, -1).join(', ')} or ${upper[upper.length - 1]}`;
}

export function fileExtension(fileName: string): string {
  const dot = fileName.lastIndexOf('.');
  return dot > 0 ? fileName.slice(dot + 1).toLowerCase() : '';
}

export type UploadCheck = { ok: true } | { ok: false; error: string };

export function checkUploadType(fileName: string, mimeType: string): UploadCheck {
  const extension = fileExtension(fileName);

  /*
   * hasOwnProperty, not `in`. `in` walks the prototype chain, so a file named
   * `payload.constructor` — or `.__proto__`, or `.toString` — satisfied the
   * allowlist that exists to keep executables out of a shared Drive folder, and
   * the request then died on an uncaught TypeError further down (SIGNATURES
   * ['constructor'] is the Object constructor, which is truthy but has no
   * .some). The user got a framework 500 with no reference number.
   *
   * Nothing was ever stored, because the crash happened before the upload — but
   * the only reason the allowlist held is that the NEXT check happened to throw
   * on the same prototype lookup. That is not a control, it is a coincidence,
   * and DocumentPanel already calls this function on its own with no content
   * check behind it.
   */
  if (!extension || !Object.prototype.hasOwnProperty.call(ALLOWED, extension)) {
    return {
      ok: false,
      error: `That file type is not accepted. Please upload a ${allowedExtensionsSentence()} file.`,
    };
  }

  const mime = (mimeType || '').toLowerCase().split(';')[0].trim();

  if (BLOCKED_MIME_PREFIXES.some((blocked) => mime.startsWith(blocked))) {
    return { ok: false, error: 'That file type is not accepted.' };
  }

  // A recognised-but-mismatched MIME type means the name and the contents
  // disagree, e.g. a .pdf that reports itself as a spreadsheet.
  const knownMimes = new Set(Object.values(ALLOWED).flat());
  if (mime && knownMimes.has(mime) && !ALLOWED[extension].includes(mime)) {
    return {
      ok: false,
      error: `That file looks like a ${mime} but is named .${extension}. Please check the file and try again.`,
    };
  }

  return { ok: true };
}

/**
 * What the file actually IS, read from its first bytes.
 *
 * checkUploadType() above judges the file by its NAME and by the MIME type the
 * browser claims — both of which are client-supplied strings in a multipart
 * body. `curl -F 'file=@evil.exe;filename=lease.pdf;type=application/pdf'`
 * satisfies every branch of it. That matters here more than in most apps,
 * because Section 8's design has staff browsing the shared Drive vault
 * directly: a file the app labels "Lease agreement.pdf" that Drive hands a
 * colleague as an executable is an internal phishing vector with the company's
 * own document store as the delivery mechanism.
 *
 * So the bytes get a vote. Only formats with a genuine, unambiguous signature
 * are checked — asking "does this look like a PDF" is answerable, asking "does
 * this look like a CSV" is not, and a check that guesses would start refusing
 * legitimate paperwork. Anything without a signature to check against passes
 * here and is left to the extension allowlist, which is where it was before.
 *
 * DOCX and XLSX are ZIP containers, so they share PK\x03\x04 with each other and
 * with every other OOXML file. That is enough to catch an executable renamed to
 * .docx, which is the thing being defended against.
 */
type Signature = { offset: number; bytes: number[]; label: string };

const SIGNATURES: Record<string, Signature[]> = {
  pdf: [{ offset: 0, bytes: [0x25, 0x50, 0x44, 0x46], label: 'PDF' }], // %PDF
  jpg: [{ offset: 0, bytes: [0xff, 0xd8, 0xff], label: 'JPEG' }],
  jpeg: [{ offset: 0, bytes: [0xff, 0xd8, 0xff], label: 'JPEG' }],
  png: [{ offset: 0, bytes: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], label: 'PNG' }],
  webp: [{ offset: 0, bytes: [0x52, 0x49, 0x46, 0x46], label: 'WebP' }], // RIFF
  heic: [{ offset: 4, bytes: [0x66, 0x74, 0x79, 0x70], label: 'HEIC' }], // ....ftyp
  docx: [{ offset: 0, bytes: [0x50, 0x4b, 0x03, 0x04], label: 'Word' }],
  xlsx: [{ offset: 0, bytes: [0x50, 0x4b, 0x03, 0x04], label: 'Excel' }],
  doc: [
    { offset: 0, bytes: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1], label: 'Word' },
  ],
  xls: [{ offset: 0, bytes: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1], label: 'Excel' }],
};

/** How much of the file the checks above can possibly need. */
export const SNIFF_BYTES = 16;

export function checkUploadContents(fileName: string, head: Uint8Array): UploadCheck {
  const extension = fileExtension(fileName);
  // Same prototype hazard as checkUploadType: SIGNATURES['constructor'] is a
  // function, which is truthy, so the "no signature known, allow it" guard below
  // was skipped and expected.some threw. Guarded here as well rather than only
  // upstream, because this function is exported and callable on its own.
  const expected = Object.prototype.hasOwnProperty.call(SIGNATURES, extension)
    ? SIGNATURES[extension]
    : undefined;
  if (!expected) return { ok: true };

  const matches = expected.some(
    (sig) =>
      head.length >= sig.offset + sig.bytes.length &&
      sig.bytes.every((b, i) => head[sig.offset + i] === b),
  );

  if (matches) return { ok: true };

  return {
    ok: false,
    error: `That file is named .${extension} but its contents are not a ${expected[0].label} file. Please check the file and upload it again.`,
  };
}
