import Link from 'next/link';
import { cloneElement, isValidElement, useId } from 'react';
import type { ComponentProps, ReactNode } from 'react';

/**
 * Shared UI primitives — the whole visual vocabulary of the app.
 *
 * Everything here reads semantic tokens from globals.css rather than raw palette
 * steps, so "overdue" is decided in one place instead of at every call site. Pages
 * compose these; they should not be reaching for one-off colour utilities.
 *
 * Density is deliberately tighter on desktop and looser on mobile: office staff
 * want to see a lot at once, field staff want a thumb-sized target.
 */

/* ---------------------------------------------------------------------------
 * Buttons
 * ------------------------------------------------------------------------ */

type ButtonVariant = 'primary' | 'secondary' | 'ghost' | 'danger' | 'whatsapp';

/**
 * `md` is the default and stays at 44px on mobile for touch. `sm` is for
 * secondary controls in a page header or table row, where a full-size button
 * would shout.
 */
type ButtonSize = 'md' | 'sm';

const BUTTON_BASE =
  'inline-flex select-none items-center justify-center gap-2 rounded-control border font-medium ' +
  'transition-[background-color,border-color,color,box-shadow] duration-100 ' +
  'disabled:pointer-events-none disabled:opacity-50';

/**
 * Size is a prop, never a className override: two conflicting Tailwind utilities
 * on one element resolve by stylesheet order, not source order, which is how
 * buttons silently end up under the 44px touch target.
 */
const BUTTON_SIZES: Record<ButtonSize, string> = {
  md: 'min-h-11 px-3.5 py-2.5 text-[0.9375rem] md:min-h-10',
  sm: 'min-h-11 px-3 py-1.5 text-sm md:min-h-8',
};

const BUTTON_VARIANTS: Record<ButtonVariant, string> = {
  primary:
    'border-accent bg-accent text-white shadow-panel hover:border-accent-hover hover:bg-accent-hover active:bg-accent-hover',
  secondary:
    'border-line bg-surface text-ink shadow-panel hover:border-line-strong hover:bg-sunken active:bg-sunken',
  ghost: 'border-transparent bg-transparent text-ink-muted hover:bg-sunken hover:text-ink',
  danger: 'border-critical-line bg-surface text-critical hover:bg-critical-soft',
  whatsapp:
    'border-whatsapp bg-whatsapp text-white shadow-panel hover:border-whatsapp-hover hover:bg-whatsapp-hover',
};

export function buttonClass(
  variant: ButtonVariant = 'primary',
  full = false,
  size: ButtonSize = 'md',
) {
  return [BUTTON_BASE, BUTTON_SIZES[size], BUTTON_VARIANTS[variant], full ? 'w-full' : ''].join(' ');
}

type ButtonStyleProps = { variant?: ButtonVariant; full?: boolean; size?: ButtonSize };

/**
 * `type` defaults to "button", ahead of the spread so a call site asking for
 * "submit" still gets it.
 *
 * HTML's own default is "submit", which means a Cancel or a "Show more" dropped
 * into a form with no type submits that form. Every Button in the app happens to
 * pass a type today; this is so the next one written under time pressure cannot
 * post a half-filled payment because somebody wanted to collapse a section.
 */
export function Button({
  variant = 'primary',
  full = false,
  size = 'md',
  className = '',
  ...props
}: ComponentProps<'button'> & ButtonStyleProps) {
  return (
    <button
      type="button"
      className={`${buttonClass(variant, full, size)} ${className}`}
      {...props}
    />
  );
}

export function ButtonLink({
  variant = 'primary',
  full = false,
  size = 'md',
  className = '',
  ...props
}: ComponentProps<typeof Link> & ButtonStyleProps) {
  return <Link className={`${buttonClass(variant, full, size)} ${className}`} {...props} />;
}

