#!/usr/bin/env node
/**
 * Creates the demo staff accounts for local development, and gives the two
 * property managers their property assignments.
 *
 *   node --env-file=.env.local scripts/seed-local-users.mjs
 *   npm run seed:local
 *
 * Run it after `supabase start` (which applies the migrations and
 * supabase/seed.sql). Safe to re-run — existing accounts are reused.
 *
 * Why this is a script and not part of seed.sql: auth.users has internal columns
 * that change between GoTrue versions, and hand-writing rows into it is how local
 * seeds quietly break on upgrade. Going through the Auth admin API — the same path
 * the Staff screen uses — keeps this working. The profile rows and assignments are
 * plain table writes.
 *
 * LOCAL ONLY. These accounts have a published password, so the script refuses to
 * run against anything that is not localhost.
 *
 * All four sign in with email and password — see ASSUMPTIONS.md 6.9.
 */

import { createClient } from '@supabase/supabase-js';

const DEMO_PASSWORD = 'localdev123';

const STAFF = [
  {
    role: 'owner_admin',
    name: 'Priya Deshpande',
    email: 'owner@demo.local',
    phone: null,
    properties: [],
  },
  {
    role: 'accountant',
    name: 'Sanjay Rao',
    email: 'accounts@demo.local',
    phone: null,
    properties: [],
  },
  /*
   * The two managers are split by kind of building rather than by geography,
   * because that is the split that makes RLS visible in ten seconds: sign in as
   * Nikhil and every office and godown disappears.
   *
   * Four properties — Thane, Vashi, Kalyan, Kandivali, Andheri MIDC — are
   * assigned to NEITHER of them on purpose. A manager who can see everything
   * except one building proves less than a manager who can see five of fifteen.
   */
  {
    role: 'property_manager',
    name: 'Nikhil Joshi',
    email: 'nikhil@demo.local',
    // Contact only — never used to sign in.
    phone: '+919000000001',
    // The residential side: Andheri Residency, Powai, Chembur, Borivali, Malad
    properties: [
      '10000000-0000-4000-8000-000000000001',
      '10000000-0000-4000-8000-000000000004',
      '10000000-0000-4000-8000-000000000005',
      '10000000-0000-4000-8000-000000000006',
      '10000000-0000-4000-8000-000000000008',
    ],
  },
  {
    role: 'property_manager',
    name: 'Farah Khan',
    email: 'farah@demo.local',
    phone: '+919000000002',
    // The commercial and industrial side: BKC, Bhiwandi, Lower Parel,
    // Ghatkopar, Taloja
    properties: [
      '10000000-0000-4000-8000-000000000002',
      '10000000-0000-4000-8000-000000000003',
      '10000000-0000-4000-8000-000000000009',
      '10000000-0000-4000-8000-000000000011',
      '10000000-0000-4000-8000-000000000013',
    ],
  },
];

function requireEnv(name) {
  const value = process.env[name];
  if (!value) {
    console.error(`Missing ${name}. Copy .env.example to .env.local, paste the keys`);
    console.error('printed by `supabase start`, and run with --env-file=.env.local.');
    process.exit(1);
  }
  return value;
}

const url = requireEnv('NEXT_PUBLIC_SUPABASE_URL');
const secretKey = requireEnv('SUPABASE_SECRET_KEY');

const isLocal = /^https?:\/\/(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/i.test(url.replace(/\/$/, ''));
if (!isLocal && !process.argv.includes('--i-know-this-is-not-local')) {
  console.error(`Refusing to run: ${url} is not localhost.`);
  console.error('These are demo accounts with a published password. Create real staff');
  console.error('accounts from the Staff screen in the app instead.');
  process.exit(1);
}

const supabase = createClient(url, secretKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});

/** Finds the auth user by email, creating it if absent. */
async function ensureAuthUser(person) {
  const { data: existing, error: listError } = await supabase.auth.admin.listUsers({
    page: 1,
    perPage: 200,
  });
  if (listError) throw new Error(`Could not list users: ${listError.message}`);

  const match = existing.users.find((user) => user.email === person.email);
  if (match) return { id: match.id, created: false };

  const { data, error } = await supabase.auth.admin.createUser({
    email: person.email,
    password: DEMO_PASSWORD,
    email_confirm: true,
  });
  if (error || !data.user) throw new Error(`Could not create ${person.name}: ${error?.message}`);
  return { id: data.user.id, created: true };
}

let failed = false;

for (const person of STAFF) {
  try {
    const { id, created } = await ensureAuthUser(person);

    const { error: profileError } = await supabase.from('profiles').upsert(
      {
        id,
        role: person.role,
        name: person.name,
        email: person.email,
        phone: person.phone,
      },
      { onConflict: 'id' },
    );
    if (profileError) throw new Error(profileError.message);

    if (person.properties.length > 0) {
      const { error: clearError } = await supabase
        .from('property_assignments')
        .delete()
        .eq('user_id', id);
      if (clearError) throw new Error(clearError.message);

      const { error: assignError } = await supabase
        .from('property_assignments')
        .insert(person.properties.map((property_id) => ({ user_id: id, property_id })));
      if (assignError) throw new Error(assignError.message);
    }

    console.log(
      `${created ? 'created' : 'updated'}  ${person.name.padEnd(18)} ${person.role.padEnd(17)} ${person.email}`,
    );
  } catch (cause) {
    failed = true;
    console.error(`FAILED   ${person.name}: ${cause?.message ?? cause}`);
  }
}

if (failed) {
  console.error('\nSome accounts could not be set up. Is `supabase start` running, and');
  console.error('did the migrations and seed.sql apply cleanly?');
  process.exitCode = 1;
} else {
  console.log(`\nSign in at http://localhost:3000 — password for all four is ${DEMO_PASSWORD}`);
  console.log(`  owner@demo.local       owner / admin`);
  console.log(`  accounts@demo.local    accountant, read-only`);
  console.log(`  nikhil@demo.local      manager, Andheri Residency, Powai, Chembur, Borivali, Malad`);
  console.log(`  farah@demo.local       manager, BKC, Bhiwandi, Lower Parel, Ghatkopar, Taloja`);
}
