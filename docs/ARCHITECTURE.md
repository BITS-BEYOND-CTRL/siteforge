# SiteForge / PitchForge AI — Architecture

SiteForge turns a local business (a gym, café, salon, clinic…) into a
ready-to-pitch demo website: discover the lead, generate a polished site
with Gemini, refine it in plain language, pitch it over WhatsApp/email
**only after the owner approves the preview**, then collect payment
(setup fee + monthly maintenance) via Razorpay (India) or Stripe
(international).

This document covers:

1. [Migration path: static demo → Next.js app](#1-migration-path-static-demo--nextjs-app)
2. [Data model](#2-data-model)
3. [API routes](#3-api-routes)
4. [Payment webhooks](#4-payment-webhooks)
5. [Security rules](#5-security-rules)
6. [Environment & deployment](#6-environment--deployment)

---

## 1. Migration path: static demo → Next.js app

The current demo is a static page: hard-coded business content, styling
inline, no accounts, no persistence, no payments. It proves the *look*.
The Next.js app keeps that look and adds everything around it. Migrate in
phases — each phase ships something usable, nothing is a big-bang rewrite.

### Phase 0 — Extract the demo into components (no backend yet)

- Scaffold Next.js (App Router, TypeScript, Tailwind) and move the static
  demo's markup into reusable section components:
  `Hero`, `Services`, `Pricing`, `Gallery`, `Testimonials`, `Contact`,
  `Footer`.
- Replace hard-coded copy with a typed `WebsiteContent` object passed as
  props. This object is the single most important design decision in the
  app: **Gemini generates/edits this JSON; React renders it.** The model
  never emits raw HTML, so output can't break layout, inject scripts, or
  drift off-brand — and a "refine" is just a JSON patch.
- Move colours/fonts into a `WebsiteTheme` object applied as CSS
  variables, so each generated site gets its own theme (different colour
  theme per project) without new CSS.
- The static demo becomes one hard-coded `WebsiteContent` fixture — keep
  it as the visual regression reference and the fallback template.

### Phase 1 — Supabase: auth + persistence

- Create the Supabase project, run [`../schema.sql`](../schema.sql)
  (`leads`, `websites`, `pitch_events`, `orders`, RLS on everything).
- Add Supabase Auth (email magic link or Google). Every row carries
  `owner_id`; RLS guarantees a user only ever sees their own leads,
  sites, pitches and orders.
- Dashboard pages (Server Components reading via the user's session):
  - `/dashboard` — pipeline overview (leads by status, recent pitches,
    revenue).
  - `/dashboard/leads` — lead list + detail, status, follow-ups.
  - `/dashboard/websites/[id]` — preview + refine UI.
  - `/dashboard/orders` — payments/subscriptions (read-only in the UI).
- Public preview route `/p/[slug]` renders a `websites` row with the same
  section components. It is a **server** route using the service-role key
  and only serves the site when `status = 'published'` (or the owner is
  signed in / presents a preview token). There is deliberately no anon
  RLS policy, so drafts can't leak by slug-guessing. This link is what
  gets sent to the business — it must open as a real website, on a phone,
  first try.

### Phase 2 — Generation & refinement APIs

Wire up `/api/generate` and `/api/refine` (see §3). The dashboard's
"Generate demo" and "Refine" actions call them; results land in
`websites.content` / `websites.theme` with `version` incremented per
refine, so any earlier version can be restored.

### Phase 3 — Leads & pitching

- `/api/leads` for CRUD plus Google Places import (search a city +
  category, import businesses with no website as `new` leads, deduped by
  `google_place_id`).
- Pitch composer: drafts a WhatsApp/email message containing the
  `/p/[slug]` link, logs `draft_created` → `preview_shown` in
  `pitch_events`, and **waits for explicit owner approval** before
  anything is sent (`approved` → `sent`). No approval, no send — this
  gate is a product rule, not a setting.
- Replies, demo requests, quoted prices and follow-ups are appended to
  `pitch_events`; `leads.status` mirrors the latest stage.

### Phase 4 — Payments

- Checkout creation route (server-side) creates an `orders` row
  (`pending`) and a Stripe Checkout Session or Razorpay order/subscription
  for setup fee + monthly maintenance.
- Webhooks (§4) are the only thing that can move an order to
  `paid`/`active`; on success the lead becomes `won`, the website is
  `published`, and Resend emails the receipt + live link.
- Start with one provider (Razorpay for Indian clients); the `orders`
  table already abstracts both behind `provider` + provider ids, so
  adding the second is a new webhook handler, not a schema change.

### Target folder layout

```text
app/
  (marketing)/page.tsx            landing page
  dashboard/                      authed UI (leads, websites, orders)
  p/[slug]/page.tsx               public demo / live site preview
  api/
    generate/route.ts             POST — create a website from a lead
    refine/route.ts               POST — edit a website by instruction
    leads/route.ts                GET/POST — list, create, import leads
    leads/[id]/route.ts           GET/PATCH/DELETE one lead
    checkout/route.ts             POST — create Stripe/Razorpay checkout
    webhooks/stripe/route.ts      POST — Stripe events (signature-verified)
    webhooks/razorpay/route.ts    POST — Razorpay events (signature-verified)
components/
  site/                           Hero, Services, Pricing, ... (render WebsiteContent)
  dashboard/                      tables, forms, preview frame
lib/
  supabase/                       browser client, server client, service-role client
  gemini.ts                       generation + refine prompts, output validation
  payments/                       stripe.ts, razorpay.ts
  resend.ts                       transactional email
  types.ts                        WebsiteContent, WebsiteTheme, Lead, Order, ...
```

---

## 2. Data model

Defined in [`../schema.sql`](../schema.sql). Four tables, all owned by a
Supabase Auth user (`owner_id`), all with Row Level Security enabled:

| Table          | Holds                                                                 |
| -------------- | --------------------------------------------------------------------- |
| `leads`        | Businesses to pitch: contact info, Google Places data, pipeline `status`, score, follow-up dates. |
| `websites`     | Generated sites ("projects"): `slug`, `template`, `theme` + `content` JSON, `status` (draft → preview → approved → published), `version`, model provenance. |
| `pitch_events` | Append-only outreach log per lead: drafted → preview shown → approved → sent → replied → price quoted → accepted/rejected. No updates, no deletes. |
| `orders`       | Money: provider (Stripe/Razorpay/manual), provider ids, amounts in integer minor units (paise/cents), setup fee + recurring amount, `status`. Written only by server code. |

Key rules baked into the schema:

- **RLS everywhere.** Authenticated users get CRUD on their own `leads`
  and `websites`, read+append on `pitch_events`, and read-only on
  `orders`. The service-role key (server-only) bypasses RLS for API
  routes, public previews and webhooks.
- **No anon policies.** Public previews go through the `/p/[slug]` server
  route, which checks `status` before serving anything.
- **Money is integers.** `*_minor` columns are paise/cents; floats never
  touch amounts.
- **Idempotency.** `orders.idempotency_key` and unique provider-id
  indexes make duplicate checkouts/webhook deliveries harmless.

---

## 3. API routes

All routes are Next.js Route Handlers running on the server. Unless noted,
they require a signed-in user (Supabase session cookie), validate input
with a schema (e.g. Zod), and return JSON. Secrets (Gemini, Places,
service-role key) exist only here — never in client components.

### `POST /api/generate`

Create a demo website for a lead.

```jsonc
// Request
{
  "leadId": "uuid",                 // business to build for
  "template": "gym-bold",           // optional; inferred from category
  "instructions": "Dark theme, emphasise personal training"  // optional
}

// Response 201
{
  "websiteId": "uuid",
  "slug": "endurance-gym-bikaner",
  "status": "draft",
  "version": 1,
  "previewUrl": "/p/endurance-gym-bikaner"
}
```

Flow:

1. Authenticate; load the lead (RLS-scoped to the owner).
2. Build the Gemini prompt from lead data (name, category, city, rating,
   reviews, hours/photos from `metadata`) + template spec + the
   `WebsiteContent`/`WebsiteTheme` JSON schemas. Ask for **structured
   JSON output only**.
3. Validate the model's JSON against the schema; on failure, retry once
   with the validation errors fed back, then fail cleanly — never store
   unvalidated content.
4. Insert the `websites` row (`draft`, `version: 1`, model + prompt
   version recorded), set the lead to `demo_built`.
5. Return the preview URL for the owner to review. Nothing is sent to
   the business at this stage.

Guardrails: per-user rate limit and a daily generation cap (generation
costs money); slug generated server-side and de-duplicated.

### `POST /api/refine`

Edit an existing website from a natural-language instruction
("make the hero headline punchier", "switch to a red/black theme",
"add a ₹999 trial offer").

```jsonc
// Request
{
  "websiteId": "uuid",
  "instruction": "Make the pricing section highlight the annual plan"
}

// Response 200
{ "websiteId": "uuid", "version": 4, "status": "preview" }
```

Flow:

1. Authenticate; load the website (owner-scoped). Refusing to refine a
   `published` site in place — refine creates a new draft version that
   must be re-approved/re-published.
2. Send current `content` + `theme` + instruction to Gemini; require the
   full updated JSON back (simpler and safer than model-authored diffs).
3. Validate; store as the new `content`/`theme`, `version + 1`, status
   back to `preview` so the owner re-checks before pitching/publishing.
   Keep the previous version's JSON in `generation_meta` history (or a
   versions snapshot) so "undo" is possible.
4. Log nothing to `pitch_events` — refining is internal until re-approved.

### `/api/leads`

Lead management and discovery.

| Method & path            | Purpose                                                                 |
| ------------------------ | ----------------------------------------------------------------------- |
| `GET /api/leads`         | List own leads. Filters: `status`, `city`, `category`, `q` (name search); paginated. |
| `POST /api/leads`        | Create a lead manually (name + phone/WhatsApp minimum).                 |
| `POST /api/leads/import` | Google Places search (`query`, `city`) → import results as `new` leads, skipping duplicates via `(owner_id, google_place_id)` and flagging businesses with no existing website as higher `score`. Places key stays server-side. |
| `GET /api/leads/[id]`    | Lead detail incl. its websites and pitch timeline.                      |
| `PATCH /api/leads/[id]`  | Update status, notes, score, follow-up date, contact fields.            |
| `DELETE /api/leads/[id]` | Delete the lead (its pitch events cascade; websites/orders keep history with `lead_id` nulled). |

Simple CRUD can also go straight from the browser to Supabase under RLS;
the API route exists for the operations that need secrets or server logic
(Places import, scoring, dedupe) and to keep one consistent surface.

### Supporting routes (Phase 3–4)

- `POST /api/pitch` — create a pitch draft for a lead + approved website;
  `POST /api/pitch/[id]/approve` then `…/send` enforce the approval gate
  and append `pitch_events` at each step. Email sending via Resend;
  WhatsApp via a `wa.me` deep link the owner taps (no unofficial
  automation) unless/until an official WhatsApp Business API is adopted.
- `POST /api/checkout` — create the `orders` row + Stripe Checkout
  Session / Razorpay order-or-subscription; returns the checkout URL/id.
  Amounts are computed server-side from the quoted deal — never trusted
  from the client.

---

## 4. Payment webhooks

Webhooks are the source of truth for payment state. The browser redirect
after checkout is only a UX hint ("thanks, confirming…") — an order is
`paid`/`active` **only** when a verified webhook says so.

### `POST /api/webhooks/stripe`

1. Read the **raw** request body (signature verification fails on parsed
   JSON) and verify with `STRIPE_WEBHOOK_SECRET`
   (`stripe.webhooks.constructEvent`). Reject with `400` on mismatch.
2. Handle the events that matter:
   - `checkout.session.completed` → order `paid` (or subscription
     started), store `provider_payment_id` / `provider_subscription_id`,
     `paid_at`.
   - `invoice.paid` → subscription renewal; keep `active`.
   - `invoice.payment_failed` → `past_due`; notify owner + customer.
   - `customer.subscription.deleted` → `cancelled`.
   - `charge.refunded` → `refunded`.
3. Match the order via metadata set at checkout creation
   (`order_id`, `lead_id`, `website_id`) or the provider ids.
4. Idempotency: record `last_webhook_event_id`; if the same event id
   arrives again, return `200` without re-applying side effects.
5. On first successful payment: lead → `won`, website → `published`
   (set `public_url`, `published_at`), Resend receipt email. Return
   `200` fast; do slow work after responding or in a queue.

### `POST /api/webhooks/razorpay`

1. Verify the `x-razorpay-signature` header as HMAC-SHA256 of the raw
   body with `RAZORPAY_WEBHOOK_SECRET` (constant-time compare). Reject
   with `400` on mismatch.
2. Handle:
   - `payment.captured` / `order.paid` → order `paid`, store payment id,
     `paid_at`.
   - `subscription.activated` / `subscription.charged` → `active`
     (maintenance plan running).
   - `subscription.halted` / `payment.failed` → `past_due` / `failed`.
   - `subscription.cancelled` → `cancelled`.
   - `refund.processed` → `refunded`.
3. Match via `notes` set at order/subscription creation
   (`order_id`, `lead_id`, `website_id`) or provider ids; same
   idempotency + side-effect rules as Stripe.

Both handlers write with the Supabase **service-role** client (RLS would
correctly block an unauthenticated webhook), which is exactly why
signature verification is non-negotiable: the signature is the
authentication.

Local testing: `stripe listen --forward-to localhost:3000/api/webhooks/stripe`
for Stripe; a tunnel (e.g. ngrok) + Razorpay test-mode webhook for
Razorpay. Always test with the providers' test keys first — the
`.env.example` placeholders assume test mode.

---

## 5. Security rules

- **Secrets stay server-side.** Only `NEXT_PUBLIC_*` values reach the
  browser (Supabase URL + anon key, Stripe publishable key, Razorpay key
  id). Gemini, Places, Resend, Stripe/Razorpay secrets and the Supabase
  service-role key live only in Route Handlers.
- **RLS is the boundary** for all browser→Supabase traffic; every table
  is owner-scoped (see [`../schema.sql`](../schema.sql) header).
- **Model output is data, not code.** Gemini returns schema-validated
  JSON rendered by our components — no raw HTML, no `dangerouslySetInnerHTML`
  on generated content.
- **Approval gate.** No pitch leaves the app without a recorded
  `approved` event from the owner; no discount/commitment is sent
  automatically.
- **Amounts are server-computed** at checkout; webhooks are
  signature-verified and idempotent; order state can't be written by
  clients at all.
- **Rate-limit** `/api/generate`, `/api/refine` and Places import per
  user; they spend real API quota.
- If bring-your-own-key is ever offered for Gemini, keys must be stored
  encrypted (e.g. Supabase Vault), never in a plain column, and never
  returned to the browser after entry.

---

## 6. Environment & deployment

- Copy [`../.env.example`](../.env.example) to `.env.local` and fill in
  real values; `.env.local` is git-ignored. Production values go in the
  host's env settings (Vercel recommended for Next.js; Supabase hosts the
  database/auth).
- After first deploy, register the production webhook URLs in the Stripe
  and Razorpay dashboards and put their signing secrets in the production
  env — webhook secrets differ per environment.
- Verify before calling anything done: run the schema, confirm RLS is on
  for all four tables, generate a demo for a test lead, open `/p/[slug]`
  on a phone-sized viewport, and complete a test-mode payment end to end
  (checkout → webhook → order `paid` → site `published`).
