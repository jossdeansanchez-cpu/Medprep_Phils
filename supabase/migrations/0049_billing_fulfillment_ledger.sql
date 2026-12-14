-- One row per payment actually applied to a subscription, so a payment can
-- extend access exactly once.
--
-- applyPaymentIntentResult() is called from three places — the PayMongo
-- webhook, /api/paymongo/confirm-intent, and the account page on return from
-- checkout — and PayMongo retries the webhook on any non-2xx. Its comment
-- claimed it was "safe to call twice ... since it re-derives state from
-- PayMongo each time", but only the *intent* was re-derived. The new expiry was
-- computed from the subscription row:
--
--     base = max(existing.current_period_end, now)
--     new  = base + 365 days
--
-- so every repeat call stacked another year on top. 45 of 86 paying students
-- hold ~2 years for a single year's payment and 6 hold more, the worst 3,285
-- days — about 27,000 student-days of access nobody was charged for.
--
-- A ledger keyed on the payment id fixes it where a "have we seen this?" read
-- would not: the webhook and the return page routinely arrive together, and
-- both would read "no" before either wrote. The primary key makes the claim
-- atomic, so exactly one caller wins and the losers skip the extension.

create table if not exists public.billing_fulfillments (
  payment_id  text primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  intent_id   text not null,
  plan        public.plan_tier not null,
  track       public.exam_track not null,
  applied_at  timestamptz not null default now()
);

create index if not exists billing_fulfillments_user_idx
  on public.billing_fulfillments (user_id, applied_at desc);

-- Server-side only. Nothing here is a student's to read or write, and the
-- fulfillment path runs with the service role.
alter table public.billing_fulfillments enable row level security;
revoke all on public.billing_fulfillments from anon, authenticated;

comment on table public.billing_fulfillments is
  'One row per payment applied to a subscription. The primary key is the idempotency guard: a payment that is already here must never extend access again.';

-- Seed the payments already applied, so a replay of an old webhook cannot
-- extend anyone a second time. Only the most recent payment per subscription is
-- known — earlier ones were overwritten in paymongo_last_payment_id — but a
-- replay would carry the latest id, which is the case that matters.
insert into public.billing_fulfillments (payment_id, user_id, intent_id, plan, track, applied_at)
select s.paymongo_last_payment_id, s.user_id, s.paymongo_last_payment_id, s.plan, s.track,
       coalesce(s.updated_at, now())
from public.subscriptions s
where s.paymongo_last_payment_id is not null
  and s.paymongo_last_payment_id <> ''
  and s.plan <> 'free'
on conflict (payment_id) do nothing;