export function ExternalButtonLink({
  variant = 'secondary',
  full = false,
  size = 'md',
  className = '',
  ...props
}: ComponentProps<'a'> & ButtonStyleProps) {
  return (
    <a
      target="_blank"
      rel="noopener noreferrer"
      className={`${buttonClass(variant, full, size)} ${className}`}
      {...props}
    />
  );
}

/** A text link inside prose or a record row. */
export function InlineLink({ className = '', ...props }: ComponentProps<typeof Link>) {
  return (
    <Link
      className={`rounded-sm font-medium text-accent underline-offset-2 hover:underline ${className}`}
      {...props}
    />
  );
}

/* ---------------------------------------------------------------------------
 * Panels
 * ------------------------------------------------------------------------ */

/** Bare container. Use Panel when the block needs a heading. */
export function Card({
  children,
  className = '',
  as: Tag = 'div',
  tone = 'default',
}: {
  children: ReactNode;
  className?: string;
  as?: 'div' | 'li' | 'section' | 'aside';
  /** `muted` recedes: for supporting or administrative blocks. */
  tone?: 'default' | 'muted';
}) {
  const toneClass =
    tone === 'muted' ? 'border-line bg-sunken' : 'border-line bg-surface shadow-panel';
  return <Tag className={`rounded-panel border ${toneClass} ${className}`}>{children}</Tag>;
}

export function Panel({
  title,
  description,
  actions,
  footer,
  children,
  tone = 'default',
  /** Turn off when the child is a table or list that supplies its own padding. */
  padded = true,
  className = '',
  as,
}: {
  title?: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  footer?: ReactNode;
  children: ReactNode;
  tone?: 'default' | 'muted';
  padded?: boolean;
  className?: string;
  as?: 'div' | 'section' | 'aside';
}) {
  return (
    <Card tone={tone} as={as} className={`overflow-hidden ${className}`}>
      {title ? (
        <div className="flex flex-wrap items-start justify-between gap-3 border-b border-line px-4 py-3 md:px-5">
          <div className="min-w-0">
            <h2 className="text-[0.9375rem] font-semibold tracking-tight text-ink">{title}</h2>
            {description ? (
              <p className="mt-0.5 text-sm text-ink-muted">{description}</p>
            ) : null}
          </div>
          {actions ? <div className="flex shrink-0 items-center gap-2">{actions}</div> : null}
        </div>
      ) : null}

      <div className={padded ? 'px-4 py-4 md:px-5' : ''}>{children}</div>

      {footer ? (
        <div className="border-t border-line bg-sunken px-4 py-3 md:px-5">{footer}</div>
      ) : null}
    </Card>
  );
}

/* ---------------------------------------------------------------------------
 * Page furniture
 * ------------------------------------------------------------------------ */

export type Crumb = { label: string; href?: string };

/**
 * Breadcrumbs on desktop, a single Back link on mobile — the same navigation
 * information at the density each screen can afford.
 */
export function PageHeader({
  title,
  subtitle,
  breadcrumbs,
  backHref,
  actions,
  meta,
}: {
  title: string;
  subtitle?: ReactNode;
  breadcrumbs?: Crumb[];
  backHref?: string;
  actions?: ReactNode;
  /** Compact figures or status shown under the title. */
  meta?: ReactNode;
}) {
  const parent = breadcrumbs?.filter((c) => c.href).at(-1);
  const back = backHref ?? parent?.href;

  return (
    <header className="mb-5 md:mb-6">
      {breadcrumbs?.length ? (
        <nav aria-label="Breadcrumb" className="mb-2 hidden md:block">
          <ol className="flex flex-wrap items-center gap-1.5 text-sm text-ink-muted">
            {breadcrumbs.map((crumb, i) => (
              <li key={`${crumb.label}-${i}`} className="flex items-center gap-1.5">
                {/* The slash is the one thing here nobody has to read, so it
                    keeps the lighter tone the crumbs have given up. */}
                {i > 0 ? (
                  <span aria-hidden className="text-ink-subtle">
                    /
                  </span>
                ) : null}
                {crumb.href ? (
                  <Link href={crumb.href} className="rounded-sm hover:text-ink hover:underline">
                    {crumb.label}
                  </Link>
                ) : (
                  <span className="text-ink-muted">{crumb.label}</span>
                )}
              </li>
            ))}
          </ol>
        </nav>
      ) : null}

      {back ? (
        <Link
          href={back}
          className={`mb-2 inline-flex min-h-11 items-center gap-1 rounded-sm text-sm font-medium text-accent md:min-h-0 ${
            breadcrumbs?.length ? 'md:hidden' : ''
          }`}
        >
          <span aria-hidden>←</span> Back
        </Link>
      ) : null}

      <div className="flex flex-wrap items-start justify-between gap-x-4 gap-y-3">
        <div className="min-w-0 flex-1">
          <h1 className="text-xl font-semibold tracking-tight text-ink md:text-2xl">{title}</h1>
          {subtitle ? <p className="mt-1 text-sm text-ink-muted md:text-[0.9375rem]">{subtitle}</p> : null}
          {meta ? <div className="mt-3">{meta}</div> : null}
        </div>
        {actions ? <div className="flex shrink-0 items-center gap-2">{actions}</div> : null}
      </div>
    </header>
  );
}

