-- Corrects two defects in 0049's ledger, found in review before it shipped.
--
-- 1. The claim key could change between two observations of the same intent.
--    The application picked `latestPayment?.id ?? intentId`, so a webhook that
--    arrived before PayMongo attached a payment claimed "pi_…" while the
--    account page, arriving after, claimed "pay_…". Two different keys, both
--    claims succeed, and the student gets two years again — the exact bug the
--    ledger exists to stop. An intent is now unique in its own right, and a
--    payment is unique too, so a collision on either counts as already applied.
--
-- 2. The claim was committed before the subscription was extended, in a
--    separate statement whose error nobody checked. A failure between the two
--    left the ledger saying "applied" while the student had no access, and
--    every PayMongo retry then saw the claim and reported success. A payment
--    taken, access never granted, and no way to notice.
--
-- Both are fixed by doing the claim and the extension in one transaction, which
-- is what this function is for. If the extension raises, the claim rolls back
-- with it and PayMongo's retry does the whole thing again.

alter table public.billing_fulfillments
  drop constraint if exists billing_fulfillments_pkey;

alter table public.billing_fulfillments
  add column if not exists id bigint generated always as identity;

-- The 77 rows seeded by 0049 carry the same value in both columns, which is
-- correct for them: all we knew was paymongo_last_payment_id, and a replay of
-- one of those webhooks would collide on payment_id.
alter table public.billing_fulfillments
  alter column payment_id drop not null;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'billing_fulfillments_pkey') then
    alter table public.billing_fulfillments add primary key (id);
  end if;
end $$;

create unique index if not exists billing_fulfillments_intent_key
  on public.billing_fulfillments (intent_id);

create unique index if not exists billing_fulfillments_payment_key
  on public.billing_fulfillments (payment_id)
  where payment_id is not null;

/**
 * Apply one payment to one subscription, exactly once.
 *
 * Returns `applied` false when the intent or the payment has already been
 * fulfilled, along with the period the student actually holds — the caller
 * reports success either way, but must not extend again.
 *
 * SECURITY DEFINER because the fulfillment path runs with the service role and
 * nothing here is a student's to call; execute is revoked below regardless.
 */
create or replace function public.apply_payment_fulfillment(
  p_intent_id   text,
  p_payment_id  text,
  p_user_id     uuid,
  p_plan        public.plan_tier,
  p_track       public.exam_track,
  p_period_days integer
)
returns table(applied boolean, period_end timestamptz)
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_existing_end   timestamptz;
  v_existing_track public.exam_track;
  v_base           timestamptz;
  v_end            timestamptz;
begin
  begin
    insert into public.billing_fulfillments (intent_id, payment_id, user_id, plan, track)
    values (p_intent_id, nullif(p_payment_id, ''), p_user_id, p_plan, p_track);
  exception when unique_violation then
    -- Already fulfilled, by this caller's twin or by an earlier retry. Hand
    -- back what the student actually has rather than asserting a period we did
    -- not write.
    select s.current_period_end into v_end
      from public.subscriptions s where s.user_id = p_user_id;
    return query select false, v_end;
    return;
  end;

  select s.current_period_end, s.track into v_existing_end, v_existing_track
    from public.subscriptions s where s.user_id = p_user_id;

  -- Paying again while still active extends from the existing end date, so a
  -- student never loses time they already paid for. That only holds within one
  -- track: switching from NMAT to PLE buys access they did not have, so the
  -- remaining NMAT time must not roll over into it.
  v_base := case
    when v_existing_track = p_track
         and v_existing_end is not null
         and v_existing_end > now()
      then v_existing_end
    else now()
  end;

  v_end := v_base + make_interval(days => p_period_days);

  insert into public.subscriptions
    (user_id, plan, track, interval, status, paymongo_last_payment_id, current_period_end, updated_at)
  values
    (p_user_id, p_plan, p_track, 'year', 'active',
     coalesce(nullif(p_payment_id, ''), p_intent_id), v_end, now())
  on conflict (user_id) do update set
    plan                     = excluded.plan,
    track                    = excluded.track,
    interval                 = excluded.interval,
    status                   = excluded.status,
    paymongo_last_payment_id = excluded.paymongo_last_payment_id,
    current_period_end       = excluded.current_period_end,
    updated_at               = excluded.updated_at;

  return query select true, v_end;
end;
$$;

-- FROM PUBLIC matters and is not decoration. PostgreSQL grants EXECUTE on a new
-- function to PUBLIC, which anon and authenticated inherit, so revoking from
-- those two roles alone leaves the grant intact — verified on production, where
-- authenticated could still execute after exactly that revoke. This is a
-- SECURITY DEFINER function that writes subscriptions: left open, any signed-in
-- student could call it over PostgREST and grant themselves Max Pro. Only the
-- service role, which bypasses grants entirely, may run it.
revoke all on function public.apply_payment_fulfillment(text, text, uuid, public.plan_tier, public.exam_track, integer)
  from public, anon, authenticated;
