-- Makan-46 — Finance ledger (item 2 of 3)
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (IF NOT EXISTS / OR REPLACE / ON CONFLICT guards).
-- WHY: there is NO finance/ledger/wallet table and no stored balance column
-- anywhere — a teacher's balance is only computed from unsettled bookings,
-- and settlement leaves nothing but bookings.settled=true + one audit_log
-- row. This adds the ledger that records EVERY financial movement and the
-- decided cycle: pending -> notify -> zero-on-admin-confirmation -> the
-- full history stays visible.
--
-- SPLIT RULES — mirror the LIVE client exactly (mkBookingSplit /
-- mkFinSplit in the bundles; they are the authority, and the ledger must
-- never disagree with what the UI shows):
--   teacher_amt  = round(price * teacher_pct / 100)   (frozen tp: 100/85/85)
--   orig_amt     = src='moved' AND not cancelled AND program enabled
--                  ? round(price * st_teacher / 100)  (settings, default 5)
--                  : 0
--   platform_amt = price - teacher_amt - orig_amt
-- Consequences: src='code' -> teacher 100%, platform 0; src='platform' ->
-- teacher 85%, platform 15%; src='moved' (first) -> teacher 85%, orig 5%,
-- platform 10%. The frozen orig_pct (10 on moved) is NOT used here — the
-- client split uses st_teacher (5); the ledger follows the client.
-- Percentages are read LIVE from platform_settings row 'referral', so an
-- admin change applies to new bookings only — frozen rows are never
-- recomputed. When the program is disabled, orig_amt is 0 (no new
-- referral commissions) and the teacher keeps the frozen teacher_pct.

-- ---------------------------------------------------------------------------
-- 1) finance_ledger — one row per beneficiary per movement.
--    direction: who the amount is OWED to ('teacher' | 'agent' | 'platform').
--    status: 'pending' (owed, not yet paid) -> 'paid' (admin confirmed) |
--    'cancelled' (booking cancelled / movement voided).
--    RLS enabled; policies mirror the makan-43 tables (the admin panel and
--    the teacher wallet read/write through with the anon key).
-- ---------------------------------------------------------------------------
create table if not exists public.finance_ledger (
  id            uuid primary key default gen_random_uuid(),
  teacher_code  text,
  agent_code    text,
  booking_id    text references public.bookings (id) on delete set null,
  type          text not null
                check (type in ('subscription', 'transfer', 'referral',
                                'booklet_sale', 'ad_cost', 'manual',
                                'refund', 'withdrawal')),
  direction     text not null
                check (direction in ('teacher', 'agent', 'platform')),
  amount        numeric not null default 0,
  platform_share numeric not null default 0,
  teacher_share  numeric not null default 0,
  status        text not null default 'pending'
                check (status in ('pending', 'paid', 'cancelled')),
  source        text not null default 'booking',
  note          text,
  created_by    text not null default 'system',
  confirmed_by  text,
  confirmed_at  timestamptz,
  created_at    timestamptz not null default now()
);

alter table public.finance_ledger enable row level security;

drop policy if exists "finance_ledger_read" on public.finance_ledger;
create policy "finance_ledger_read" on public.finance_ledger
  for select using (true);

drop policy if exists "finance_ledger_write" on public.finance_ledger;
create policy "finance_ledger_write" on public.finance_ledger
  for all using (true) with check (true);

create index if not exists finance_ledger_teacher_idx
  on public.finance_ledger (teacher_code, status, created_at desc);
create index if not exists finance_ledger_booking_idx
  on public.finance_ledger (booking_id);

