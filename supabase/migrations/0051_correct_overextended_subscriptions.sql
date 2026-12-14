-- Correct the subscriptions that the double-fulfillment bug extended furthest.
--
-- Before 0049/0050, applyPaymentIntentResult() stacked another year on the
-- existing period every time it ran, and it ran from three call sites plus
-- PayMongo's webhook retries. 86 paying subscriptions: 32 correct, 45 holding
-- about two years for one year's payment, and these five holding three to nine.
--
-- Only the extremes are corrected, by the owner's decision. The 45 two-year
-- subscriptions are left as they are: the difference between one year and two
-- is a plausible goodwill gesture, while nine years is plainly a defect, and
-- rewriting 45 students' access invites support load out of proportion to the
-- money.
--
-- Each is set to one year from the payment that bought it — what the student
-- actually paid for — which leaves every one of them between 267 and 331 days
-- still to run. Nobody loses access today.
--
-- playreviewmedprepacad@gmail.com is excluded on purpose. It also sits past
-- 2028, but that was set by hand for Google Play's review team, not by the bug.

create table if not exists public.subscriptions_overextend_backup (
  user_id            uuid primary key,
  plan               public.plan_tier not null,
  track              public.exam_track not null,
  current_period_end timestamptz,
  updated_at         timestamptz,
  backed_up_at       timestamptz not null default now()
);

-- Lock it before a single row goes in. PostgREST exposes the public schema, so
-- without this the table is readable by anon and authenticated — five students'
-- plan, track and billing period, queryable by anyone holding the publishable
-- key. RLS with no policy plus the revoke is the same shield billing_fulfillments
-- and attempt_question_keys use; the service role bypasses both.
--
-- This was missed on the first pass and the table shipped readable until a
-- follow-up migration closed it. Lock the table in the same migration that
-- creates it, every time.
alter table public.subscriptions_overextend_backup enable row level security;
revoke all on table public.subscriptions_overextend_backup from public, anon, authenticated;

comment on table public.subscriptions_overextend_backup is
  'Pre-correction state of subscriptions over-extended by the double-fulfillment bug. Service-role only: no policy is defined, deliberately.';

with affected as (
  select s.user_id, s.plan, s.track, s.current_period_end, s.updated_at
  from public.subscriptions s
  join auth.users u on u.id = s.user_id
  where s.status = 'active'
    and s.plan <> 'free'
    and extract(epoch from (s.current_period_end - s.updated_at)) / 86400 > 800
    and lower(u.email) <> 'playreviewmedprepacad@gmail.com'
)
insert into public.subscriptions_overextend_backup
  (user_id, plan, track, current_period_end, updated_at)
select user_id, plan, track, current_period_end, updated_at from affected
on conflict (user_id) do nothing;

-- Drive the update from the backup, so it can only ever touch rows that were
-- captured a moment ago and can be restored from it.
update public.subscriptions s
   set current_period_end = b.updated_at + interval '365 days'
  from public.subscriptions_overextend_backup b
 where s.user_id = b.user_id
   and s.current_period_end = b.current_period_end;
