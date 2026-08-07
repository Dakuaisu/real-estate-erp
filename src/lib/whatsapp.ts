import { formatDate, formatMoney } from './format';

/**
 * WhatsApp click-to-chat only (Build Spec Section 7.5).
 *
 * This file builds a wa.me URL and nothing else. There is no WhatsApp Business
 * API, no BSP, no message sending, no delivery or read tracking — the staff
 * member reviews the pre-filled text in WhatsApp and sends it themselves. That
 * is the whole feature, deliberately (Section 11).
 */

export type ReminderContext = {
  tenantName: string;
  tenantPhone: string;
  propertyName: string;
  unitLabel?: string | null;
  totalOutstanding: number;
  /** Oldest rent period still not fully covered, if any. */
  oldestUnpaidDueDate?: string | null;
  /** Set only when the tenant has already given a date. */
  expectedPaymentDate?: string | null;
};

/**
 * Default message templates. Exact wording is to be confirmed with the client
 * before launch (Section 7.5) — these are reasonable defaults so the flow is
 * testable end to end. Edit the two functions below and nothing else.
 *
 * Wording rules from Section 10: never "invoice", never "promise to pay".
 */

/** (a) Overdue, with no expected payment date on file. */
function overdueMessage(ctx: ReminderContext): string {
  const place = ctx.unitLabel ? `${ctx.unitLabel}, ${ctx.propertyName}` : ctx.propertyName;
  const since = ctx.oldestUnpaidDueDate
    ? ` The oldest amount has been due since ${formatDate(ctx.oldestUnpaidDueDate)}.`
    : '';
  return (
    `Namaste ${ctx.tenantName}, this is a reminder about the rent due for ${place}. ` +
    `The amount currently due is ${formatMoney(ctx.totalOutstanding)}.${since} ` +
    `Please let us know when you will be able to make the payment. Thank you.`
  );
}

/** (b) An expected payment date was given and it is today or has passed. */
function expectedDateMessage(ctx: ReminderContext): string {
  const place = ctx.unitLabel ? `${ctx.unitLabel}, ${ctx.propertyName}` : ctx.propertyName;
  return (
    `Namaste ${ctx.tenantName}, you had mentioned you would be paying the rent due for ${place} ` +
    `by ${formatDate(ctx.expectedPaymentDate)}. ` +
    `The amount still due is ${formatMoney(ctx.totalOutstanding)}. ` +
    `Could you please confirm the payment status? Thank you.`
  );
}

export function buildReminderMessage(ctx: ReminderContext): string {
  return ctx.expectedPaymentDate ? expectedDateMessage(ctx) : overdueMessage(ctx);
}

/** E.164 with the leading '+' and any spacing removed, as wa.me requires. */
export function toWaNumber(phone: string): string {
  return phone.replace(/[^\d]/g, '');
}

/* -------------------------------------------------------------------------
 * Getting to the chat quickly.
 *
 * wa.me is a REDIRECT PAGE, not a deep link. On a desktop browser it loads a
 * landing page, you press "Continue to Chat", it offers "Open WhatsApp Web",
 * and only then does the conversation appear — two page loads and two extra
 * clicks between pressing Message and being able to type. Staff chasing twenty
 * tenants pay that twenty times.
 *
 * web.whatsapp.com/send takes the same phone number and text and opens the
 * conversation directly in a WhatsApp Web tab that is already signed in. The
 * landing page never loads.
 *
 * Both forms are kept, because they are right in different places:
 *
 *   - DESKTOP gets web.whatsapp.com/send. That is where the interstitial costs
 *     the most and where WhatsApp Web is already open.
 *   - MOBILE keeps wa.me. On a phone wa.me hands straight to the installed app,
 *     which is already the fastest route — and web.whatsapp.com on a phone is
 *     the wrong destination entirely, since WhatsApp Web is not usable there.
 *
 * The anchor's href stays wa.me in both cases (see WhatsAppButton.tsx), so
 * middle-click, right-click → open in new tab, and a JavaScript failure all
 * still reach a working link. The speed-up is layered on top of that, not
 * substituted for it.
 * ---------------------------------------------------------------------- */

