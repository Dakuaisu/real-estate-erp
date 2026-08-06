'use client';

import { useRouter, useSearchParams } from 'next/navigation';
import { Suspense, useState } from 'react';
import { SkeletonForm } from '@/components/skeletons';
import { Button, Card, ErrorNote, Field, TextInput } from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { safeNextPath } from '@/lib/nav';
import { createClient } from '@/lib/supabase/client';

/**
 * One way in, for everybody: email and password.
 *
 * All three roles — owner/admin, accountant and property manager — sign in the
 * same way. See ASSUMPTIONS.md 6.9: this is a deliberate departure from build
 * spec Section 9, which had property managers on phone + OTP.
 *
 * Centred and narrow at every width. A sign-in form has no use for 1400px.
 *
 * The form itself sits behind a Suspense boundary because it reads ?next=, and a
 * page that reads search params cannot be prerendered without one. Everything
 * around it — the heading, the note at the bottom — is static and paints first,
 * which is also the right thing on a cold 4G load.
 */
export default function LoginPage() {
  return (
    <div className="flex min-h-dvh items-center justify-center px-4 py-10">
      <div className="w-full max-w-sm">
        <div className="mb-6">
          <h1 className="text-2xl font-semibold tracking-tight text-ink">Rent Collections</h1>
          <p className="mt-1 text-[0.9375rem] text-ink-muted">
            Sign in to see who to follow up with today.
          </p>
        </div>

        <Suspense fallback={<SkeletonForm fields={2} label="Loading sign in" />}>
          <SignInForm />
        </Suspense>

        <p className="mt-5 text-center text-sm text-ink-subtle">
          Forgotten your password, or need an account? Ask the office to set it for you.
        </p>
      </div>
    </div>
  );
}

function SignInForm() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /*
   * Where the middleware said this person was trying to go before it stopped
   * them. Resolved here rather than on submit so that an unusable value is
   * already a plain '/' by the time anybody presses the button.
   *
   * safeNextPath refuses anything that would leave this site — see the note on
   * it, and src/lib/nav.test.ts. It has to: this is a value that arrives in the
   * address bar, on the one screen in the app where somebody types a password.
   */
  const next = safeNextPath(searchParams.get('next')) ?? '/';

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);
    setBusy(true);

    const { error: signInError } = await createClient().auth.signInWithPassword({
      email: email.trim(),
      password,
    });
    setBusy(false);

    if (signInError) {
      setError(
        // Supabase deliberately does not say which of the two was wrong.
        signInError.message === 'Invalid login credentials'
          ? 'That email and password do not match. Please check both and try again.'
          : // Everything else was going to the screen verbatim, so a dropped
            // mobile signal — much the likelier failure here than a bad password
            // — read "Failed to fetch", which tells the user nothing and reads
            // like their account is broken. friendlyDbError names that exact
            // string; anything it does not recognise becomes a generic sentence
            // and a reference, the same trade the rest of the app makes.
            friendlyDbError(signInError.message),
      );
      return;
    }

    router.replace(next);
  }

  return (
    <Card className="p-5 md:p-6">
      <form onSubmit={submit} className="space-y-5">
        <Field label="Email" required htmlFor="email">
          <TextInput
            id="email"
            type="email"
            inputMode="email"
            autoComplete="email"
            autoFocus
            autoCapitalize="none"
            spellCheck={false}
            value={email}
            onChange={(e) => setEmail(e.target.value)}
            aria-invalid={error ? true : undefined}
            required
          />
        </Field>

        <Field label="Password" required htmlFor="password">
          <TextInput
            id="password"
            type="password"
            autoComplete="current-password"
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            aria-invalid={error ? true : undefined}
            required
          />
        </Field>

        {error ? <ErrorNote>{error}</ErrorNote> : null}

        <Button type="submit" full disabled={busy}>
          {busy ? 'Signing in…' : 'Sign in'}
        </Button>
      </form>
    </Card>
  );
}
