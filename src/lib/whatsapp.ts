import { formatDate, formatMonthLong, formatMoney } from './format';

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
  /**
   * Rupees owed for ELECTRICITY AND CHARGES only. Rent is not priced by this
   * system, so it is never part of this figure.
   */
  totalOutstanding: number;
  /**
   * The months whose rent nobody has ticked as received, oldest first, as
   * period_start dates.
   *
   * The message names these months and does NOT put a figure against them. The
   * tenant knows their own rent — it is fixed and it is in their agreement — so
   * "plus rent for August" is both complete and true, where quoting a number the
   * system does not hold would be neither.
   */
  unpaidRentMonths?: string[] | null;
  /**
   * totalOutstanding split by when it was raised: what this month put on the
   * account, and what was still owed before it. They sum to totalOutstanding.
   *
   * OPTIONAL, and the message says nothing about the split unless BOTH are
   * given. Only the follow-up query returns them; the tenant screen builds its
   * reminder from get_tenant_page, which does not, and a half-known split is
   * worse than none — "₹2,340 this month" beside a total of ₹11,912 with no
   * account of the difference invites exactly the question it was meant to
   * answer.
   */
  currentMonthDue?: number | null;
  arrearsDue?: number | null;
  /**
   * Oldest rent period still not fully covered, if any.
   *
   * NO LONGER READ BY THE REMINDER. It carried "Your oldest amount has been due
   * since 5 Jun 2026.", dropped at the client's request on 5 September 2026 as
   * one sentence too many. Kept on the type because all four callers already
   * hold the value and buildStatementMessage still uses the same idea, so
   * restoring the sentence is a two-line change here rather than four files of
   * churn to put the field back.
   */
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

/** "August 2026", "August and September 2026", "August, September and October 2026". */
function monthList(months: string[]): string {
  const names = months.map(formatMonthLong);
  if (names.length === 1) return names[0];
  return `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`;
}

/**
 * What the tenant owes, in one clause.
 *
 * Two kinds of debt, described in the two ways they are actually known. The
 * electricity and the charges carry a figure because the office worked it out
 * and the tenant has no way to. The rent carries a month and no figure, because
 * the opposite is true: it is fixed, it is in their agreement, and this system
 * deliberately no longer holds it.
 *
 * Writing "the amount due is 5,000" while the tenant is also three months behind
 * on rent would be a message they could screenshot and hold against the
 * landlord. "5,000, plus rent for August, September and October" is the whole
 * truth without the system pretending to know a number it does not.
 *
 * THE FIGURE IS NAMED AS "ELECTRICITY AND CHARGES", both of them, and that is
 * not padding. totalOutstanding sums rent_dues of kind electricity AND kind
 * charge — CAM, parking, maintenance — so calling it the electricity amount
 * would be false the day a CAM rule is added to a lease, and false in the
 * direction that matters: a tenant told they owe X "for electricity" when a
 * third of it is CAM has been sent a wrong bill, in writing.
 */
/**
 * " Of that, ₹9,572.02 is due from earlier months."
 *
 * ONE short sentence naming the arrears alone. It used to name both halves —
 * this month's figure and the earlier one — and was followed by a second
 * sentence dating the oldest unpaid line. The office asked for both to go on
 * 5 September 2026: on a phone that is three sentences of arithmetic before the
 * reader reaches the actual question, and of the two figures the arrears is the
 * one that changes the conversation.
 *
 * "OF THAT," IS LOAD-BEARING, not filler. Without it, "₹9,572.02 is due from
 * earlier months" sitting beside a total of ₹11,912.02 reads as a SECOND,
 * additional debt — which is precisely the confusion this sentence exists to
 * prevent. Keep the two figures visibly parts of one total.
 *
 * SILENT WHEN THE ARREARS ARE ZERO, which reverses the old rule deliberately.
 * While the sentence named both halves, "and ₹0 is from earlier months" was the
 * reassuring case and worth printing — it told a tenant who had paid every month
 * that nobody was chasing them for history. Standing alone it says nothing: a
 * tenant behind only on this month would read "Of that, ₹0.00 is due from
 * earlier months" as a sentence with no content, and the total above it has
 * already told them everything.
 *
 * Silent when either half is missing. See the note on ReminderContext: the
 * tenant screen has no split to give, and a partial one misleads.
 */