/** Where the chosen route is remembered between visits. */
const MODE_KEY = 'rent-collections.whatsapp-route';

/**
 * The four ways a reminder can leave this app.
 *
 * Two can promise one tab and two cannot, and which is which is the whole
 * reason this is a choice rather than a default:
 *
 *   web-new-tab   a new tab, reused if WhatsApp permits it — in practice it
 *                 does not, so expect a tab per reminder. Fine for one or two.
 *   web-same-tab  this tab goes to WhatsApp; Back brings you home. Exactly one
 *                 tab, always, because a second is never requested.
 *   copy          copies the message and opens nothing at all. For anyone who
 *                 already keeps WhatsApp Web in a pinned tab: switch to it,
 *                 find the tenant, paste. Zero tabs, ever.
 *   app           the WhatsApp desktop app. Fastest, opens no tab, but needs
 *                 Windows 10 or a Mac — there is no Windows 7 client.
 */
export type WhatsAppRoute = 'web-new-tab' | 'web-same-tab' | 'copy' | 'app';

/** What actually happened, so the caller can say the right thing. */
export type WhatsAppOutcome = 'opened' | 'copied' | 'blocked';

const ROUTES: WhatsAppRoute[] = ['web-new-tab', 'web-same-tab', 'copy', 'app'];

/** https://wa.me/<number>?text=… — the universal form, and the mobile one. */
export function waMeUrl(phone: string, message: string): string {
  return `https://wa.me/${toWaNumber(phone)}?text=${encodeURIComponent(message)}`;
}

/** https://web.whatsapp.com/send?phone=…&text=… — straight into the chat. */
export function waWebUrl(phone: string, message: string): string {
  return (
    `https://web.whatsapp.com/send?phone=${toWaNumber(phone)}` +
    `&text=${encodeURIComponent(message)}`
  );
}

/** whatsapp://send?phone=…&text=… — hands straight to the installed app. */
export function waAppUrl(phone: string, message: string): string {
  return `whatsapp://send?phone=${toWaNumber(phone)}&text=${encodeURIComponent(message)}`;
}

/**
 * Whether this browser is a phone or tablet, from the user agent.
 *
 * Deliberately not a viewport or pointer test: a narrow window on a laptop is
 * still a laptop. The user agent is the only signal that answers the question
 * actually being asked — is there a WhatsApp APP here to hand off to.
 *
 * The argument is injected so it can be tested; callers pass nothing.
 */
export function isMobileBrowser(
  userAgent: string = typeof navigator === 'undefined' ? '' : navigator.userAgent,
): boolean {
  return /Android|iPhone|iPad|iPod|Windows Phone|Mobile/i.test(userAgent);
}

/**
 * Which route this browser uses. A new tab unless somebody chooses otherwise.
 *
 * Not the app by default: `whatsapp://` reaches the desktop app only where that
 * app is installed, and where it is not, Chrome ignores the URL silently, so the
 * button would appear to do nothing.
 *
 * The older two-value setting is migrated rather than discarded, so anybody who
 * has already chosen is not quietly reset.
 */
export function readWhatsAppRoute(): WhatsAppRoute {
  if (typeof window === 'undefined') return 'web-new-tab';
  try {
    const v = window.localStorage.getItem(MODE_KEY);
    if (v === 'web') return 'web-new-tab';
    return (ROUTES as string[]).includes(v ?? '') ? (v as WhatsAppRoute) : 'web-new-tab';
  } catch {
    // Private mode, or storage disabled by policy.
    return 'web-new-tab';
  }
}

export function writeWhatsAppRoute(route: WhatsAppRoute): void {
  if (typeof window === 'undefined') return;
  try {
    window.localStorage.setItem(MODE_KEY, route);
  } catch {
    /* the button still works, it just will not remember */
  }
}

/** The fastest URL for the device in front of us, ignoring the app. */
export function fastWhatsAppUrl(phone: string, message: string, userAgent?: string): string {
  return isMobileBrowser(userAgent) ? waMeUrl(phone, message) : waWebUrl(phone, message);
}