/** A row of compact figures. Derived from data already on screen — not a report. */
export function MetaStats({ items }: { items: Array<{ label: string; value: ReactNode }> }) {
  return (
    <dl className="flex flex-wrap items-center gap-x-6 gap-y-2">
      {items.map((item) => (
        <div key={item.label} className="flex items-baseline gap-2">
          <dt className="text-sm text-ink-subtle">{item.label}</dt>
          <dd className="numeric text-sm font-semibold text-ink">{item.value}</dd>
        </div>
      ))}
    </dl>
  );
}

/** Search boxes and similar, above a list. */
export function Toolbar({ children }: { children: ReactNode }) {
  return <div className="mb-4 flex flex-wrap items-center gap-2">{children}</div>;
}

/**
 * Search and filters above a list.
 *
 * Stacks on mobile so each control keeps a full-width touch target, and lays out
 * in a row from the small breakpoint up. The search box is the flexible element;
 * filters keep their natural width so they do not stretch into empty space on a
 * wide screen.
 */
export function FilterBar({ children }: { children: ReactNode }) {
  return (
    <div className="mb-4 flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
      {children}
    </div>
  );
}

/**
 * The search box for a list.
 *
 * type="search" rather than type="text" so mobile keyboards offer a search key
 * and browsers add their own clear affordance; the explicit clear button is for
 * everywhere that does not.
 */
export function SearchInput({
  value,
  onChange,
  placeholder,
  label,
}: {
  value: string;
  onChange: (value: string) => void;
  placeholder: string;
  label: string;
}) {
  return (
    <div className="relative w-full sm:max-w-xs sm:flex-1">
      <input
        type="search"
        value={value}
        onChange={(e) => onChange(e.target.value)}
        placeholder={placeholder}
        aria-label={label}
        className={`${CONTROL} ${value ? 'pr-10' : ''}`}
      />
      {value ? (
        <button
          type="button"
          onClick={() => onChange('')}
          aria-label="Clear search"
          className="absolute inset-y-0 right-0 grid w-10 place-items-center rounded-r-control text-ink-subtle hover:text-ink"
        >
          <span aria-hidden className="text-lg leading-none">
            ×
          </span>
        </button>
      ) : null}
    </div>
  );
}

/**
 * A labelled dropdown filter. The label sits inside the control so the filter
 * reads as a sentence ("Property: all") rather than as an unexplained dropdown,
 * which matters when several sit side by side.
 */
export function FilterSelect({
  label,
  value,
  onChange,
  children,
}: {
  label: string;
  value: string;
  onChange: (value: string) => void;
  children: ReactNode;
}) {
  return (
    <label className="inline-flex min-h-11 max-w-full items-center gap-2 rounded-control border border-line bg-surface px-3 md:min-h-10">
      <span className="whitespace-nowrap text-sm text-ink-muted">{label}</span>
      <select
        value={value}
        onChange={(e) => onChange(e.target.value)}
        className="min-w-0 max-w-[12rem] truncate bg-transparent text-sm font-medium text-ink focus:outline-none focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
      >
        {children}
      </select>
    </label>
  );
}

