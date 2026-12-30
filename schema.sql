-- SiteForge / PitchForge AI — Supabase (Postgres) schema
-- ============================================================================
-- Tables: leads, websites (the generated-site "projects"), pitch_events, orders
--
-- How to run:
--   Supabase Dashboard → SQL Editor → paste this file → Run.
--   Or with the Supabase CLI as a migration:
--     supabase migration new siteforge_init   (paste this in, then `supabase db push`)
--
-- RLS model (read this before changing anything):
--   * Row Level Security is ENABLED on every table. With RLS on and no policy,
--     the anon/authenticated roles can read/write nothing — policies below
--     grant each signed-in user access to ONLY their own rows
--     (owner_id = auth.uid()).
--   * The browser only ever uses the anon key + the user's session JWT, so
--     RLS is the security boundary for all client-side queries.
--   * The service-role key BYPASSES RLS. It must only ever be used in
--     server-side code (Next.js Route Handlers / webhooks) — never shipped
--     to the browser, never in a NEXT_PUBLIC_* variable.
--   * There are deliberately NO anon policies. Public demo previews are
--     served by a server route (e.g. /p/[slug]) that looks the site up with
--     the service role and returns it only if status = 'published' (or a
--     valid preview token was presented). That keeps leads, pitch history
--     and orders unreachable from the public internet.
--   * Payment webhooks (Stripe / Razorpay) also write via the service role
--     after signature verification; clients can read their own orders but
--     cannot create or mutate them (see orders policies).
-- ============================================================================

create extension if not exists "pgcrypto";  -- gen_random_uuid()

-- ----------------------------------------------------------------------------
-- Enums
-- ----------------------------------------------------------------------------

do $$ begin
  create type lead_status as enum (
    'new',           -- discovered / imported, not contacted
    'qualified',     -- checked: real business, reachable, worth pitching
    'demo_built',    -- a demo website exists for this lead
    'pitched',       -- pitch sent (after owner approval)
    'replied',       -- business replied
    'negotiating',   -- price / scope discussion
    'won',           -- paid / signed
    'lost',          -- declined or went cold
    'do_not_contact'
  );
exception when duplicate_object then null; end $$;

do $$ begin
  create type website_status as enum (
    'draft',       -- generated, not yet shown to anyone
    'preview',     -- owner is reviewing / refining
    'approved',    -- owner approved it for pitching
    'published',   -- live at its public URL / custom domain
    'archived'
  );
exception when duplicate_object then null; end $$;

do $$ begin
  create type pitch_channel as enum (
    'whatsapp', 'email', 'phone_call', 'instagram', 'in_person', 'other'
  );
exception when duplicate_object then null; end $$;

do $$ begin
  create type pitch_event_type as enum (
    'draft_created',    -- pitch message drafted (not sent)
    'preview_shown',    -- demo shown to the owner for approval
    'approved',         -- owner approved sending
    'sent',
    'delivered',
    'read',
    'replied',
    'demo_requested',   -- business asked to see the demo link
    'call_booked',
    'price_quoted',
    'accepted',
    'rejected',
    'follow_up_sent',
    'note'
  );
exception when duplicate_object then null; end $$;

do $$ begin
  create type payment_provider as enum ('stripe', 'razorpay', 'manual');
exception when duplicate_object then null; end $$;

do $$ begin
  create type order_status as enum (
    'pending',    -- checkout created, not paid yet
    'paid',       -- one-time payment captured
    'active',     -- subscription active
    'past_due',   -- subscription payment failed, retrying
    'failed',
    'cancelled',
    'refunded'
  );
exception when duplicate_object then null; end $$;

-- ----------------------------------------------------------------------------
-- Shared updated_at trigger
-- ----------------------------------------------------------------------------

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- leads — local businesses that could buy a website
-- ----------------------------------------------------------------------------

