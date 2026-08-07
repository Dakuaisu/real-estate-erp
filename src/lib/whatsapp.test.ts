import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  __resetWhatsAppTab,
  buildStatementWhatsAppLink,
  buildWhatsAppLink,
  fastWhatsAppUrl,
  isMobileBrowser,
  toWaNumber,
  waAppUrl,
  readWhatsAppRoute,
  openWhatsApp,
  waMeUrl,
  waWebUrl,
  writeWhatsAppRoute,
  type ReminderContext,
} from './whatsapp';

const ctx: ReminderContext = {
  tenantName: 'Anil Sharma',
  tenantPhone: '+91 99900 12345',
  propertyName: 'Market Complex',
  unitLabel: 'Shop 1',
  totalOutstanding: 50000,
};

describe('toWaNumber', () => {
  it('strips the plus and any spacing', () => {
    expect(toWaNumber('+91 99900 12345')).toBe('919990012345');
  });
});

/*
 * The point of these two: wa.me is a REDIRECT PAGE. On desktop it renders a
 * "Continue to Chat" landing page, then offers "Open WhatsApp Web", and only
 * then opens the conversation — two page loads and two clicks per reminder.
 * web.whatsapp.com/send opens the chat directly.
 */
describe('the two URL forms', () => {
  it('wa.me carries the number in the path', () => {
    expect(waMeUrl('+919990012345', 'hello')).toBe('https://wa.me/919990012345?text=hello');
  });

  it('web.whatsapp.com carries it as a query parameter', () => {
    expect(waWebUrl('+919990012345', 'hello')).toBe(
      'https://web.whatsapp.com/send?phone=919990012345&text=hello',
    );
  });

  it('percent-encodes the message in both, including newlines', () => {
    const message = 'Namaste Anil,\nyou owe ₹50,000 & counting';
    for (const url of [waMeUrl('+919990012345', message), waWebUrl('+919990012345', message)]) {
      expect(url).toContain(encodeURIComponent(message));
      expect(url).not.toContain('\n');
      expect(url).not.toContain(' ');
    }
  });
});

describe('isMobileBrowser', () => {
  it.each([
    'Mozilla/5.0 (Linux; Android 14; SM-G991B) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148',
    'Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148',
  ])('recognises a phone or tablet', (ua) => {
    expect(isMobileBrowser(ua)).toBe(true);
  });

  it.each([
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120 Safari/537.36',
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/17 Safari/605.1.15',
  ])('does not mistake a desktop for one', (ua) => {
    expect(isMobileBrowser(ua)).toBe(false);
  });

  it('treats an unknown agent as desktop', () => {
    // Desktop is the safe default: the worst case is WhatsApp Web on a machine
    // that has the app, which still opens the chat. The reverse — sending a
    // desktop to wa.me — reintroduces the interstitial this exists to remove.
    expect(isMobileBrowser('')).toBe(false);
  });
});

describe('fastWhatsAppUrl', () => {
  it('sends a desktop straight to the chat, skipping wa.me', () => {
    const url = fastWhatsAppUrl('+919990012345', 'hi', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)');
    expect(url.startsWith('https://web.whatsapp.com/send?')).toBe(true);
  });

  it('leaves a phone on wa.me, which hands off to the installed app', () => {
    const url = fastWhatsAppUrl('+919990012345', 'hi', 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0)');
    expect(url.startsWith('https://wa.me/')).toBe(true);
  });
});

describe('the href never changes', () => {
  // Middle-click, right-click → open in new tab, and any JavaScript failure all
  // fall back to this, so it must stay a plain universal wa.me link.
  it('reminder links stay on wa.me', () => {
    expect(buildWhatsAppLink(ctx).startsWith('https://wa.me/919990012345?text=')).toBe(true);
  });

  it('statement links stay on wa.me', () => {
    const link = buildStatementWhatsAppLink({
      tenantName: 'Anil Sharma',
      tenantPhone: '+919990012345',
      monthLabel: null,
      agreements: [],
      totalCharged: 0,
      totalStillDue: 0,
      totalOutstanding: 0,
    });
    expect(link.startsWith('https://wa.me/919990012345?text=')).toBe(true);
  });
});