/** An on/off filter. aria-pressed rather than a checkbox: it is a control, not a field. */
export function ToggleChip({
  active,
  onClick,
  children,
}: {
  active: boolean;
  onClick: () => void;
  children: ReactNode;
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      aria-pressed={active}
      className={`inline-flex min-h-11 items-center whitespace-nowrap rounded-control border px-3 text-sm font-medium transition-colors md:min-h-10 ${
        active
          ? 'border-accent bg-accent-soft text-accent'
          : 'border-line bg-surface text-ink-muted hover:text-ink'
      }`}
    >
      {children}
    </button>
  );
}

/**
 * "12 of 40" beside a filter bar, plus a way back out of an over-narrow filter.
 *
 * Shown whenever a filter is ON — which is not the same question as whether it
 * excluded anything, and the difference is what made this unclearable. It used
 * to render on `shown !== total`, so a filter that happened to hide no rows hid
 * the Clear button along with the count. Harmless when the filter has its own
 * visible control; not harmless now the filters come from the address bar and
 * the controls are conditional. The concrete case: the property list only offers
 * its Type dropdown when the portfolio has more than one type, so a commercial-
 * only portfolio opening ?type=commercial had a live filter with no dropdown, no
 * count, and no way out of it short of editing the URL.
 *
 * `active` is therefore the caller's isFiltered, not a count comparison, and
 * nothing renders without it — an unfiltered list should not carry a Clear
 * button for a filter nobody applied.
 */
export function FilterSummary({
  active,
  shown,
  total,
  noun,
  onReset,
}: {
  active: boolean;
  shown: number;
  total: number;
  noun: string;
  onReset: () => void;
}) {
  if (!active) return null;

  // "0 of 0" and "All 0" are both nonsense, and a filter over an empty list is
  // one link away (?kind=… on a week when nothing is due), so that case says the
  // true thing instead. The Clear button is what matters there anyway.
  const count =
    total === 0
      ? `No ${noun}`
      : shown === total
        ? `All ${total} ${noun}`
        : `${shown} of ${total} ${noun}`;

  return (
    <span className="flex items-center gap-2 text-sm text-ink-muted">
      <span className="numeric">{count}</span>
      {/*
        Same trick as the Back link in PageHeader: 44px of height on a phone,
        natural size once there is a mouse. `Clear` is four characters in a box
        barely 20px tall, sitting in the middle of the mobile filter bar — and it
        is the only way out of a filter narrow enough to hide the tenant you are
        standing in front of. Hardest thing in the bar to hit, and the one you
        need most when the list is wrong. The negative margin cancels the
        padding, so the word itself does not move.
      */}
      <button
        type="button"
        onClick={onReset}
        className="-mx-2 inline-flex min-h-11 items-center rounded-sm px-2 font-medium text-accent underline-offset-2 hover:underline md:min-h-0"
      >
        Clear
      </button>
    </span>
  );
}

/**
 * "This list is not all of it."
 *
 * Shown when a list came back at exactly the limit it asked for, which means
 * there is almost certainly more. Deliberately not a silent thing: a partial
 * list that looks complete is how somebody stops being chased for rent.
 */
export function TruncationNote({ noun, limit }: { noun: string; limit: number }) {
  return (
    <p className="mb-4 rounded-control border border-line bg-surface-muted px-3 py-2.5 text-sm text-ink-muted">
      Showing the first <span className="numeric">{limit.toLocaleString('en-IN')}</span> {noun}.
      There are more than this — narrow the search to find what you are looking for.
    </p>
  );
}

/* ---------------------------------------------------------------------------
 * Forms
 * ------------------------------------------------------------------------ */