function splitSentence(ctx: ReminderContext): string {
  const current = ctx.currentMonthDue;
  const arrears = ctx.arrearsDue;
  /*
   * Number.isFinite, not a null check, and this is the guard that matters during
   * a deploy. The callers build these with Number(row.arrears_due), and until
   * 20260822000900 is applied the RPC does not return that column — so the value
   * is Number(undefined), which is NaN, and formatMoney renders NaN as "₹0". An
   * app shipped ahead of its migration would tell every tenant that ₹0 is due
   * from earlier months, under a correct total. Silence is right in that window.
   *
   * BOTH halves are still tested even though only the arrears is printed. A
   * caller that cannot supply currentMonthDue has no split at all, and an
   * arrears figure from such a caller cannot be checked against the total — the
   * same reason this sentence has always been all-or-nothing.
   */
  if (!Number.isFinite(current as number) || !Number.isFinite(arrears as number)) return '';
  if (ctx.totalOutstanding <= 0) return '';
  if ((arrears as number) <= 0) return '';
  return ` Of that, ${formatMoney(arrears)} is due from earlier months.`;
}

function owedClause(ctx: ReminderContext): string {
  const money = ctx.totalOutstanding > 0 ? formatMoney(ctx.totalOutstanding) : null;
  const months = ctx.unpaidRentMonths?.length ? monthList(ctx.unpaidRentMonths) : null;

  const split = splitSentence(ctx);

  if (money && months) {
    return (
      `The amount currently due for electricity and charges is ${money}, ` +
      `plus rent for ${months}.${split}`
    );
  }
  if (money) return `The amount currently due for electricity and charges is ${money}.${split}`;
  if (months) return `Rent for ${months} is still due.`;
  // Reached only if a reminder is sent to somebody who owes nothing, which the
  // follow-up list will not do. Say nothing rather than say "0.00".
  return '';
}

/**
 * How every reminder signs off.
 *
 * One constant so the two variants cannot drift apart, and on its own line
 * because a tenant reading this on a phone should be able to see at a glance who
 * it is from before they read the amount.
 */
const SIGN_OFF = '\n( Maxtra team )';


/** (a) Overdue, with no expected payment date on file. */
function overdueMessage(ctx: ReminderContext): string {
  const place = ctx.unitLabel ? `${ctx.unitLabel}, ${ctx.propertyName}` : ctx.propertyName;
  return (
    `Namaste ${ctx.tenantName}, this is a reminder about the amount due for ${place}. ` +
    `${owedClause(ctx)} ` +
    `Please let us know when you will be able to make the payment. Thank you${SIGN_OFF}`
  );
}