describe('waAppUrl', () => {
  it('is the scheme the desktop app registers', () => {
    expect(waAppUrl('+91 99900 12345', 'hello')).toBe(
      'whatsapp://send?phone=919990012345&text=hello',
    );
  });

  it('encodes a real reminder, newlines and rupee sign included', () => {
    const message = 'Namaste Anil,\nyou owe ₹50,000 & counting';
    const url = waAppUrl('+919990012345', message);
    expect(url).toContain(encodeURIComponent(message));
    expect(url).not.toContain('\n');
    expect(url).not.toContain(' ');
  });
});

/*
 * The setting, and why there is one.
 *
 * `whatsapp://` reaches the desktop app only where that app is installed. Where
 * it is not, Chrome ignores the URL silently — no event, no error — so there is
 * nothing to detect and the previous version's 1.4-second "did anything
 * happen?" wait was pure cost on every click. Defaulting to the app would make
 * the button appear to do nothing on a machine without it.
 */
describe('readWhatsAppRoute', () => {
  const store = new Map<string, string>();

  beforeEach(() => {
    store.clear();
    vi.stubGlobal('window', {
      localStorage: {
        getItem: (k: string) => store.get(k) ?? null,
        setItem: (k: string, v: string) => void store.set(k, v),
      },
    });
  });

  afterEach(() => vi.unstubAllGlobals());

  it('is a new tab until somebody chooses otherwise', () => {
    expect(readWhatsAppRoute()).toBe('web-new-tab');
  });

  it('migrates the older two-value setting instead of resetting it', () => {
    store.set('rent-collections.whatsapp-route', 'web');
    expect(readWhatsAppRoute()).toBe('web-new-tab');
  });

  it.each(['web-same-tab', 'copy', 'app'] as const)('remembers %s', (route) => {
    writeWhatsAppRoute(route);
    expect(readWhatsAppRoute()).toBe(route);
  });

  it('remembers the desktop app once chosen', () => {
    writeWhatsAppRoute('app');
    expect(readWhatsAppRoute()).toBe('app');
  });

  it('goes back when switched back', () => {
    writeWhatsAppRoute('app');
    writeWhatsAppRoute('web-new-tab');
    expect(readWhatsAppRoute()).toBe('web-new-tab');
  });

  it('treats an unrecognised stored value as the default rather than trusting it', () => {
    store.set('rent-collections.whatsapp-route', 'desktop');
    expect(readWhatsAppRoute()).toBe('web-new-tab');
  });

  it('falls back to Web when storage throws, as it does in private mode', () => {
    vi.stubGlobal('window', {
      localStorage: {
        getItem() {
          throw new Error('storage disabled by policy');
        },
        setItem() {
          throw new Error('storage disabled by policy');
        },
      },
    });
    expect(readWhatsAppRoute()).toBe('web-new-tab');
    expect(() => writeWhatsAppRoute('app')).not.toThrow();
  });
});

/*
 * Tab reuse.
 *
 * Verified in a real Chromium against a local server sending each header:
 *
 *   no COOP              1st=opened 2nd=reused 3rd=reused  tabs=1
 *   COOP: same-origin    1st=opened 2nd=opened 3rd=opened  tabs=3
 *
 * So reuse is correct code whose OUTCOME depends on what WhatsApp serves. These
 * tests pin the behaviour this module controls: reuse when the handle is
 * usable, and a clean fall back to a new tab when it is not — never a thrown
 * error, and never a silently dead button.
 */