/**
 * A label, a control, and an optional hint under it.
 *
 * The hint is a sibling of the <label>, never inside it, and reaches the control
 * through aria-describedby instead. Inside, it became part of the accessible
 * name: the implicit label swallows everything it wraps, so "Price per
 * electricity unit" was announced as "Price per electricity unit Optional. Set
 * this if the unit has its own meter and electricity is charged on top of rent.
 * You can change it later." A screen-reader user got a paragraph read at them
 * every time focus landed, and a name that no longer matched what is printed on
 * screen — which is also what voice control types at to reach a field.
 *
 * `htmlFor` is for the login form, whose two inputs carry their own ids.
 * Everywhere else the <label> wraps the control, so no call site has to invent
 * one; useId supplies the hint's id and nothing else.
 */
export function Field({
  label,
  hint,
  required,
  htmlFor,
  children,
  className = '',
}: {
  label: string;
  hint?: string;
  required?: boolean;
  htmlFor?: string;
  children: ReactNode;
  className?: string;
}) {
  const hintId = `${useId()}-hint`;

  // aria-describedby has to sit on the control itself, and the control is
  // whatever was passed in — so it is cloned rather than asked for by id, which
  // would mean touching all ninety-odd call sites. The one thing this cannot do
  // is reach through a wrapper component with a closed prop type: give a Field a
  // hint and a child like PaidBySelect, which takes only what it declares, and
  // the description is dropped on the floor. The hint is still readable and no
  // longer poisons the label — but if you write such a wrapper, spread the rest
  // of its props onto the control.
  const control =
    hint && isValidElement<{ 'aria-describedby'?: string }>(children)
      ? cloneElement(children, { 'aria-describedby': hintId })
      : children;

  const labelText = (
    <>
      {label}
      {required ? <span className="text-critical"> *</span> : null}
    </>
  );

  return (
    <div className={`block ${className}`}>
      {htmlFor ? (
        <>
          <label htmlFor={htmlFor} className="mb-1.5 block text-sm font-medium text-ink">
            {labelText}
          </label>
          {control}
        </>
      ) : (
        <label className="block">
          <span className="mb-1.5 block text-sm font-medium text-ink">{labelText}</span>
          {control}
        </label>
      )}
      {hint ? (
        <span id={hintId} className="mt-1.5 block text-sm text-ink-muted">
          {hint}
        </span>
      ) : null}
    </div>
  );
}

/** Groups related fields under a caption. Two columns from tablet up. */
export function Fieldset({
  legend,
  description,
  columns = 1,
  children,
}: {
  legend?: string;
  description?: string;
  columns?: 1 | 2;
  children: ReactNode;
}) {
  return (
    <fieldset className="min-w-0">
      {legend ? (
        <legend className="mb-1 text-sm font-semibold text-ink">{legend}</legend>
      ) : null}
      {description ? <p className="mb-3 text-sm text-ink-muted">{description}</p> : null}
      <div className={columns === 2 ? 'grid gap-4 md:grid-cols-2' : 'grid gap-4'}>{children}</div>
    </fieldset>
  );
}

/** Submit row: full-width stacked on mobile, right-aligned inline on desktop. */
export function FormActions({ children }: { children: ReactNode }) {
  return (
    <div className="flex flex-col gap-2 border-t border-line pt-4 md:flex-row md:items-center md:justify-end">
      {children}
    </div>
  );
}

/**
 * The look of a field, minus its width.
 *
 * No font-size utility here, and none is wanted: globals.css floors controls at
 * 16px below the tablet breakpoint so mobile Safari does not zoom the page the
 * instant a field takes focus, and that rule is written outside any cascade
 * layer, which puts it above every Tailwind utility. A `text-sm` on a control is
 * therefore not merely wrong, it does nothing at all — so if you find yourself
 * adding one to shrink a field, that is not the lever. Placeholders are
 * ink-muted for the same reason table headings are: see the note by the tokens
 * in globals.css.
 */