/** The one tab every reminder tries to reuse. */
export const WHATSAPP_WINDOW_NAME = 'rent-collections-whatsapp';

/*
 * There is no way for a page to FIND an existing tab.
 *
 * Worth writing down, because it is the obvious idea and it is a dead end. A
 * browser exposes no API for listing, searching or attaching to the tabs a user
 * has open — not by URL, not by title, not by anything. That is deliberate: a
 * page that could see your other tabs could see where you bank. Only a browser
 * EXTENSION can do it, through chrome.tabs, and that is a different product with
 * its own install and review.
 *
 * The only handle a page ever gets on another tab is one it opened itself, and
 * even that is severed the moment the destination sends
 * Cross-Origin-Opener-Policy. Measured in Chromium against a local server:
 *
 *   no COOP              1st=opened 2nd=reused 3rd=reused  tabs=1
 *   COOP: same-origin    1st=opened 2nd=opened 3rd=opened  tabs=3
 *
 * WhatsApp Web behaves as the second row — reuse was tried in the field and a
 * new tab appeared every time. So `web-new-tab` below cannot promise one tab,
 * and the two routes that CAN promise it do so by never opening a tab at all.
 */
let waTab: Window | null = null;

/** Exposed for tests. Nothing in the application calls this. */
export function __resetWhatsAppTab(): void {
  waTab = null;
}

/**
 * Copy text without depending on the async clipboard API.
 *
 * navigator.clipboard needs a secure context and a permission that some managed
 * Chrome installs withhold, and these laptops are old and centrally managed. The
 * textarea fallback is deprecated and works everywhere, which is the trade this
 * needs: a reminder that silently fails to copy is worse than one that uses an
 * old API.
 */
function copyText(text: string): boolean {
  try {
    const el = document.createElement('textarea');
    el.value = text;
    // Off-screen rather than hidden: display:none and visibility:hidden are not
    // selectable, and execCommand('copy') copies the SELECTION.
    el.setAttribute('readonly', '');
    el.style.position = 'fixed';
    el.style.top = '-1000px';
    el.style.opacity = '0';
    document.body.appendChild(el);
    el.select();
    el.setSelectionRange(0, text.length);
    const ok = document.execCommand('copy');
    document.body.removeChild(el);
    if (ok) return true;
  } catch {
    /* fall through to the modern API */
  }
  try {
    void navigator.clipboard?.writeText(text);
    return true;
  } catch {
    return false;
  }
}

/** https://wa.me/<number>?text=<url-encoded message> */
export function buildWhatsAppLink(ctx: ReminderContext): string {
  return waMeUrl(ctx.tenantPhone, buildReminderMessage(ctx));
}

/* -------------------------------------------------------------------------
 * The statement, as a message.
 *
 * Same rules as the reminders above: this builds text and a wa.me URL, nothing
 * more. Click-to-chat cannot carry an attachment — that needs the Business API,
 * which Section 11 rules out — so the figures travel as words, and the printable
 * page covers anyone who wants paper.
 * ---------------------------------------------------------------------- */

export type StatementContext = {
  tenantName: string;
  tenantPhone: string;
  /** null for the whole account, "August 2026" for a single month. */
  monthLabel: string | null;
  /** One block per agreement on the statement. */
  agreements: { place: string; lines: string[]; charged: number; stillDue: number }[];
  totalCharged: number;
  totalStillDue: number;
  /** What the tenant owes overall. In month mode this is usually the larger. */
  totalOutstanding: number;
  oldestUnpaidDueDate?: string | null;
};

/**
 * The bottom line is worded differently in each mode, and that is the whole
 * point of having the two.
 *
 * A month's total is what the month CHARGED. For a tenant in arrears that is not
 * what they owe, so month mode says "Total for August" and, when the two differ,
 * names the account balance separately rather than letting the reader assume.
 * The account statement's total IS what they owe, so it says so.
 */