create table if not exists public.leads (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null references auth.users (id) on delete cascade,

  business_name    text not null,
  category         text,                       -- e.g. 'gym', 'cafe', 'salon', 'clinic'
  city             text,
  address          text,
  phone            text,
  whatsapp         text,                       -- E.164 preferred, e.g. +91XXXXXXXXXX
  email            text,
  existing_website text,                       -- null = no website (best prospect)

  -- Discovery provenance (Google Places import, manual entry, CSV, ...)
  source           text not null default 'manual',
  google_place_id  text,
  google_rating    numeric(2, 1) check (google_rating between 0 and 5),
  google_reviews   integer check (google_reviews >= 0),

  status           lead_status not null default 'new',
  score            integer check (score between 0 and 100),  -- fit/priority score
  notes            text,
  metadata         jsonb not null default '{}'::jsonb,      -- raw Places payload, hours, photos, ...

  last_contacted_at timestamptz,
  next_follow_up_at timestamptz,

  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

-- Same business imported twice by the same owner = one lead.
create unique index if not exists leads_owner_place_uidx
  on public.leads (owner_id, google_place_id)
  where google_place_id is not null;

create index if not exists leads_owner_status_idx
  on public.leads (owner_id, status);
create index if not exists leads_owner_city_category_idx
  on public.leads (owner_id, city, category);
create index if not exists leads_follow_up_idx
  on public.leads (owner_id, next_follow_up_at)
  where next_follow_up_at is not null;

drop trigger if exists leads_set_updated_at on public.leads;
create trigger leads_set_updated_at
  before update on public.leads
  for each row execute function public.set_updated_at();

-- ----------------------------------------------------------------------------
-- websites — generated demo / delivered sites (the "projects")
-- One lead can have several website versions; `version` increments on refine.
-- Content is stored as structured JSON (sections/copy/theme), NOT raw HTML,
-- so the Next.js renderer controls markup and a refine is a JSON patch.
-- ----------------------------------------------------------------------------

create table if not exists public.websites (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null references auth.users (id) on delete cascade,
  lead_id          uuid references public.leads (id) on delete set null,

  slug             text not null unique,       -- public path: /p/<slug>
  title            text not null,
  business_name    text,                       -- snapshot at generation time
  template         text,                       -- e.g. 'gym-bold', 'cafe-minimal'
  theme            jsonb not null default '{}'::jsonb,   -- colours, fonts, radius, ...
  content          jsonb not null default '{}'::jsonb,   -- hero, services, pricing, gallery, contact, ...

  status           website_status not null default 'draft',
  version          integer not null default 1 check (version >= 1),

  -- Generation provenance / cost tracking
  model            text,                       -- e.g. the Gemini model id used
  prompt_version   text,
  generation_meta  jsonb not null default '{}'::jsonb,   -- tokens, latency, refine history summary

  -- Publishing
  public_url       text,
  custom_domain    text unique,
  published_at     timestamptz,

  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),

  constraint websites_slug_format
    check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$')
);

create index if not exists websites_owner_status_idx
  on public.websites (owner_id, status);
create index if not exists websites_lead_idx
  on public.websites (lead_id);

drop trigger if exists websites_set_updated_at on public.websites;
create trigger websites_set_updated_at
  before update on public.websites
  for each row execute function public.set_updated_at();

-- ----------------------------------------------------------------------------
-- pitch_events — append-only log of every outreach step for a lead.
-- This is the audit trail behind the approval gate: a 'sent' event should
-- always be preceded by 'preview_shown' + 'approved' for that website.
-- ----------------------------------------------------------------------------

create table if not exists public.pitch_events (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null references auth.users (id) on delete cascade,
  lead_id          uuid not null references public.leads (id) on delete cascade,
  website_id       uuid references public.websites (id) on delete set null,

  channel          pitch_channel not null default 'whatsapp',
  event_type       pitch_event_type not null,
  message_text     text,                       -- exact text sent / drafted
  metadata         jsonb not null default '{}'::jsonb,  -- provider ids, quoted price, call time, ...

  occurred_at      timestamptz not null default now(),
  created_at       timestamptz not null default now()
  -- No updated_at: events are immutable history. Correct a mistake with a
  -- new 'note' event instead of editing the past.
);

create index if not exists pitch_events_lead_time_idx
  on public.pitch_events (lead_id, occurred_at desc);
create index if not exists pitch_events_owner_time_idx
  on public.pitch_events (owner_id, occurred_at desc);

-- ----------------------------------------------------------------------------
-- orders — money. One row per checkout / subscription.
-- Amounts are integer MINOR units (paise for INR, cents for USD) — never
-- floats. Typical deal: setup fee once + monthly maintenance subscription,
-- modelled as setup_fee_minor + recurring_amount_minor on the same row.
-- Rows are created/updated ONLY by server code (checkout route + webhooks
-- via the service role); owners get read-only access through RLS.
-- ----------------------------------------------------------------------------