const CONTROL_BASE =
  'min-h-11 rounded-control border border-line-strong bg-surface px-3 py-2 text-ink ' +
  'placeholder:text-ink-muted transition-colors hover:border-ink-subtle ' +
  'focus:border-accent focus:outline-none focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent ' +
  'disabled:bg-sunken disabled:text-ink-muted md:min-h-10 ' +
  'aria-[invalid=true]:border-critical';

/**
 * For the odd control that cannot be a TextInput/Select/Textarea — a native date
 * or month picker sitting inline beside a button, which has to keep its own
 * width rather than fill the row. Reach for this rather than hand-rolling a
 * border and a padding: the two that were hand-rolled had drifted to a different
 * border tone, a different padding and a bespoke focus ring, none of which
 * anybody had decided.
 */
export function controlClass(full = true) {
  return full ? `block w-full ${CONTROL_BASE}` : CONTROL_BASE;
}

const CONTROL = controlClass();

export function TextInput({ className = '', ...props }: ComponentProps<'input'>) {
  return <input className={`${CONTROL} ${className}`} {...props} />;
}

export function Select({ className = '', ...props }: ComponentProps<'select'>) {
  return <select className={`${CONTROL} pr-9 ${className}`} {...props} />;
}

export function Textarea({ className = '', ...props }: ComponentProps<'textarea'>) {
  return <textarea className={`${CONTROL} min-h-20 py-2.5 ${className}`} {...props} />;
}

export function Checkbox({ className = '', ...props }: ComponentProps<'input'>) {
  return (
    <input
      type="checkbox"
      className={`size-[1.125rem] shrink-0 rounded-[0.25rem] border-line-strong text-accent accent-[var(--color-accent)] ${className}`}
      {...props}
    />
  );
}

/**
 * A radio with its label and explanation, as one target.
 *
 * The whole row is the label element, so the hint is clickable too — these
 * options are chosen once and the difference between them lives in the hint,
 * not in the two-word title, so a person reading the explanation should not
 * have to travel back to a 18px circle to act on it.
 */
export function Radio({
  label,
  hint,
  className = '',
  ...props
}: ComponentProps<'input'> & { label: string; hint?: string }) {
  return (
    <label
      className={`flex cursor-pointer gap-3 rounded-control border border-line p-3 transition-colors hover:bg-sunken has-[:checked]:border-accent has-[:checked]:bg-accent-soft ${className}`}
    >
      <input
        type="radio"
        className="mt-0.5 size-[1.125rem] shrink-0 border-line-strong text-accent accent-[var(--color-accent)]"
        {...props}
      />
      <span className="min-w-0">
        <span className="block text-sm font-medium text-ink">{label}</span>
        {hint ? <span className="mt-0.5 block text-sm text-ink-muted">{hint}</span> : null}
      </span>
    </label>
  );
}

/* ---------------------------------------------------------------------------
 * Status
 * ------------------------------------------------------------------------ */

/**
 * Tones are meanings, not colours: `paid`, `overdue`, `partial`, `neutral`,
 * `info`. Call sites pick the meaning and the palette follows.
 */
type BadgeTone = 'paid' | 'overdue' | 'partial' | 'neutral' | 'info';

const BADGE_TONES: Record<BadgeTone, string> = {
  paid: 'border-positive-line bg-positive-soft text-positive',
  overdue: 'border-critical-line bg-critical-soft text-critical',
  partial: 'border-warning-line bg-warning-soft text-warning',
  neutral: 'border-line-strong bg-sunken text-ink-muted',
  info: 'border-accent-line bg-accent-soft text-accent',
};

export function Badge({
  tone = 'neutral',
  children,
  className = '',
}: {
  tone?: BadgeTone;
  children: ReactNode;
  className?: string;
}) {
  return (
    <span
      className={`inline-flex items-center whitespace-nowrap rounded-control border px-2 py-0.5 text-xs font-semibold ${BADGE_TONES[tone]} ${className}`}
    >
      {children}
    </span>
  );
}