describe('openWhatsApp tab reuse', () => {
  let opened: string[];
  let assigned: string[];
  let tab: { closed: boolean; focus: () => void; location: { href: string } };
  let blockPopup: boolean;
  let severed: boolean;

  beforeEach(() => {
    __resetWhatsAppTab();
    opened = [];
    assigned = [];
    blockPopup = false;
    severed = false;
    tab = {
      closed: false,
      focus: () => {},
      get location(): { href: string } {
        if (severed) throw new Error('cross-origin handle severed');
        return {
          set href(v: string) {
            assigned.push(v);
          },
          get href() {
            return '';
          },
        };
      },
    };
    vi.stubGlobal('window', {
      localStorage: { getItem: () => 'web-new-tab', setItem: () => {} },
      open: (url: string) => {
        opened.push(url);
        return blockPopup ? null : tab;
      },
    });
    vi.stubGlobal('navigator', { userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' });
  });

  afterEach(() => vi.unstubAllGlobals());

  it('opens a tab the first time', () => {
    expect(openWhatsApp('+919990012345', 'one')).toBe('opened');
    expect(opened).toHaveLength(1);
    expect(opened[0]).toContain('web.whatsapp.com/send');
  });

  it('re-points the same tab afterwards instead of opening more', () => {
    openWhatsApp('+919990012345', 'one');
    openWhatsApp('+919990012399', 'two');
    openWhatsApp('+919990012388', 'three');

    expect(opened).toHaveLength(1);
    expect(assigned).toHaveLength(2);
    expect(assigned[1]).toContain('919990012388');
  });

  it('opens a fresh tab once the old one has been closed', () => {
    openWhatsApp('+919990012345', 'one');
    tab.closed = true;
    openWhatsApp('+919990012399', 'two');
    expect(opened).toHaveLength(2);
  });

  it('falls back to a new tab when the handle has been severed', () => {
    openWhatsApp('+919990012345', 'one');
    severed = true;
    expect(openWhatsApp('+919990012399', 'two')).toBe('opened');
    expect(opened).toHaveLength(2);
  });

  it('reports failure when the popup is blocked, so the caller can leave the href to it', () => {
    blockPopup = true;
    expect(openWhatsApp('+919990012345', 'one')).toBe('blocked');
  });
});


/*
 * The two routes that actually guarantee one tab, and the one that guarantees
 * none. Tab reuse is attempted on web-new-tab but never promised: WhatsApp Web
 * severs the handle, which was confirmed in the field after being measured in
 * Chromium against a local server sending the same header.
 */
describe('the routes that control tabs', () => {
  let opened: string[];
  let assigned: string[];
  let copiedText: string[];
  let route: string;

  beforeEach(() => {
    __resetWhatsAppTab();
    opened = [];
    assigned = [];
    copiedText = [];
    route = 'web-new-tab';
    vi.stubGlobal('window', {
      localStorage: { getItem: () => route, setItem: () => {} },
      open: (url: string) => {
        opened.push(url);
        return { closed: false, focus: () => {}, location: { href: '' } };
      },
      location: {
        assign: (url: string) => void assigned.push(url),
        set href(v: string) {
          assigned.push(v);
        },
        get href() {
          return '';
        },
      },
    });
    vi.stubGlobal('navigator', { userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' });
    vi.stubGlobal('document', {
      createElement: () => ({
        value: '',
        style: {},
        setAttribute: () => {},
        select: () => {},
        setSelectionRange: () => {},
      }),
      body: { appendChild: () => {}, removeChild: () => {} },
      execCommand: (cmd: string) => {
        if (cmd === 'copy') copiedText.push('copied');
        return true;
      },
    });
  });

  afterEach(() => vi.unstubAllGlobals());

  it('web-same-tab never opens a tab — it navigates this one', () => {
    route = 'web-same-tab';
    expect(openWhatsApp('+919990012345', 'hello')).toBe('opened');
    expect(opened).toHaveLength(0);
    expect(assigned[0]).toContain('web.whatsapp.com/send');
  });

  it('copy opens nothing at all and reports the copy', () => {
    route = 'copy';
    expect(openWhatsApp('+919990012345', 'hello')).toBe('copied');
    expect(opened).toHaveLength(0);
    expect(assigned).toHaveLength(0);
    expect(copiedText).toHaveLength(1);
  });

  it('the desktop app opens no tab either', () => {
    route = 'app';
    expect(openWhatsApp('+919990012345', 'hello')).toBe('opened');
    expect(opened).toHaveLength(0);
    expect(assigned[0]?.startsWith('whatsapp://send')).toBe(true);
  });

  it('web-new-tab is the one that opens tabs', () => {
    route = 'web-new-tab';
    expect(openWhatsApp('+919990012345', 'hello')).toBe('opened');
    expect(opened).toHaveLength(1);
  });
});