export function buildStatementMessage(ctx: StatementContext): string {
  if (!ctx.monthLabel && ctx.totalOutstanding <= 0) {
    return (
      `Namaste ${ctx.tenantName}, our records show nothing outstanding on your account. ` +
      `Thank you.`
    );
  }

  const blocks = ctx.agreements
    .map((a) => {
      const heading = ctx.monthLabel
        ? `${a.place} — ${formatMoney(a.charged)}`
        : `${a.place} — ${formatMoney(a.stillDue)}`;
      return `${heading}\n${a.lines.map((l) => `• ${l}`).join('\n')}`;
    })
    .join('\n\n');

  const since = ctx.oldestUnpaidDueDate
    ? ` The oldest amount has been due since ${formatDate(ctx.oldestUnpaidDueDate)}.`
    : '';

  if (ctx.monthLabel) {
    const settled =
      ctx.totalStillDue < ctx.totalCharged
        ? `\nAlready received against ${ctx.monthLabel}: ` +
          `${formatMoney(ctx.totalCharged - ctx.totalStillDue)}`
        : '';

    // Only when the account is behind beyond this month — otherwise repeating
    // the same figure under two names reads as a mistake.
    const account =
      ctx.totalOutstanding > ctx.totalStillDue
        ? `\n\nTotal outstanding on your account, including earlier months: ` +
          `${formatMoney(ctx.totalOutstanding)}.${since}`
        : '';

    return (
      `Namaste ${ctx.tenantName}, here is the statement for ${ctx.monthLabel}.\n\n` +
      `${blocks}\n\n` +
      `Total for ${ctx.monthLabel}: ${formatMoney(ctx.totalCharged)}${settled}${account}\n\n` +
      `Please let us know if anything looks wrong. Thank you.`
    );
  }

  return (
    `Namaste ${ctx.tenantName}, here is a summary of what is currently outstanding.\n\n` +
    `${blocks}\n\n` +
    `Total outstanding: ${formatMoney(ctx.totalOutstanding)}.${since}\n\n` +
    `Please let us know when you will be able to make the payment, or if anything looks wrong. ` +
    `Thank you.`
  );
}

/** https://wa.me/<number>?text=<the statement> — the href, and the fallback. */
export function buildStatementWhatsAppLink(ctx: StatementContext): string {
  return waMeUrl(ctx.tenantPhone, buildStatementMessage(ctx));
}


/**
 * Open the chat, or copy the message, according to the setting.
 *
 * Returns what happened rather than a bare boolean, because each needs a
 * different response from the caller: a navigation needs no comment, a copy
 * does, and a blocked popup means the caller should let its own href carry the
 * click instead of doing nothing.
 */
export function openWhatsApp(phone: string, message: string): WhatsAppOutcome {
  if (typeof window === 'undefined') return 'blocked';

  // On a phone wa.me hands to the installed app, which suspends the browser
  // rather than replacing the page — this tab is still here on return.
  if (isMobileBrowser()) {
    window.location.assign(waMeUrl(phone, message));
    return 'opened';
  }

  const route = readWhatsAppRoute();

  if (route === 'copy') {
    return copyText(message) ? 'copied' : 'blocked';
  }

  if (route === 'app') {
    // Straight to the operating system. Nothing to fall back FROM: if this does
    // nothing, the app is not installed and the setting is wrong, which the
    // Settings screen says in as many words.
    window.location.href = waAppUrl(phone, message);
    return 'opened';
  }

  const url = waWebUrl(phone, message);

  if (route === 'web-same-tab') {
    window.location.assign(url);
    return 'opened';
  }

  /*
   * web-new-tab. Reuse is still attempted, because it costs nothing and would
   * be correct the day WhatsApp stops severing the handle — but it is not
   * promised anywhere in the interface, because in the field it does not hold.
   */
  if (waTab && !waTab.closed) {
    try {
      waTab.location.href = url;
      waTab.focus();
      return 'opened';
    } catch {
      waTab = null;
    }
  }

  const opened = window.open(url, WHATSAPP_WINDOW_NAME);
  if (!opened) return 'blocked';
  waTab = opened;
  opened.focus();
  return 'opened';
}