/**
 * A headline figure. `tone` colours the number so an amount owed reads as a
 * problem and a cleared balance reads as settled.
 */
export function StatBlock({
  label,
  value,
  tone = 'neutral',
  hint,
  size = 'lg',
}: {
  label: string;
  value: ReactNode;
  tone?: 'neutral' | 'overdue' | 'paid';
  hint?: ReactNode;
  size?: 'lg' | 'md';
}) {
  const valueTone =
    tone === 'overdue' ? 'text-critical' : tone === 'paid' ? 'text-positive' : 'text-ink';
  return (
    <div>
      <p className="text-sm text-ink-muted">{label}</p>
      <p
        className={`numeric mt-1 font-semibold tracking-tight ${valueTone} ${
          size === 'lg' ? 'text-3xl md:text-4xl' : 'text-xl md:text-2xl'
        }`}
      >
        {value}
      </p>
      {hint ? <div className="mt-1.5 text-sm text-ink-muted">{hint}</div> : null}
    </div>
  );
}

/* ---------------------------------------------------------------------------
 * Records
 * ------------------------------------------------------------------------ */

/** Label/value pairs. Two columns from tablet up when there are enough rows. */
export function DetailList({
  items,
  columns = 1,
}: {
  items: Array<{ label: string; value: ReactNode }>;
  columns?: 1 | 2;
}) {
  return (
    <dl
      className={
        columns === 2
          ? 'grid gap-x-8 sm:grid-cols-2'
          : 'divide-y divide-line'
      }
    >
      {items.map((item) => (
        <div
          key={item.label}
          className={
            columns === 2
              ? 'border-b border-line py-2.5 last:border-0 sm:[&:nth-last-child(2)]:border-0'
              : 'flex items-start justify-between gap-4 py-2.5'
          }
        >
          <dt className="text-sm text-ink-muted">{item.label}</dt>
          <dd
            className={`text-sm font-medium text-ink ${columns === 2 ? 'mt-0.5' : 'text-right'}`}
          >
            {item.value}
          </dd>
        </div>
      ))}
    </dl>
  );
}

/**
 * Table primitives. Used only where the data has enough real columns to earn a
 * table; elsewhere a card grid is the honest layout. Always paired with a
 * card list at mobile width rather than a horizontally scrolling table.
 */
export function Table({ children, className = '' }: { children: ReactNode; className?: string }) {
  return (
    <table className={`w-full border-collapse text-left ${className}`}>{children}</table>
  );
}

export function Th({
  children,
  align = 'left',
  className = '',
  scope = 'col',
}: {
  children?: ReactNode;
  align?: 'left' | 'right';
  className?: string;
  scope?: 'col' | 'row';
}) {
  return (
    <th
      scope={scope}
      className={`border-b border-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wide text-ink-muted md:px-5 ${
        align === 'right' ? 'text-right' : ''
      } ${className}`}
    >
      {children}
    </th>
  );
}

export function Td({
  children,
  align = 'left',
  className = '',
  colSpan,
}: {
  children?: ReactNode;
  align?: 'left' | 'right';
  className?: string;
  colSpan?: number;
}) {
  return (
    <td
      colSpan={colSpan}
      className={`border-b border-line px-4 py-3 align-middle md:px-5 ${
        align === 'right' ? 'text-right' : ''
      } ${className}`}
    >
      {children}
    </td>
  );
}

export function Tr({
  children,
  className = '',
  interactive = false,
}: {
  children: ReactNode;
  className?: string;
  interactive?: boolean;
}) {
  return (
    <tr className={`${interactive ? 'transition-colors hover:bg-sunken' : ''} ${className}`}>
      {children}
    </tr>
  );
}

/* ---------------------------------------------------------------------------
 * States
 * ------------------------------------------------------------------------ */

