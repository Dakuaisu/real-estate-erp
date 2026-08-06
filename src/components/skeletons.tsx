import { Card, Panel } from '@/components/ui';

/**
 * Loading placeholders shaped like the content that replaces them.
 *
 * A spinner tells you to wait; a skeleton tells you what is coming and stops the
 * page jumping when it arrives. Used for the first paint of a screen — short
 * in-place waits still use <Loading />.
 */

export function Skeleton({ className = '' }: { className?: string }) {
  return <span aria-hidden className={`skeleton block rounded-[0.25rem] ${className}`} />;
}

/** Announces the wait once, for screen readers, without narrating each bar. */
function Waiting({ label }: { label: string }) {
  return (
    <span role="status" className="sr-only">
      {label}
    </span>
  );
}

/** Card list placeholder — the mobile shape of every list in the app. */
export function SkeletonCards({ rows = 3, label = 'Loading' }: { rows?: number; label?: string }) {
  return (
    <div className="space-y-3">
      <Waiting label={label} />
      {Array.from({ length: rows }).map((_, i) => (
        <Card key={i} className="p-4">
          <div className="flex items-start justify-between gap-4">
            <div className="min-w-0 flex-1 space-y-2">
              <Skeleton className="h-4 w-2/5" />
              <Skeleton className="h-3 w-3/5" />
            </div>
            <Skeleton className="h-6 w-24" />
          </div>
        </Card>
      ))}
    </div>
  );
}

/** Table placeholder for desktop record lists. */
export function SkeletonTable({
  rows = 5,
  columns = 4,
  label = 'Loading',
}: {
  rows?: number;
  columns?: number;
  label?: string;
}) {
  return (
    <Card className="overflow-hidden">
      <Waiting label={label} />
      <div className="border-b border-line px-5 py-3">
        <Skeleton className="h-3 w-32" />
      </div>
      {Array.from({ length: rows }).map((_, r) => (
        <div
          key={r}
          className="grid items-center gap-4 border-b border-line px-5 py-4 last:border-0"
          style={{ gridTemplateColumns: `repeat(${columns}, minmax(0, 1fr))` }}
        >
          {Array.from({ length: columns }).map((_, c) => (
            <Skeleton key={c} className={`h-4 ${c === 0 ? 'w-4/5' : 'w-3/5'}`} />
          ))}
        </div>
      ))}
    </Card>
  );
}

/**
 * List placeholder that matches the app's responsive pattern: cards below the
 * tablet breakpoint, a table above it.
 */
export function SkeletonList({
  rows = 5,
  columns = 4,
  label = 'Loading',
}: {
  rows?: number;
  columns?: number;
  label?: string;
}) {
  return (
    <>
      <div className="lg:hidden">
        <SkeletonCards rows={Math.min(rows, 3)} label={label} />
      </div>
      <div className="hidden lg:block">
        <SkeletonTable rows={rows} columns={columns} label={label} />
      </div>
    </>
  );
}

/** Detail-page placeholder: headline figure, body, side panel. */
export function SkeletonDetail({ label = 'Loading' }: { label?: string }) {
  return (
    <div className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_22.5rem]">
      <Waiting label={label} />
      <div className="space-y-5">
        <Card className="p-5">
          <Skeleton className="h-3 w-24" />
          <Skeleton className="mt-3 h-9 w-48" />
          <div className="mt-5 flex gap-2">
            <Skeleton className="h-11 w-40" />
            <Skeleton className="h-11 w-32" />
          </div>
        </Card>
        <Panel title={<Skeleton className="h-4 w-40" />} padded={false}>
          {Array.from({ length: 3 }).map((_, i) => (
            <div key={i} className="flex justify-between border-b border-line px-5 py-4 last:border-0">
              <Skeleton className="h-4 w-40" />
              <Skeleton className="h-4 w-20" />
            </div>
          ))}
        </Panel>
      </div>
      <div className="space-y-5">
        <Card className="space-y-3 p-5">
          <Skeleton className="h-4 w-28" />
          {Array.from({ length: 4 }).map((_, i) => (
            <div key={i} className="flex justify-between gap-4">
              <Skeleton className="h-3 w-24" />
              <Skeleton className="h-3 w-20" />
            </div>
          ))}
        </Card>
      </div>
    </div>
  );
}

/** Form placeholder. */
export function SkeletonForm({ fields = 4, label = 'Loading' }: { fields?: number; label?: string }) {
  return (
    <Card className="p-5 md:p-6">
      <Waiting label={label} />
      <div className="space-y-5">
        {Array.from({ length: fields }).map((_, i) => (
          <div key={i} className="space-y-2">
            <Skeleton className="h-3 w-28" />
            <Skeleton className="h-11 w-full" />
          </div>
        ))}
        <Skeleton className="h-11 w-40" />
      </div>
    </Card>
  );
}