-- ---------------------------------------------------------------------------
-- 2) finance_split_for_booking — the FINAL split for one booking row,
--    from the frozen booking values + the CURRENT referral settings.
--    Returns one row per beneficiary: (beneficiary_code, direction, amount).
--    The teaching teacher's row always exists; the orig/referrer row only
--    when the program is enabled and a referrer is owed; the platform row
--    only when the platform share is > 0.
-- ---------------------------------------------------------------------------
create or replace function public.finance_split_for_booking(p_booking_id text)
returns table (
  beneficiary_code text, direction text, amount numeric,
  platform_share numeric, teacher_share numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_b public.bookings;
  v_enabled boolean := true;
  v_st_teacher numeric := 5;
  v_teacher_amt numeric;
  v_platform_amt numeric;
  v_referrer_amt numeric := 0;
begin
  select * into v_b from public.bookings where id = p_booking_id;
  if v_b is null then
    raise exception 'booking not found';
  end if;

  select enabled, st_teacher
    into v_enabled, v_st_teacher
  from public.platform_settings where key = 'referral';

  -- mirror mkBookingSplit / mkFinSplit exactly (see header)
  v_teacher_amt  := round(v_b.price * v_b.teacher_pct / 100, 2);
  if v_b.src = 'moved' and not v_b.cancelled and v_enabled then
    v_referrer_amt := round(v_b.price * v_st_teacher / 100, 2);
  else
    v_referrer_amt := 0;
  end if;
  v_platform_amt := round(v_b.price - v_teacher_amt - v_referrer_amt, 2);

  -- teaching teacher row
  beneficiary_code := upper(v_b.teacher_code);
  direction := 'teacher';
  amount := v_teacher_amt;
  platform_share := v_platform_amt;
  teacher_share := v_teacher_amt;
  return next;

  -- orig / referring teacher row (only when a different teacher is owed)
  if v_referrer_amt > 0 and v_b.orig_teacher_code is not null
     and upper(v_b.orig_teacher_code) <> upper(v_b.teacher_code) then
    beneficiary_code := upper(v_b.orig_teacher_code);
    direction := 'agent';
    amount := v_referrer_amt;
    platform_share := v_platform_amt;
    teacher_share := v_teacher_amt;
    return next;
  end if;

  -- platform row
  if v_platform_amt > 0 then
    beneficiary_code := null;
    direction := 'platform';
    amount := v_platform_amt;
    platform_share := v_platform_amt;
    teacher_share := v_teacher_amt;
    return next;
  end if;
end;
$$;
grant execute on function public.finance_split_for_booking(text) to anon;

-- ---------------------------------------------------------------------------
-- 3) Trigger: keep the ledger in step with bookings, automatically.
--    * paid flips false -> true (booking confirmed/paid): create the
--      pending ledger rows for the split (once — guarded by an
--      existing-row check, so re-runs and re-saves never duplicate).
--    * settled flips false -> true (admin confirmed the payout):
--      the booking's pending rows become 'paid' with confirmed_at = now().
--      (confirmed_by is filled by the admin client / audit entry.)
--    * cancelled flips false -> true: pending rows become 'cancelled'.
--    The trigger NEVER deletes history: paid/cancelled rows stay visible.
-- ---------------------------------------------------------------------------
create or replace function public.finance_ledger_on_booking()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
begin
  -- booking just got paid: create pending rows for the split
  if (TG_OP = 'INSERT' and NEW.paid)
     or (TG_OP = 'UPDATE' and NEW.paid and not coalesce(OLD.paid, false)) then
    if not exists (select 1 from public.finance_ledger
                   where booking_id = NEW.id and source = 'booking') then
      for r in select * from public.finance_split_for_booking(NEW.id) loop
        insert into public.finance_ledger (
          teacher_code, agent_code, booking_id,
          type, direction, amount, platform_share, teacher_share,
          status, source, note, created_by
        ) values (
          upper(NEW.teacher_code),
          case when r.direction = 'agent' then r.beneficiary_code else null end,
          NEW.id,
          'subscription', r.direction, r.amount,
          r.platform_share, r.teacher_share,
          'pending', 'booking',
          'حصة من حجز ' || NEW.id || ' (' || coalesce(NEW.subject, '') || ')',
          'system'
        );
      end loop;
    end if;
  end if;

  -- admin confirmed the payout: pending -> paid (history stays)
  if TG_OP = 'UPDATE' and NEW.settled and not coalesce(OLD.settled, false) then
    update public.finance_ledger
       set status = 'paid', confirmed_at = coalesce(confirmed_at, now())
     where booking_id = NEW.id and status = 'pending';
  end if;

  -- booking cancelled: pending rows are voided (history stays)
  if TG_OP = 'UPDATE' and NEW.cancelled and not coalesce(OLD.cancelled, false) then
    update public.finance_ledger
       set status = 'cancelled'
     where booking_id = NEW.id and status = 'pending';
  end if;

  return NEW;