create table if not exists public.orders (
  id                       uuid primary key default gen_random_uuid(),
  owner_id                 uuid not null references auth.users (id) on delete cascade,
  lead_id                  uuid references public.leads (id) on delete set null,
  website_id               uuid references public.websites (id) on delete set null,

  provider                 payment_provider not null,
  provider_order_id        text,               -- Stripe Checkout Session / Razorpay order id
  provider_payment_id      text,               -- captured payment id
  provider_subscription_id text,               -- Stripe / Razorpay subscription id
  provider_customer_id     text,

  currency                 char(3) not null default 'INR',
  amount_minor             bigint not null default 0 check (amount_minor >= 0),
  setup_fee_minor          bigint not null default 0 check (setup_fee_minor >= 0),
  recurring_amount_minor   bigint not null default 0 check (recurring_amount_minor >= 0),
  billing_interval         text check (billing_interval in ('month', 'year')),

  status                   order_status not null default 'pending',
  customer_name            text,
  customer_email           text,
  customer_phone           text,
  invoice_url              text,

  -- Webhook safety: the same provider event delivered twice must not
  -- double-apply. Store the last processed event id / an idempotency key.
  idempotency_key          text unique,
  last_webhook_event_id    text,
  metadata                 jsonb not null default '{}'::jsonb,

  paid_at                  timestamptz,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now()
);

create unique index if not exists orders_provider_order_uidx
  on public.orders (provider, provider_order_id)
  where provider_order_id is not null;
create unique index if not exists orders_provider_subscription_uidx
  on public.orders (provider, provider_subscription_id)
  where provider_subscription_id is not null;

create index if not exists orders_owner_status_idx
  on public.orders (owner_id, status);
create index if not exists orders_lead_idx
  on public.orders (lead_id);

drop trigger if exists orders_set_updated_at on public.orders;
create trigger orders_set_updated_at
  before update on public.orders
  for each row execute function public.set_updated_at();

-- ----------------------------------------------------------------------------
-- Row Level Security
-- ----------------------------------------------------------------------------

alter table public.leads        enable row level security;
alter table public.websites     enable row level security;
alter table public.pitch_events enable row level security;
alter table public.orders       enable row level security;

-- leads: full CRUD on own rows only.
drop policy if exists leads_select_own on public.leads;
create policy leads_select_own on public.leads
  for select to authenticated
  using (owner_id = auth.uid());

drop policy if exists leads_insert_own on public.leads;
create policy leads_insert_own on public.leads
  for insert to authenticated
  with check (owner_id = auth.uid());

drop policy if exists leads_update_own on public.leads;
create policy leads_update_own on public.leads
  for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

drop policy if exists leads_delete_own on public.leads;
create policy leads_delete_own on public.leads
  for delete to authenticated
  using (owner_id = auth.uid());

-- websites: full CRUD on own rows only.
-- NOTE: no public/anon select policy on purpose — public previews go
-- through a server route using the service role (see header notes), so a
-- draft site can never leak just because someone guesses its slug.
drop policy if exists websites_select_own on public.websites;
create policy websites_select_own on public.websites
  for select to authenticated
  using (owner_id = auth.uid());

drop policy if exists websites_insert_own on public.websites;
create policy websites_insert_own on public.websites
  for insert to authenticated
  with check (owner_id = auth.uid());

drop policy if exists websites_update_own on public.websites;
create policy websites_update_own on public.websites
  for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

drop policy if exists websites_delete_own on public.websites;
create policy websites_delete_own on public.websites
  for delete to authenticated
  using (owner_id = auth.uid());

-- pitch_events: read + append own rows. No update/delete policies —
-- the log is append-only even for the owner.
drop policy if exists pitch_events_select_own on public.pitch_events;
create policy pitch_events_select_own on public.pitch_events
  for select to authenticated
  using (owner_id = auth.uid());

drop policy if exists pitch_events_insert_own on public.pitch_events;
create policy pitch_events_insert_own on public.pitch_events
  for insert to authenticated
  with check (owner_id = auth.uid());

-- orders: owners can READ their own orders only.
-- No insert/update/delete policies for authenticated users: order state is
-- written exclusively by server code (checkout + verified webhooks) using
-- the service role, so a client can never mark its own order 'paid'.
drop policy if exists orders_select_own on public.orders;
create policy orders_select_own on public.orders
  for select to authenticated
  using (owner_id = auth.uid());

-- ----------------------------------------------------------------------------
-- Sanity check after running (optional):
--   select tablename, rowsecurity from pg_tables
--   where schemaname = 'public';
--   -- rowsecurity must be true for leads, websites, pitch_events, orders.
-- ----------------------------------------------------------------------------