export function EmptyState({
  title,
  children,
  action,
}: {
  title: string;
  children?: ReactNode;
  action?: ReactNode;
}) {
  return (
    <div className="rounded-panel border border-dashed border-line-strong bg-surface px-6 py-10 text-center">
      <p className="font-semibold text-ink">{title}</p>
      {children ? (
        <div className="mx-auto mt-1.5 max-w-md text-sm text-ink-muted">{children}</div>
      ) : null}
      {action ? <div className="mt-4 flex justify-center">{action}</div> : null}
    </div>
  );
}

/** Inline message, for a failure attached to a specific form or panel. */
export function ErrorNote({ children }: { children: ReactNode }) {
  return (
    <p
      role="alert"
      className="rounded-control border border-critical-line bg-critical-soft px-3 py-2.5 text-sm font-medium text-critical"
    >
      {children}
    </p>
  );
}

/** Whole-panel failure, with a way out. */
export function ErrorState({
  title = 'Something went wrong',
  children,
  action,
}: {
  title?: string;
  children?: ReactNode;
  action?: ReactNode;
}) {
  return (
    <div
      role="alert"
      className="rounded-panel border border-critical-line bg-critical-soft px-5 py-6 text-center"
    >
      <p className="font-semibold text-critical">{title}</p>
      {children ? (
        <div className="mx-auto mt-1.5 max-w-md text-sm text-critical">{children}</div>
      ) : null}
      {action ? <div className="mt-4 flex justify-center">{action}</div> : null}
    </div>
  );
}

/**
 * The good outcome, announced.
 *
 * role="status" because these appear after the button that caused them has
 * unmounted, which drops focus to <body>: without a live region a screen-reader
 * user gets silence and no focused element, and cannot tell a saved payment from
 * a form that did nothing. "status" rather than "alert" so it waits its turn
 * instead of cutting across whatever is being read — good news can queue.
 */
export function SuccessNote({ children }: { children: ReactNode }) {
  return (
    <p
      role="status"
      className="rounded-control border border-positive-line bg-positive-soft px-3 py-2.5 text-sm font-medium text-positive"
    >
      {children}
    </p>
  );
}

/**
 * The thing you need to know before you act again. Same live region as
 * SuccessNote, and for a sharper reason: one of these reads "The payment is
 * recorded… Do not enter the payment again", and unannounced it is an
 * instruction given to somebody who cannot see it, about to do the thing it
 * warns against.
 */
export function InfoNote({ children }: { children: ReactNode }) {
  return (
    <p
      role="status"
      className="rounded-control border border-warning-line bg-warning-soft px-3 py-2.5 text-sm text-warning"
    >
      {children}
    </p>
  );
}

/**
 * Spinner. Kept for short in-place waits (expanding a row, re-reading one
 * figure); full pages use skeletons instead so nothing shifts on arrival.
 */
export function Loading({ label = 'Loading…' }: { label?: string }) {
  return (
    <div role="status" className="flex items-center justify-center gap-3 p-6 text-ink-muted">
      <span
        aria-hidden
        className="size-4 animate-spin rounded-full border-2 border-line-strong border-t-accent"
      />
      <span className="text-sm">{label}</span>
    </div>
  );
}

/* ---------------------------------------------------------------------------
 * Mobile action bar
 * ------------------------------------------------------------------------ */

/**
 * Pins the one or two actions that matter to the bottom of a mobile screen,
 * directly above the navigation, so a manager on a doorstep does not have to
 * scroll back up to message or record a payment. Hidden from tablet up, where the
 * actions are already visible in the layout.
 */
export function StickyActions({ children }: { children: ReactNode }) {
  return (
    <>
      <div
        className="fixed inset-x-0 z-20 border-t border-line bg-surface/95 px-4 py-3 backdrop-blur md:hidden"
        style={{ bottom: 'calc(var(--app-bottom-nav) + env(safe-area-inset-bottom, 0px))' }}
      >
        <div className="flex gap-2">{children}</div>
      </div>
      {/* Spacer so the bar never covers the end of the page. */}
      <div aria-hidden className="h-16 md:hidden" />
    </>
  );
}