end;
$$;

drop trigger if exists finance_ledger_booking_trg on public.bookings;
create trigger finance_ledger_booking_trg
after insert or update on public.bookings
for each row execute function public.finance_ledger_on_booking();

-- ---------------------------------------------------------------------------
-- 4) teacher_finance_summary — what the teacher wallet + the admin
--    Finance center read: pending (owed, not yet paid), paid (settled),
--    and total earned, from the ledger (never from a stored balance
--    column — there is none; the ledger IS the balance).
-- ---------------------------------------------------------------------------
create or replace function public.teacher_finance_summary(p_teacher_code text)
returns table (
  pending_total numeric, paid_total numeric,
  total_earned numeric, pending_count integer, paid_count integer
)
language sql
security definer
set search_path = public
as $$
  select
    coalesce(sum(amount) filter (where status = 'pending'), 0),
    coalesce(sum(amount) filter (where status = 'paid'), 0),
    coalesce(sum(amount) filter (where status in ('pending', 'paid')), 0),
    count(*) filter (where status = 'pending')::integer,
    count(*) filter (where status = 'paid')::integer
  from public.finance_ledger
  where upper(teacher_code) = upper(p_teacher_code)
    and direction in ('teacher', 'agent');
$$;
grant execute on function public.teacher_finance_summary(text) to anon;

-- ---------------------------------------------------------------------------
-- 5) platform_income_summary — what the platform balance card reads:
--    gross (all paid, non-cancelled booking prices), teacher/referrer
--    shares (from the ledger when present, else computed from the frozen
--    booking values), and NET = gross - shares owed to others.
--    The card must show NET, not gross.
-- ---------------------------------------------------------------------------
create or replace function public.platform_income_summary()
returns table (
  gross_total numeric, shares_total numeric, net_total numeric,
  pending_total numeric, paid_total numeric, bookings_count integer
)
language sql
security definer
set search_path = public
as $$
  with b as (
    select coalesce(sum(price), 0) as gross,
           count(*)::integer as n
    from public.bookings
    where paid and not cancelled
  ),
  l as (
    select
      coalesce(sum(amount) filter (where direction in ('teacher', 'agent')), 0) as shares,
      coalesce(sum(amount) filter (where direction in ('teacher', 'agent') and status = 'pending'), 0) as pend,
      coalesce(sum(amount) filter (where direction in ('teacher', 'agent') and status = 'paid'), 0) as paid_sum
    from public.finance_ledger
    where type in ('subscription', 'transfer', 'referral')
  ),
  fb as (
    -- fallback when the ledger has no rows yet (pre-migration bookings):
    -- shares = frozen teacher share + orig share for first moves
    -- (settings st_teacher, mirroring mkBookingSplit — NOT the frozen
    -- orig_pct, which the client does not use for the split).
    select coalesce(sum(price * teacher_pct / 100), 0)
         + coalesce(sum(case when src = 'moved' and not cancelled
                             then price * (select st_teacher from public.platform_settings where key = 'referral') / 100
                             else 0 end), 0) as shares
    from public.bookings
    where paid and not cancelled
  )
  select
    b.gross,
    case when (select count(*) from public.finance_ledger) > 0 then l.shares else fb.shares end,
    b.gross - (case when (select count(*) from public.finance_ledger) > 0 then l.shares else fb.shares end),
    l.pend, l.paid_sum, b.n
  from b, l, fb;
$$;
grant execute on function public.platform_income_summary() to anon;

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor; on a zero-data site every
-- aggregate is 0 and the split function raises 'booking not found' — both
-- are the expected results until real bookings exist):
--   select * from public.teacher_finance_summary('MK-TEST1');
--   select * from public.platform_income_summary();
--   select * from public.finance_split_for_booking('BK-4005');
-- ---------------------------------------------------------------------------