/** (b) An expected payment date was given and it is today or has passed. */
function expectedDateMessage(ctx: ReminderContext): string {
  const place = ctx.unitLabel ? `${ctx.unitLabel}, ${ctx.propertyName}` : ctx.propertyName;
  return (
    `Namaste ${ctx.tenantName}, you had mentioned you would be paying the amount due for ${place} ` +
    `by ${formatDate(ctx.expectedPaymentDate)}. ${owedClause(ctx)} ` +
    `Could you please confirm the payment status? Thank you${SIGN_OFF}`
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
 * Try the synchronous copy first, then wait for the modern clipboard API.
 *
 * navigator.clipboard needs a secure context and a permission that some managed
 * Chrome installs withhold, and these laptops are old and centrally managed. The
 * textarea fallback is deprecated and works everywhere, which is the trade this
 * needs: a reminder that silently fails to copy is worse than one that uses an
 * old API.
 */
async function copyText(text: string): Promise<boolean> {
  let el: HTMLTextAreaElement | undefined;
  try {
    el = document.createElement('textarea');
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
    if (document.execCommand('copy')) return true;
  } catch {
    /* fall through to the modern API */
  } finally {
    if (el?.parentNode) el.parentNode.removeChild(el);
  }
  try {
    if (!navigator.clipboard) return false;
    await navigator.clipboard.writeText(text);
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
  agreements: { place: string; lines: string[]; rentLines: string[] }[];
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
  if (!ctx.monthLabel && ctx.totalOutstanding <= 0 && !ctx.agreements.some((a) => a.rentLines.length > 0)) {
    return (
      `Namaste ${ctx.tenantName}, there are no pending items on this statement. ` +
      `Thank you.`
    );
  }

  const blocks = ctx.agreements
    .map((a) => [a.place, ...[...a.rentLines, ...a.lines].map((l) => `• ${l}`)].join('\n'))
    .join('\n\n');

  const since = ctx.oldestUnpaidDueDate
    ? ` The oldest amount has been due since ${formatDate(ctx.oldestUnpaidDueDate)}.`
    : '';

  if (ctx.monthLabel) {
    const settled =
      ctx.totalStillDue < ctx.totalCharged
        ? `\nAlready received for bills in ${ctx.monthLabel}: ` +
          `${formatMoney(ctx.totalCharged - ctx.totalStillDue)}`
        : '';

    // Only when the account is behind beyond this month — otherwise repeating
    // the same figure under two names reads as a mistake.
    const account =
      ctx.totalOutstanding > ctx.totalStillDue
        ? `\n\nElectricity and charges still due on your account, including earlier months: ` +
          `${formatMoney(ctx.totalOutstanding)}.${since}`
        : '';

    return (
      `Namaste ${ctx.tenantName}, here is the statement for ${ctx.monthLabel}.\n\n` +
      `${blocks}` +
      (ctx.totalCharged > 0
        ? `\n\nElectricity and charges for ${ctx.monthLabel}: ${formatMoney(ctx.totalCharged)}${settled}`
        : '') +
      `${account}\n\n` +
      `Please let us know if anything looks wrong. Thank you.`
    );
  }

  return (
    `Namaste ${ctx.tenantName}, here is a summary of what is currently outstanding.\n\n` +
    `${blocks}\n\n` +
    (ctx.totalOutstanding > 0
      ? `Electricity and charges still due: ${formatMoney(ctx.totalOutstanding)}.${since}\n\n`
      : '') +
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
export function openWhatsApp(phone: string, message: string): WhatsAppOutcome | Promise<WhatsAppOutcome> {
  if (typeof window === 'undefined') return 'blocked';

  // On a phone wa.me hands to the installed app, which suspends the browser
  // rather than replacing the page — this tab is still here on return.
  if (isMobileBrowser()) {
    window.location.assign(waMeUrl(phone, message));
    return 'opened';
  }

  const route = readWhatsAppRoute();

  if (route === 'copy') {
    return copyText(message).then((copied) => copied ? 'copied' : 'blocked');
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

/** Preserve native link behavior for modified clicks and blocked popups. */
export function handleWhatsAppLinkClick(
  event: Pick<MouseEvent, 'metaKey' | 'ctrlKey' | 'shiftKey' | 'altKey' | 'button' | 'preventDefault'>,
  phone: string,
  message: string,
  onCopy: (outcome: WhatsAppOutcome) => void,
) {
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) return;
  // Popup handling stays synchronous, so the fallback href still works. In
  // copy mode suppress navigation now, and report only the clipboard's result.
  const outcome = openWhatsApp(phone, message);
  if (outcome === 'blocked') return;
  event.preventDefault();
  if (typeof outcome !== 'string') void outcome.then(onCopy);
}
