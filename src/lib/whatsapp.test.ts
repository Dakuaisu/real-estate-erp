import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { formatDate } from './format';
import {
  __resetWhatsAppTab,
  buildReminderMessage,
  buildStatementMessage,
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
  type StatementContext,
} from './whatsapp';
import { statementRentLine } from './rent';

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

  it('copy opens nothing at all and reports the copy', async () => {
    route = 'copy';
    await expect(openWhatsApp('+919990012345', 'hello')).resolves.toBe('copied');
    expect(opened).toHaveLength(0);
    expect(assigned).toHaveLength(0);
    expect(copiedText).toHaveLength(1);
  });

  it('does not report a copy when the legacy method fails and the clipboard is unavailable', async () => {
    route = 'copy';
    document.execCommand = () => false;
    await expect(openWhatsApp('+919990012345', 'new reminder')).resolves.toBe('blocked');
    expect(opened).toEqual([]);
    expect(assigned).toEqual([]);
  });

  it('waits for the clipboard, including when it rejects', async () => {
    route = 'copy';
    document.execCommand = () => false;
    const writeText = vi.fn().mockRejectedValueOnce(new Error('clipboard denied')).mockResolvedValueOnce(undefined);
    vi.stubGlobal('navigator', { userAgent: '', clipboard: { writeText } });
    await expect(openWhatsApp('+919990012345', 'first')).resolves.toBe('blocked');
    await expect(openWhatsApp('+919990012345', 'second')).resolves.toBe('copied');
    expect(writeText.mock.calls).toEqual([['first'], ['second']]);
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

describe('a tenant statement names rent separately from electricity and charges', () => {
  const august = { period_start: '2026-08-01', due_date: '2026-08-05', received: false };
  const september = { period_start: '2026-09-01', due_date: '2026-09-05', received: false };
  const asOf = '2026-09-06';
  const base: StatementContext = {
    tenantName: 'Demo Tenant', tenantPhone: '+919990012345', monthLabel: null,
    agreements: [{ place: 'Shop 1', lines: [], rentLines: [august, september].map((m) => statementRentLine(m, asOf)) }],
    totalCharged: 0, totalStillDue: 0, totalOutstanding: 0,
  };

  it('names the unpaid months on a rent-only account without declaring it settled', () => {
    const message = buildStatementMessage(base);
    expect(message).toContain('Rent for August 2026: not received');
    expect(message).toContain('Rent for September 2026: not received');
    expect(message).not.toMatch(/₹|nothing outstanding|no pending items/i);
  });

  it.each([false, true])('reports the selected rent month as received=%s', (received) => {
    const message = buildStatementMessage({
      ...base,
      monthLabel: 'September 2026',
      agreements: [{ place: 'Shop 1', lines: [], rentLines: [statementRentLine({ ...september, received }, asOf)] }],
    });
    expect(message).toContain(`Rent for September 2026: ${received ? 'received' : 'not received'}`);
    expect(message).not.toMatch(/₹|August 2026/i);
  });

  it('labels the total for a mixed account as electricity and charges', () => {
    const message = buildStatementMessage({ ...base, totalOutstanding: 7000 });
    expect(message).toContain('Rent for September 2026: not received');
    expect(message).toContain('Electricity and charges still due: ₹7,000.');
  });
});

/*
 * What the tenant is told they owe.
 *
 * Two debts described two ways on purpose: electricity and charges carry a
 * figure because the office computed it, rent carries a month because the
 * system deliberately no longer holds what rent is worth. The case that matters
 * most is the third one — a tenant behind on rent with nothing else outstanding
 * must still be told something, not sent a message quoting 0.00.
 */
describe('buildReminderMessage — what is said to be owed', () => {
  const base: ReminderContext = {
    tenantName: 'Anil Sharma',
    tenantPhone: '+91 99900 12345',
    propertyName: 'Market Complex',
    unitLabel: 'Shop 1',
    totalOutstanding: 0,
  };

  it('quotes a figure for utilities and names the month for rent', () => {
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 5000,
      unpaidRentMonths: ['2026-08-01'],
    });
    expect(msg).toContain('plus rent for August 2026');
    expect(msg).toContain('5,000');
  });

  it('lists several unpaid months in one clause', () => {
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 5000,
      unpaidRentMonths: ['2026-08-01', '2026-09-01', '2026-10-01'],
    });
    expect(msg).toContain('August 2026, September 2026 and October 2026');
  });

  it('says rent is due when nothing else is outstanding', () => {
    const msg = buildReminderMessage({ ...base, unpaidRentMonths: ['2026-08-01'] });
    expect(msg).toContain('Rent for August 2026 is still due.');
    // The whole point: never quote a rupee figure for rent, and never print 0.
    expect(msg).not.toContain('0.00');
    expect(msg).not.toMatch(/₹\s*0/);
  });

  it('quotes only the figure when no rent month is outstanding', () => {
    const msg = buildReminderMessage({ ...base, totalOutstanding: 4000 });
    expect(msg).toContain('The amount currently due for electricity and charges is');
    expect(msg).not.toContain('rent for');
  });

  it('names the arrears alone, as part of the total', () => {
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 11912.02,
      currentMonthDue: 2340,
      arrearsDue: 9572.02,
      unpaidRentMonths: ['2026-08-01', '2026-09-01'],
    });
    expect(msg).toContain('is ₹11,912.02, plus rent for August 2026 and September 2026.');
    expect(msg).toContain('Of that, ₹9,572.02 is due from earlier months.');
    // "Of that," keeps the arrears visibly part of the total. Without it the
    // figure reads as a second, additional debt.
    expect(msg).not.toContain('is for this month');
  });

  it('says nothing about earlier months when there are none', () => {
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 2340,
      currentMonthDue: 2340,
      arrearsDue: 0,
    });
    // While the sentence named both halves, "and ₹0 is from earlier months" was
    // worth printing. Alone it is a sentence with no content, and the total
    // above it has already said everything.
    expect(msg).not.toContain('Of that');
    expect(msg).not.toContain('₹0');
    expect(msg).toContain('The amount currently due for electricity and charges is ₹2,340.');
  });

  it('says nothing about the split if the app is ahead of its migration', () => {
    // Number(row.current_month_due) is NaN until 20260822000900 is applied, and
    // formatMoney renders NaN as "₹0" — so without this guard every tenant would
    // be told ₹0 this month and ₹0 earlier, under a correct total.
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 4000,
      currentMonthDue: Number(undefined),
      arrearsDue: Number(undefined),
    });
    expect(msg).not.toContain('Of that');
    expect(msg).toContain('is ₹4,000.');
  });

  it('says nothing about the split when the caller has no split to give', () => {
    // The tenant screen builds its reminder from get_tenant_page, which does not
    // return the breakdown. Half a split is worse than none.
    const msg = buildReminderMessage({ ...base, totalOutstanding: 4000 });
    expect(msg).not.toContain('Of that');
  });

  it('never calls the figure electricity alone — it includes CAM and other charges', () => {
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 4000,
      unpaidRentMonths: ['2026-09-01'],
    });
    // A tenant told they owe 4,000 "for electricity" when part of it is CAM has
    // been sent a wrong bill in writing, and the app cannot see the split.
    expect(msg).toContain('for electricity and charges');
    expect(msg).not.toContain('electricity amount');
  });

  it('signs off as the team, on its own line, in both variants', () => {
    const overdue = buildReminderMessage({ ...base, totalOutstanding: 4000 });
    const expected = buildReminderMessage({
      ...base,
      totalOutstanding: 4000,
      expectedPaymentDate: '2026-08-20',
    });
    expect(overdue.endsWith('Thank you\n( Maxtra team )')).toBe(true);
    expect(expected.endsWith('Thank you\n( Maxtra team )')).toBe(true);
  });

  it('never dates the oldest unpaid line, even when it has the date', () => {
    // Dropped at the client's request on 5 September 2026: the reminder was
    // three sentences of arithmetic before it reached the question. The context
    // field is still populated by every caller, so this asserts the message
    // ignores it rather than that the value is absent.
    const withDate = buildReminderMessage({
      ...base,
      totalOutstanding: 4000,
      oldestUnpaidDueDate: '2026-09-05',
    });
    expect(withDate).not.toContain('oldest amount');
    expect(withDate).not.toContain('has been due since');
    expect(withDate).not.toContain(formatDate('2026-09-05'));
    expect(withDate).not.toContain('—');
  });

  it('keeps the year, so a January chase for November is unambiguous', () => {
    const msg = buildReminderMessage({ ...base, unpaidRentMonths: ['2025-11-01'] });
    expect(msg).toContain('November 2025');
  });

  it('never prices rent, even when the tenant has given a date', () => {
    const msg = buildReminderMessage({
      ...base,
      totalOutstanding: 1200,
      unpaidRentMonths: ['2026-08-01'],
      expectedPaymentDate: '2026-08-20',
    });
    expect(msg).toContain('plus rent for August 2026');
    expect(msg).toContain('confirm the payment status');
  });
});
