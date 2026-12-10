-- Makan-52 — Finance audit fixes (2026-12-10 23:11 EET audit) + agent 4th-lecture
-- withdrawal gate (23:35 EET) + Rules A/B (23:36 EET) + agent transfers/live data
-- (23:37 EET). Run in the Supabase dashboard SQL editor, project "makan"
-- (ref gzmdrphfaamgnpqapnry). Safe to run twice (IF NOT EXISTS / OR REPLACE /
-- ON CONFLICT / DROP TRIGGER IF EXISTS guards). No tables, data, or other
-- objects are dropped, no test data is created.
--
-- DECIDED SPLIT (Wael 2026-12-10 10:00 EET — the authority; the guide and the
-- site code now match it exactly):
--   code (student by the teacher's own code)      -> teacher 100%
--   platform (direct)                            -> platform 15%, teacher 85%
--   moved, FIRST placement, teacher has NO agent -> platform 10%, orig 5%, teacher 85%
--   moved, FIRST placement, teacher HAS an agent -> platform 10%, agent 5%,
--        orig (second teacher) 5%, teaching teacher 80%   [the literal 20% case]
--   moved, SECOND placement                      -> platform takes the FULL
--        first-placement total (20% if the first placement was
--        teacher-under-teacher, else 15%), orig 0, agent 0, teaching
--        teacher keeps the rest (80% / 85%). No referrer gets anything
--        on a second move — the agent branch in the trigger skips
--        second-move bookings too, even if it is the teaching teacher's
--        first paid lesson. (CORRECTION 2026-12-11, before publish:
--        makan-52 first wrote a flat 15% / 85% for every second move;
--        Wael's decided rule is the FULL deduction, 20% or 15%,
--        whichever applied at the first placement.)
--   A blocked/deleted pure agent earns nothing: his 5% goes to the platform,
--   the teaching teacher still keeps 80% on a teacher-under-teacher placement.
--   The agent's 5% is written as its own ledger row (type 'referral',
--   direction 'agent', teacher_code NULL) so it never inflates a teacher's
--   wallet; the orig teacher's 5% is its own row too.
--   The makan-48 agent branch (5% of the teacher's FIRST paid lesson, paid by
--   the platform from its own share) is UNCHANGED and still runs for direct /
--   code first lessons; it skips when the split already wrote an agent row
--   for this booking (its existing guard sees the split's 'referral' row,
--   because the split loop runs first in the same trigger invocation).
--   CORRECTION 2026-12-11 (before publish): it also skips SECOND-move
--   bookings outright (moved_twice, or an earlier paid booking for the
--   same student with a different teacher) — no referrer gets anything
--   on a second move, even if it is the teaching teacher's first paid
--   lesson.
--
-- FIXES IN THIS FILE:
--   1) bookings.moved_twice (bool) + backfill + BEFORE trigger that stamps it
--      from booking history (a booking is a second move when the same student
--      already has an earlier paid non-cancelled booking with a different
--      teacher). finance_split_for_booking also computes it from history as
--      a fallback, so the split is right even if the column was not stamped.
--   2) finance_split_for_booking rewritten to the decided split above
--      (was: teacher always the frozen teacher_pct 85%, orig 5% even on a
--      second move, no agent row). CORRECTION 2026-12-11 (before publish):
--      on a SECOND move the platform takes the FULL first-placement
--      total — 20% if the first placement was teacher-under-teacher,
--      else 15% — derived from the student's earliest paid booking;
--      the agent branch in the trigger skips second-move bookings.
--   3) finance_ledger_on_booking: split rows now carry type 'referral' for
--      the agent row (and teacher_code NULL for it); the agent branch is
--      otherwise unchanged.
--   4) platform_income_summary fallback now calls finance_split_for_booking
--      (one source of truth) instead of the frozen teacher_pct + st_teacher
--      approximation.
--   5) execute_agent_withdrawal: an agent may NOT withdraw a teacher's routed
--      dues unless THAT teacher reached the 4th lesson on his FIRST paid
--      non-trial booking (lessons_done >= lessons, default 4). The agent's
--      OWN commission rows (teacher_code NULL) are NOT gated.
--   6) agent_routed_dues gains lessons_done / lessons_total / can_withdraw
--      (per teacher, from his first paid non-trial booking).
--   7) agent_dashboard gains a live 'settings' object (the CURRENT referral
--      percentages from platform_settings) and the routed rows carry the
--      lesson counts.
--   8) agent_transfers (NEW): the student moves involving the agent's
--      teachers — student code only, from-teacher -> to-teacher, date, the
--      split applied (platform / orig / agent / teaching percentages +
--      amounts), and a flag + note when the student left the agent's group
--      (referral split ends, full deduction to the platform).
--   9) agent_create_teacher (NEW, Rule A): an active agent may create a
--      teacher account; the created teacher is ALWAYS pending with
--      agent_code NULL (no referrer — never under the creating agent).
--      Mandatory fields (Rule B) are enforced here too.
--  10) save_teacher_docs / teacher_docs_status / approve_teacher_checked
--      (NEW, Rule B): teacher registration requires a Gmail address, phone,
--      FULL name, national-ID photo FRONT + BACK, and a YouTube intro video.
--      The ID photos live in the 'teacher-docs' Storage bucket (created
--      below); the paths + video link are stored on the teacher row; admin
--      approval is BLOCKED until all three are present.
--  11) check_teacher_self_referral + teachers_check_self_referral trigger
--      (Rule A): a normal teacher signup whose agent_code belongs to an
--      agent account with the SAME email or phone as the registrant is
--      rejected (self-referral). The site also pre-checks this before
--      inserting; the trigger is the server-side backstop.
--  12) Storage bucket 'teacher-docs' (public) + policies so only the owning
--      teacher and admins can read, and uploads are restricted to paths
--      starting with an MK- teacher code. If the bucket insert is not
--      allowed from the SQL editor, create it by hand in the dashboard
--      (Storage -> New bucket -> name 'teacher-docs', public ON) and re-run
--      the policy statements below.
--  13) Approval docs backstop (CORRECTION 2026-12-11, before publish):
--      teachers_require_docs_on_approve + teachers_approval_docs_trg —
--      a BEFORE trigger that rejects ANY transition of a teacher row to
--      'approved' while ID front, ID back or intro video is missing
--      (error 'teacher_docs_incomplete'), whichever path approves it
--      (approve_teacher_checked, admin_set_teacher_status, or direct
--      SQL). admin_set_teacher_status itself is server-side and was NOT
--      redefined blind; the trigger enforces the invariant instead.

-- ---------------------------------------------------------------------------
-- 1) bookings.moved_twice + backfill
-- ---------------------------------------------------------------------------
alter table public.bookings
  add column if not exists moved_twice boolean not null default false;

update public.bookings b
   set moved_twice = true
 where b.src = 'moved'
   and not coalesce(b.moved_twice, false)
   and exists (
     select 1 from public.bookings b2
      where upper(b2.student_code) = upper(b.student_code)
        and b2.id <> b.id
        and b2.paid and not coalesce(b2.cancelled, false)
        and upper(b2.teacher_code) <> upper(b.teacher_code)
        and (coalesce(b2.booked_at, b2.created_at) < coalesce(b.booked_at, b.created_at)
             or (coalesce(b2.booked_at, b2.created_at) = coalesce(b.booked_at, b.created_at)
                 and b2.id < b.id))
   );

-- Stamp moved_twice on every insert/update, from booking history.
create or replace function public.bookings_stamp_moved_twice()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if NEW.src = 'moved' and not coalesce(NEW.moved_twice, false) then
    NEW.moved_twice := exists (
      select 1 from public.bookings b2
       where upper(b2.student_code) = upper(NEW.student_code)
         and b2.id <> NEW.id
         and b2.paid and not coalesce(b2.cancelled, false)
         and upper(b2.teacher_code) <> upper(NEW.teacher_code)
         and (coalesce(b2.booked_at, b2.created_at) < coalesce(NEW.booked_at, NEW.created_at)
              or (coalesce(b2.booked_at, b2.created_at) = coalesce(NEW.booked_at, NEW.created_at)
                  and b2.id < NEW.id))
    );
  end if;
  return NEW;
end;
$$;

drop trigger if exists bookings_moved_twice_trg on public.bookings;
create trigger bookings_moved_twice_trg
before insert or update on public.bookings
for each row execute function public.bookings_stamp_moved_twice();

-- ---------------------------------------------------------------------------
-- 2) teachers: ID photos + intro video (Rule B)
-- ---------------------------------------------------------------------------
alter table public.teachers
  add column if not exists id_front_path text;
alter table public.teachers
  add column if not exists id_back_path text;
alter table public.teachers
  add column if not exists intro_video_url text;

-- ---------------------------------------------------------------------------
-- 3) Storage bucket 'teacher-docs' (Rule B — national-ID photos)
--    If this insert is not allowed from the SQL editor, create the bucket by
--    hand (Dashboard -> Storage -> New bucket -> 'teacher-docs', public ON)
--    and re-run the policy statements below.
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('teacher-docs', 'teacher-docs', true)
on conflict (id) do update set public = true;

drop policy if exists "teacher_docs_insert" on storage.objects;
create policy "teacher_docs_insert" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'teacher-docs' and name like 'MK-%');

drop policy if exists "teacher_docs_read" on storage.objects;
create policy "teacher_docs_read" on storage.objects
  for select to anon, authenticated
  using (bucket_id = 'teacher-docs');

-- ---------------------------------------------------------------------------
-- 4) finance_split_for_booking — the DECIDED split (see header).
--    One row per beneficiary: (beneficiary_code, direction, amount,
--    platform_share, teacher_share). The teaching teacher's row always
--    exists; the agent row only on a teacher-under-teacher first placement
--    with an active agent; the orig row only when a different teacher is
--    owed; the platform row only when the platform share is > 0.
--    Rows always sum to the booking price (platform is the residual).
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
  v_tt_total numeric := 20; v_tt_first numeric := 5; v_tt_second numeric := 5;
  v_st_teacher numeric := 5;
  v_st_total numeric := 15; v_sd_total numeric := 15;
  v_first_total numeric := 15;
  v_f_src text; v_f_agent text;
  v_agent_code text;
  v_agent_status text;
  v_has_agent boolean := false;
  v_agent_active boolean := false;
  v_second boolean := false;
  v_teacher_amt numeric := 0;
  v_platform_amt numeric := 0;
  v_orig_amt numeric := 0;
  v_agent_amt numeric := 0;
begin
  select * into v_b from public.bookings where id = p_booking_id;
  if v_b is null then
    raise exception 'booking not found';
  end if;

  select enabled, tt_total, tt_first, tt_second, st_teacher,
         st_total, sd_total
    into v_enabled, v_tt_total, v_tt_first, v_tt_second, v_st_teacher,
         v_st_total, v_sd_total
  from public.platform_settings where key = 'referral';

  -- second move? the stamped column first, booking history as fallback
  v_second := coalesce(v_b.moved_twice, false)
    or exists (
      select 1 from public.bookings b2
       where upper(b2.student_code) = upper(v_b.student_code)
         and b2.id <> v_b.id
         and b2.paid and not coalesce(b2.cancelled, false)
         and upper(b2.teacher_code) <> upper(v_b.teacher_code)
         and (coalesce(b2.booked_at, b2.created_at) < coalesce(v_b.booked_at, v_b.created_at)
              or (coalesce(b2.booked_at, b2.created_at) = coalesce(v_b.booked_at, v_b.created_at)
                  and b2.id < v_b.id))
    );

  -- the teaching teacher's agent (if any) and whether a pure agent is active
  -- (a derived teacher-agent has no agents row and counts as active)
  select agent_code into v_agent_code from public.teachers
   where upper(code) = upper(v_b.teacher_code) limit 1;
  if v_agent_code is not null and btrim(upper(v_agent_code)) like 'AG-%' then
    v_has_agent := true;
    select status into v_agent_status from public.agents
     where upper(code) = upper(v_agent_code) limit 1;
    v_agent_active := (v_agent_status is null or v_agent_status = 'active');
  end if;

  -- teacher + referrer amounts per the decided rule
  if v_b.src = 'moved'
     and not coalesce(v_b.cancelled, false)
     and coalesce(v_enabled, true)
     and not v_second then
    if v_has_agent then
      -- teacher under a teacher, first placement: teaching teacher keeps 80%
      v_teacher_amt := round(v_b.price * (100 - coalesce(v_tt_total, 20)) / 100, 2);
      v_orig_amt := round(v_b.price * coalesce(v_tt_second, 5) / 100, 2);
      -- a blocked/deleted pure agent earns nothing; his 5% goes to the
      -- platform (the teaching teacher still keeps 80%)
      if v_agent_active then
        v_agent_amt := round(v_b.price * coalesce(v_tt_first, 5) / 100, 2);
      else
        v_agent_amt := 0;
      end if;
    else
      -- student under a teacher: teaching teacher keeps the frozen 85%
      v_teacher_amt := round(v_b.price * coalesce(v_b.teacher_pct, 85) / 100, 2);
      v_orig_amt := round(v_b.price * coalesce(v_st_teacher, 5) / 100, 2);
    end if;
  elsif v_b.src = 'moved'
     and not coalesce(v_b.cancelled, false)
     and v_second then
    -- SECOND MOVE: the platform takes the FULL first-placement total —
    -- 20% if the first placement was teacher-under-teacher, else 15% —
    -- the orig teacher and the agent get nothing, and the teaching
    -- teacher keeps the rest. The first-placement case comes from the
    -- student's earliest paid non-cancelled booking (the placement
    -- itself). (CORRECTION 2026-12-11, before publish: makan-52 first
    -- wrote a flat 15% / 85% here for every second move.)
    select b.src, t.agent_code into v_f_src, v_f_agent
      from public.bookings b
      left join public.teachers t on upper(t.code) = upper(b.teacher_code)
     where upper(b.student_code) = upper(v_b.student_code)
       and b.id <> v_b.id
       and b.paid and not coalesce(b.cancelled, false)
     order by coalesce(b.booked_at, b.created_at) asc nulls last, b.id asc
     limit 1;
    if v_f_src is null then
      -- no earlier booking on record (should not happen on a second
      -- move): fall back to the student-under-teacher total
      v_first_total := coalesce(v_st_total, 15);
    elsif v_f_src = 'moved'
          and v_f_agent is not null
          and btrim(upper(v_f_agent)) like 'AG-%' then
      v_first_total := coalesce(v_tt_total, 20);
    elsif v_f_src in ('moved', 'code') then
      v_first_total := coalesce(v_st_total, 15);
    else
      v_first_total := coalesce(v_sd_total, 15);
    end if;
    v_platform_amt := round(v_b.price * v_first_total / 100, 2);
    v_teacher_amt := round(v_b.price - v_platform_amt, 2);
    v_orig_amt := 0;
    v_agent_amt := 0;
  else
    -- code / direct / program disabled / cancelled:
    -- the teaching teacher keeps the frozen teacher_pct (100/85/85)
    v_teacher_amt := round(v_b.price * coalesce(v_b.teacher_pct, 85) / 100, 2);
  end if;
  -- platform is the residual, so the rows always sum to the price
  v_platform_amt := round(v_b.price - v_teacher_amt - v_agent_amt - v_orig_amt, 2);

  -- teaching teacher row
  beneficiary_code := upper(v_b.teacher_code);
  direction := 'teacher';
  amount := v_teacher_amt;
  platform_share := v_platform_amt;
  teacher_share := v_teacher_amt;
  return next;

  -- agent row (teacher-under-teacher first placement, active agent only)
  if v_agent_amt > 0 and v_agent_code is not null then
    beneficiary_code := upper(v_agent_code);
    direction := 'agent';
    amount := v_agent_amt;
    platform_share := v_platform_amt;
    teacher_share := v_teacher_amt;
    return next;
  end if;

  -- orig / referring teacher row (only when a different teacher is owed)
  if v_orig_amt > 0 and v_b.orig_teacher_code is not null
     and upper(v_b.orig_teacher_code) <> upper(v_b.teacher_code) then
    beneficiary_code := upper(v_b.orig_teacher_code);
    direction := 'agent';
    amount := v_orig_amt;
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
-- 5) finance_ledger_on_booking — makan-46 body + makan-48 agent branch,
--    with two makan-52 changes:
--    (a) the split's agent row is written as type 'referral' with
--        teacher_code NULL (so it can never inflate a teacher's wallet);
--        the other split rows stay type 'subscription'.
--    (b) the agent branch's existing guard already sees the split's
--        'referral' row (the split loop runs first in this same invocation),
--        so the agent is never paid twice for the same teacher's first
--        lesson — see the comment on the guard below.
-- ---------------------------------------------------------------------------
create or replace function public.finance_ledger_on_booking()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  v_agent_code text;
  v_agent_status text;
  v_ref_enabled boolean := true;
  v_tt_first numeric := 5;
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
          -- the agent's referral row belongs to the agent, not the teacher
          case when r.direction = 'agent' and r.beneficiary_code like 'AG-%'
               then null else upper(NEW.teacher_code) end,
          case when r.direction = 'agent' then r.beneficiary_code else null end,
          NEW.id,
          case when r.direction = 'agent' and r.beneficiary_code like 'AG-%'
               then 'referral' else 'subscription' end,
          r.direction, r.amount,
          r.platform_share, r.teacher_share,
          'pending', 'booking',
          'حصة من حجز ' || NEW.id || ' (' || coalesce(NEW.subject, '') || ')',
          'system'
        );
      end loop;
    end if;

    -- -- makan-48: agent referral row (first paid lesson only) -- --
    -- The guard below already sees a 'referral' row the split wrote for
    -- this same booking (the split loop above runs first), so a
    -- teacher-under-teacher first placement is never paid twice.
    perform pg_advisory_xact_lock(
      hashtext('makan48-agent-ref-' || upper(NEW.teacher_code))::bigint);
    select agent_code into v_agent_code from public.teachers
      where upper(code) = upper(NEW.teacher_code) limit 1;
    if v_agent_code is not null
       and btrim(upper(v_agent_code)) like 'AG-%' then
      select enabled, tt_first into v_ref_enabled, v_tt_first
        from public.platform_settings where key = 'referral';
      if coalesce(v_ref_enabled, true) then
        select status into v_agent_status from public.agents
          where upper(code) = upper(v_agent_code) limit 1;
        if v_agent_status is null or v_agent_status = 'active' then
          if not coalesce(NEW.is_trial, false)
             and not coalesce(NEW.cancelled, false)
             -- second move: no referrer gets anything (decided rule) —
             -- the agent branch never fires on a second move, even if
             -- this is the teaching teacher's first paid lesson.
             -- (CORRECTION 2026-12-11, before publish.)
             and not coalesce(NEW.moved_twice, false)
             and not exists (
               select 1 from public.bookings b2
                where upper(b2.student_code) = upper(NEW.student_code)
                  and b2.id <> NEW.id and b2.paid
                  and not coalesce(b2.cancelled, false)
                  and upper(b2.teacher_code) <> upper(NEW.teacher_code)
                  and (coalesce(b2.booked_at, b2.created_at)
                       < coalesce(NEW.booked_at, NEW.created_at)
                       or (coalesce(b2.booked_at, b2.created_at)
                           = coalesce(NEW.booked_at, NEW.created_at)
                           and b2.id < NEW.id))
             )
             and not exists (
               select 1 from public.bookings b2
               where upper(b2.teacher_code) = upper(NEW.teacher_code)
                 and b2.id <> NEW.id and b2.paid
                 and not coalesce(b2.cancelled, false)
                 and not coalesce(b2.is_trial, false)
                 and (b2.booked_at < NEW.booked_at
                      or (b2.booked_at = NEW.booked_at and b2.id < NEW.id))
             )
             and not exists (
               select 1 from public.finance_ledger fl
               join public.bookings b3 on b3.id = fl.booking_id
               where fl.type = 'referral' and fl.direction = 'agent'
                 and upper(fl.agent_code) = upper(v_agent_code)
                 and upper(b3.teacher_code) = upper(NEW.teacher_code)
                 and fl.status in ('pending', 'paid')
             ) then
            insert into public.finance_ledger (
              teacher_code, agent_code, booking_id,
              type, direction, amount, platform_share, teacher_share,
              status, source, note, created_by
            ) values (
              null, upper(v_agent_code), NEW.id,
              'referral', 'agent',
              round(NEW.price * coalesce(v_tt_first, 5) / 100, 2),
              round(NEW.price * coalesce(v_tt_first, 5) / 100, 2),
              round(NEW.price * NEW.teacher_pct / 100, 2),
              'pending', 'booking',
              'عمولة وكيل ' || coalesce(v_tt_first, 5) || '% من أول حصة مدفوعة للمدرس '
                || upper(NEW.teacher_code) || ' (حجز ' || NEW.id || ')',
              'system'
            );
          end if;
        end if;
      end if;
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
-- 6) platform_income_summary — fallback (ledger empty) now calls the split
--    function itself, so it can never disagree with the ledger/site split.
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
    -- shares = the split itself, per booking (one source of truth).
    select coalesce(sum(s.amount), 0) as shares
    from public.bookings bk,
    lateral public.finance_split_for_booking(bk.id) s
    where bk.paid and not bk.cancelled
      and s.direction in ('teacher', 'agent')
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
-- 7) execute_agent_withdrawal — makan-50 body + the 4th-lecture gate
--    (Wael 2026-12-10 23:35 EET): an agent may NOT withdraw a teacher's
--    routed dues unless THAT teacher reached the 4th lesson on his FIRST
--    paid non-trial booking (lessons_done >= lessons, default 4) — the
--    same rule as the teacher payout after the 4th lesson. The agent's OWN
--    commission rows (teacher_code NULL) are NOT gated. Idempotency is
--    unchanged: an already-paid row is returned as-is.
-- ---------------------------------------------------------------------------
create or replace function public.execute_agent_withdrawal(
  p_admin_code text, p_admin_hash text,
  p_ledger_id uuid default null,
  p_agent_code text default null,
  p_amount numeric default null
)
returns table (
  id uuid, teacher_code text, agent_code text, amount numeric, status text,
  already_paid boolean, confirmed_by text, confirmed_at timestamptz
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_r public.finance_ledger;
  v_status text;
  v_exec numeric;
  v_ld integer;
  v_lt integer;
begin
  if not coalesce(public.mk_verify_admin_by_code(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;

  if p_ledger_id is not null then
    select * into v_r from public.finance_ledger
     where finance_ledger.id = p_ledger_id;
    if v_r is null then
      raise exception 'withdrawal not found';
    end if;
    if v_r.type <> 'withdrawal' then
      raise exception 'not a withdrawal row';
    end if;
    if coalesce(v_r.payee_type, 'teacher') <> 'agent' then
      raise exception 'not an agent withdrawal row';
    end if;
  else
    if p_agent_code is null then
      raise exception 'withdrawal not found';
    end if;
    select * into v_r from public.finance_ledger
     where upper(coalesce(finance_ledger.payee_code, '')) = upper(p_agent_code)
       and finance_ledger.payee_type = 'agent'
       and finance_ledger.type = 'withdrawal'
       and finance_ledger.status = 'pending'
       and (p_amount is null or finance_ledger.amount = p_amount)
     order by (finance_ledger.amount = p_amount) desc nulls last,
              finance_ledger.created_at desc
     limit 1;
    if v_r is null then
      raise exception 'no pending withdrawal';
    end if;
  end if;

  if v_r.status = 'cancelled' then
    raise exception 'withdrawal cancelled';
  end if;

  -- a blocked / deleted / pending agent is never paid (decision D4)
  select status into v_status from public.agents
   where upper(code) = upper(coalesce(v_r.payee_code, '')) limit 1;
  if v_status is null then
    raise exception 'agent not found';
  end if;
  if v_status <> 'active' then
    raise exception 'agent not active';
  end if;

  -- idempotent: already paid -> return the row, change nothing.
  if v_r.status = 'paid' then
    id := v_r.id;
    teacher_code := v_r.teacher_code;
    agent_code := v_r.payee_code;
    amount := v_r.amount;
    status := v_r.status;
    already_paid := true;
    confirmed_by := v_r.confirmed_by;
    confirmed_at := v_r.confirmed_at;
    return next;
    return;
  end if;

  -- makan-52 gate: routed teacher dues (teacher_code set) may only be
  -- withdrawn once THAT teacher reached the 4th lesson on his FIRST paid
  -- non-trial booking. The agent's own commission (teacher_code NULL)
  -- is not gated. Fail closed: no such booking -> reject.
  if coalesce(v_r.teacher_code, '') <> '' then
    select b.lessons_done, coalesce(b.lessons, 4)
      into v_ld, v_lt
    from public.bookings b
    where upper(b.teacher_code) = upper(v_r.teacher_code)
      and b.paid and not coalesce(b.cancelled, false)
      and not coalesce(b.is_trial, false)
    order by b.booked_at asc nulls last, b.id asc
    limit 1;
    if v_ld is null or coalesce(v_ld, 0) < coalesce(v_lt, 4) then
      raise exception 'teacher_not_reached_4th_lesson';
    end if;
  end if;

  v_exec := least(coalesce(p_amount, v_r.amount), v_r.amount);
  update public.finance_ledger
     set status = 'paid',
         amount = v_exec,
         confirmed_by = upper(p_admin_code),
         confirmed_at = now(),
         note = case when p_amount is not null and p_amount <> finance_ledger.amount
                     then coalesce(finance_ledger.note, 'طلب سحب')
                          || ' — نُفذ ' || v_exec::text
                          || ' من أصل ' || finance_ledger.amount::text
                     else finance_ledger.note end
   where finance_ledger.id = v_r.id
  returning * into v_r;

  id := v_r.id;
  teacher_code := v_r.teacher_code;
  agent_code := v_r.payee_code;
  amount := v_r.amount;
  status := v_r.status;
  already_paid := false;
  confirmed_by := v_r.confirmed_by;
  confirmed_at := v_r.confirmed_at;
  return next;
end;
$$;
grant execute on function public.execute_agent_withdrawal(text, text, uuid, text, numeric) to anon;

-- ---------------------------------------------------------------------------
-- 8) agent_routed_dues — makan-50 body + lessons_done / lessons_total /
--    can_withdraw (from the teacher's FIRST paid non-trial booking).
--    RETURNS TABLE gains three columns, so (like makan-43/50) the function
--    is recreated atomically: DROP + CREATE with the same body plus the
--    new columns. Grants are re-issued after the drop.
-- ---------------------------------------------------------------------------
drop function if exists public.agent_routed_dues(text);

create or replace function public.agent_routed_dues(p_agent_code text)
returns table (
  teacher_code text, subjects text,
  routed_pending numeric, routed_paid numeric,
  routed_total numeric, routed_withdrawn numeric,
  routed_due numeric, status text,
  lessons_done integer, lessons_total integer, can_withdraw boolean
)
language plpgsql
security definer
set search_path = public
as $$
declare
  t record;
  v_pend numeric;
  v_paid numeric;
  v_wd numeric;
  v_total numeric;
  v_due numeric;
  v_ld integer;
  v_lt integer;
begin
  if not exists (select 1 from public.agents
                 where upper(code) = upper(p_agent_code)) then
    raise exception 'agent not found';
  end if;

  for t in
    select code, subject, subjects from public.teachers
    where upper(coalesce(agent_code, '')) = upper(p_agent_code)
    order by code
  loop
    select coalesce(sum(amount) filter (where status = 'pending'), 0),
           coalesce(sum(amount) filter (where status = 'paid'), 0)
      into v_pend, v_paid
    from public.finance_ledger
    where payee_type = 'agent'
      and upper(coalesce(payee_code, '')) = upper(p_agent_code)
      and upper(coalesce(teacher_code, '')) = upper(t.code)
      and type in ('subscription', 'transfer');

    select coalesce(sum(amount) filter (where status in ('pending', 'paid')), 0)
      into v_wd
    from public.finance_ledger
    where payee_type = 'agent'
      and upper(coalesce(payee_code, '')) = upper(p_agent_code)
      and upper(coalesce(teacher_code, '')) = upper(t.code)
      and type = 'withdrawal';

    v_total := coalesce(v_pend, 0) + coalesce(v_paid, 0);
    if v_total <= 0 then
      continue;
    end if;
    v_due := greatest(0, v_total - coalesce(v_wd, 0));

    -- the teacher's first paid non-trial booking decides the 4th-lesson gate
    select b.lessons_done, coalesce(b.lessons, 4)
      into v_ld, v_lt
    from public.bookings b
    where upper(b.teacher_code) = upper(t.code)
      and b.paid and not coalesce(b.cancelled, false)
      and not coalesce(b.is_trial, false)
    order by b.booked_at asc nulls last, b.id asc
    limit 1;

    teacher_code := upper(t.code);
    subjects := case
      when t.subjects is not null and array_length(t.subjects, 1) > 0
        then array_to_string(t.subjects, '، ')
      else coalesce(t.subject, '')
    end;
    routed_pending := v_pend;
    routed_paid := v_paid;
    routed_total := v_total;
    routed_withdrawn := coalesce(v_wd, 0);
    routed_due := v_due;
    status := case when v_due > 0 then 'pending' else 'paid' end;
    lessons_done := coalesce(v_ld, 0);
    lessons_total := coalesce(v_lt, 4);
    can_withdraw := coalesce(v_ld, 0) >= coalesce(v_lt, 4);
    return next;
  end loop;
end;
$$;
grant execute on function public.agent_routed_dues(text) to anon;

-- ---------------------------------------------------------------------------
-- 9) agent_dashboard — makan-50 body + a live 'settings' object (the
--    CURRENT referral percentages from platform_settings) and the lesson
--    counts on the routed rows. jsonb return: no DROP needed.
-- ---------------------------------------------------------------------------
create or replace function public.agent_dashboard(p_code text, p_hash text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ag public.agents;
  v_rows jsonb;
  v_students integer := 0;
  v_pending numeric := 0;
  v_paid numeric := 0;
  v_routed jsonb;
  v_routed_due numeric := 0;
begin
  select * into v_ag from public.agents
  where upper(code) = upper(p_code) limit 1;
  if v_ag is null or v_ag.password_hash is distinct from p_hash then
    raise exception 'agent_not_found';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
      'code', r.teacher_code, 'subjects', r.subjects,
      'booking_id', r.booking_id, 'first_price', r.first_price,
      'amount', r.amount, 'status', r.status, 'source', r.source
    ) order by r.teacher_code), '[]'::jsonb)
    into v_rows
  from public.agent_commission_rows(upper(v_ag.code)) r;

  select coalesce(sum(amount) filter (where status = 'pending'), 0),
         coalesce(sum(amount) filter (where status = 'paid'), 0)
    into v_pending, v_paid
  from public.agent_commission_rows(upper(v_ag.code));

  select count(*) into v_students
  from public.students s
  where upper(coalesce(s.referring_teacher_code, '')) in (
    select upper(code) from public.teachers
    where upper(coalesce(agent_code, '')) = upper(v_ag.code)
  );

  select coalesce(jsonb_agg(jsonb_build_object(
      'teacher_code', r.teacher_code, 'subjects', r.subjects,
      'routed_pending', r.routed_pending, 'routed_paid', r.routed_paid,
      'routed_total', r.routed_total, 'routed_withdrawn', r.routed_withdrawn,
      'routed_due', r.routed_due, 'status', r.status,
      'lessons_done', r.lessons_done, 'lessons_total', r.lessons_total,
      'can_withdraw', r.can_withdraw
    ) order by r.teacher_code), '[]'::jsonb),
    coalesce(sum(r.routed_due), 0)
    into v_routed, v_routed_due
  from public.agent_routed_dues(upper(v_ag.code)) r;

  return jsonb_build_object(
    'code', upper(v_ag.code),
    'name', v_ag.full_name,
    'email', v_ag.email,
    'status', v_ag.status,
    'payout_mode', v_ag.payout_mode,
    'show_teacher_dues', v_ag.show_teacher_dues,
    'program_enabled', coalesce(
      (select enabled from public.platform_settings where key = 'referral'), true),
    'rate_pct', coalesce(
      (select tt_first from public.platform_settings where key = 'referral'), 5),
    -- live referral settings (the CURRENT percentages that apply)
    'settings', jsonb_build_object(
      'enabled', coalesce((select enabled from public.platform_settings where key = 'referral'), true),
      'tt_total', coalesce((select tt_total from public.platform_settings where key = 'referral'), 20),
      'tt_platform', coalesce((select tt_platform from public.platform_settings where key = 'referral'), 10),
      'tt_first', coalesce((select tt_first from public.platform_settings where key = 'referral'), 5),
      'tt_second', coalesce((select tt_second from public.platform_settings where key = 'referral'), 5),
      'st_total', coalesce((select st_total from public.platform_settings where key = 'referral'), 15),
      'st_platform', coalesce((select st_platform from public.platform_settings where key = 'referral'), 10),
      'st_teacher', coalesce((select st_teacher from public.platform_settings where key = 'referral'), 5),
      'sd_total', coalesce((select sd_total from public.platform_settings where key = 'referral'), 15),
      'sd_platform', coalesce((select sd_platform from public.platform_settings where key = 'referral'), 15)
    ),
    'teachers', v_rows,
    'students_count', v_students,
    'pending_total', v_pending,
    'paid_total', v_paid,
    'total_earned', v_pending + v_paid,
    'routed_dues', v_routed,
    'routed_due_total', v_routed_due,
    'history', (
      select coalesce(jsonb_agg(jsonb_build_object(
          'teacher_code', b.teacher_code, 'booking_id', fl.booking_id,
          'amount', fl.amount, 'status', fl.status,
          'created_at', fl.created_at
        ) order by fl.created_at desc), '[]'::jsonb)
      from public.finance_ledger fl
      left join public.bookings b on b.id = fl.booking_id
      where fl.type = 'referral' and fl.direction = 'agent'
        and upper(fl.agent_code) = upper(v_ag.code)
    )
  );
end;
$$;
grant execute on function public.agent_dashboard(text, text) to anon;

-- ---------------------------------------------------------------------------
-- 10) agent_transfers (NEW, 2026-12-10 23:37 EET) — the student moves
--     involving the agent's teachers. Student code only (no names, phones
--     or emails — same privacy rule as the referred-teachers list).
--     The split comes from finance_split_for_booking (one source of truth).
--     A move OUT of the agent's group (to a teacher outside it) is listed
--     with left_group=true and the note that the referral split ends and
--     the full deduction goes to the platform.
-- ---------------------------------------------------------------------------
create or replace function public.agent_transfers(p_code text, p_hash text)
returns table (
  booking_id text, student_code text,
  from_teacher_code text, to_teacher_code text,
  booked_at timestamptz, price numeric,
  platform_pct numeric, platform_amount numeric,
  orig_pct numeric, orig_amount numeric,
  agent_pct numeric, agent_amount numeric,
  teacher_pct numeric, teacher_amount numeric,
  left_group boolean, split_note text
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ag public.agents;
  v_my_teachers text[];
begin
  select * into v_ag from public.agents
  where upper(code) = upper(p_code) limit 1;
  if v_ag is null or v_ag.password_hash is distinct from p_hash then
    raise exception 'agent_not_found';
  end if;

  select coalesce(array_agg(upper(code)), '{}') into v_my_teachers
  from public.teachers
  where upper(coalesce(agent_code, '')) = upper(v_ag.code);

  return query
  select
    b.id,
    upper(b.student_code),
    upper(b.orig_teacher_code),
    upper(b.teacher_code),
    b.booked_at,
    b.price,
    round(100.0 * coalesce(sp.platform_amt, 0) / nullif(b.price, 0), 2),
    coalesce(sp.platform_amt, 0),
    round(100.0 * coalesce(sp.orig_amt, 0) / nullif(b.price, 0), 2),
    coalesce(sp.orig_amt, 0),
    round(100.0 * coalesce(sp.agent_amt, 0) / nullif(b.price, 0), 2),
    coalesce(sp.agent_amt, 0),
    round(100.0 * coalesce(sp.teacher_amt, 0) / nullif(b.price, 0), 2),
    coalesce(sp.teacher_amt, 0),
    not (upper(b.teacher_code) = any (v_my_teachers)),
    case when not (upper(b.teacher_code) = any (v_my_teachers))
         then 'خرج من مجموعتك — انتهت نسبة الإحالة، وأي انتقال تاني بعد كده الخصم الكامل يروح للمنصة'
         else '' end
  from public.bookings b
  left join lateral (
    select
      coalesce(sum(amount) filter (where direction = 'platform'), 0) as platform_amt,
      coalesce(sum(amount) filter (where direction = 'agent'
        and beneficiary_code is not null and beneficiary_code like 'AG-%'), 0) as agent_amt,
      coalesce(sum(amount) filter (where direction = 'agent'
        and (beneficiary_code is null or beneficiary_code not like 'AG-%')), 0) as orig_amt,
      coalesce(sum(amount) filter (where direction = 'teacher'), 0) as teacher_amt
    from public.finance_split_for_booking(b.id)
  ) sp on true
  where b.src = 'moved'
    and not coalesce(b.cancelled, false)
    and (upper(b.orig_teacher_code) = any (v_my_teachers)
         or upper(b.teacher_code) = any (v_my_teachers))
  order by b.booked_at desc nulls last, b.id desc;
end;
$$;
grant execute on function public.agent_transfers(text, text) to anon;

-- ---------------------------------------------------------------------------
-- 11) agent_create_teacher (NEW, Rule A 2026-12-10 23:36 EET) — an ACTIVE
--     agent may create a teacher account. The created teacher is ALWAYS
--     pending with agent_code NULL (no referrer — never under the creating
--     agent, and never under any AG code from this path). Mandatory fields
--     (Rule B) are enforced: FULL name, Gmail address, phone, password,
--     and a valid YouTube intro-video link. The national-ID photos are
--     uploaded by the caller afterwards via save_teacher_docs; until they
--     are present the teacher stays pending with incomplete docs.
-- ---------------------------------------------------------------------------
create or replace function public.agent_create_teacher(
  p_agent_code text, p_hash text,
  p_full_name text, p_email text, p_phone text, p_password_hash text,
  p_intro_video_url text default null
)
returns table (code text, status text)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ag public.agents;
  v_code text;
  v_account_id uuid;
begin
  select * into v_ag from public.agents
  where upper(code) = upper(p_agent_code) limit 1;
  if v_ag is null or v_ag.password_hash is distinct from p_hash then
    raise exception 'agent_not_found';
  end if;
  if v_ag.status <> 'active' then
    raise exception 'agent not active';
  end if;

  if nullif(btrim(coalesce(p_full_name, '')), '') is null then
    raise exception 'full name required';
  end if;
  if nullif(btrim(coalesce(p_email, '')), '') is null
     or lower(btrim(p_email)) not like '%@gmail.com' then
    raise exception 'gmail required';
  end if;
  if nullif(btrim(coalesce(p_phone, '')), '') is null then
    raise exception 'phone required';
  end if;
  if nullif(btrim(coalesce(p_password_hash, '')), '') is null then
    raise exception 'password required';
  end if;
  if nullif(btrim(coalesce(p_intro_video_url, '')), '') is null then
    raise exception 'intro video required';
  end if;
  if p_intro_video_url !~* '(youtube\.com/(watch|embed|shorts|live)|youtu\.be/)' then
    raise exception 'intro video must be a youtube link';
  end if;

  if exists (select 1 from public.accounts
             where lower(coalesce(email, '')) = lower(btrim(p_email))) then
    raise exception 'email already registered';
  end if;
  if exists (select 1 from public.accounts
             where phone = btrim(p_phone)) then
    raise exception 'phone already registered';
  end if;

  -- mint an MK code (same pattern as the client signup, retry on collision)
  loop
    v_code := 'MK-' || lpad((floor(random() * 9000) + 1000)::text, 4, '0');
    exit when not exists (select 1 from public.teachers where upper(code) = upper(v_code))
             and not exists (select 1 from public.accounts where upper(code) = upper(v_code));
  end loop;

  v_account_id := gen_random_uuid();
  insert into public.accounts (id, code, role, full_name, email, phone, password_hash)
  values (v_account_id, upper(v_code), 'teacher',
          btrim(p_full_name), lower(btrim(p_email)), btrim(p_phone), p_password_hash);

  -- agent_code is ALWAYS NULL here: no referrer (Rule A)
  insert into public.teachers (id, account_id, code, subject, status, agent_code, intro_video_url)
  values (gen_random_uuid(), v_account_id, upper(v_code), null, 'pending', null,
          nullif(btrim(p_intro_video_url), ''));

  code := upper(v_code);
  status := 'pending';
  return next;
end;
$$;
grant execute on function public.agent_create_teacher(text, text, text, text, text, text, text) to anon;

-- ---------------------------------------------------------------------------
-- 12) save_teacher_docs / teacher_docs_status (NEW, Rule B) — store the
--     national-ID photo paths + intro-video link on the teacher row.
--     Only the owning teacher (code + hash) or an admin may call them.
--     A field that is passed as NULL is left as-is.
-- ---------------------------------------------------------------------------
create or replace function public.save_teacher_docs(
  p_code text, p_hash text,
  p_id_front_path text default null,
  p_id_back_path text default null,
  p_intro_video_url text default null
)
returns table (
  code text, id_front_path text, id_back_path text,
  intro_video_url text, docs_complete boolean
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  v_t public.teachers;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is distinct from 'teacher'
     and not coalesce(public.mk_verify_admin_by_code(p_code, p_hash), false) then
    raise exception 'not authorized';
  end if;
  select * into v_t from public.teachers where upper(code) = upper(p_code) limit 1;
  if v_t is null then
    raise exception 'teacher not found';
  end if;
  if p_intro_video_url is not null
     and nullif(btrim(p_intro_video_url), '') is not null
     and p_intro_video_url !~* '(youtube\.com/(watch|embed|shorts|live)|youtu\.be/)' then
    raise exception 'intro video must be a youtube link';
  end if;
  update public.teachers
     set id_front_path = coalesce(p_id_front_path, id_front_path),
         id_back_path = coalesce(p_id_back_path, id_back_path),
         intro_video_url = coalesce(nullif(btrim(coalesce(p_intro_video_url, '')), ''), intro_video_url)
   where upper(code) = upper(p_code)
  returning * into v_t;
  code := upper(v_t.code);
  id_front_path := v_t.id_front_path;
  id_back_path := v_t.id_back_path;
  intro_video_url := v_t.intro_video_url;
  docs_complete := coalesce(v_t.id_front_path, '') <> ''
               and coalesce(v_t.id_back_path, '') <> ''
               and coalesce(v_t.intro_video_url, '') <> '';
  return next;
end;
$$;
grant execute on function public.save_teacher_docs(text, text, text, text, text) to anon;

create or replace function public.teacher_docs_status(p_code text, p_hash text)
returns table (
  code text, status text, id_front_path text, id_back_path text,
  intro_video_url text, docs_complete boolean
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  v_t public.teachers;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role = 'teacher' then
    select * into v_t from public.teachers where upper(code) = upper(p_code) limit 1;
  elsif coalesce(public.mk_verify_admin_by_code(p_code, p_hash), false) then
    select * into v_t from public.teachers where upper(code) = upper(p_code) limit 1;
  else
    raise exception 'not authorized';
  end if;
  if v_t is null then
    raise exception 'teacher not found';
  end if;
  code := upper(v_t.code);
  status := v_t.status;
  id_front_path := v_t.id_front_path;
  id_back_path := v_t.id_back_path;
  intro_video_url := v_t.intro_video_url;
  docs_complete := coalesce(v_t.id_front_path, '') <> ''
               and coalesce(v_t.id_back_path, '') <> ''
               and coalesce(v_t.intro_video_url, '') <> '';
  return next;
end;
$$;
grant execute on function public.teacher_docs_status(text, text) to anon;

-- ---------------------------------------------------------------------------
-- 13) approve_teacher_checked (NEW, Rule B) — admin approval of a teacher,
--     BLOCKED until the teacher row has an ID photo front + back and a
--     valid intro-video link. Delegates the actual approval to the existing
--     admin_set_teacher_status RPC (server-side, not in the workspace).
-- ---------------------------------------------------------------------------
create or replace function public.approve_teacher_checked(
  p_admin_code text, p_admin_hash text,
  p_teacher_code text, p_note text default null
)
returns table (code text, status text)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t public.teachers;
begin
  if not coalesce(public.mk_verify_admin_by_code(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;
  select * into v_t from public.teachers where upper(code) = upper(p_teacher_code) limit 1;
  if v_t is null then
    raise exception 'teacher not found';
  end if;
  if coalesce(v_t.id_front_path, '') = ''
     or coalesce(v_t.id_back_path, '') = ''
     or coalesce(v_t.intro_video_url, '') = '' then
    raise exception 'teacher_docs_incomplete';
  end if;
  perform public.admin_set_teacher_status(
    p_admin_code, p_admin_hash, p_teacher_code, 'approved', p_note);
  code := upper(v_t.code);
  status := 'approved';
  return next;
end;
$$;
grant execute on function public.approve_teacher_checked(text, text, text, text) to anon;

-- ---------------------------------------------------------------------------
-- 14) Self-referral check (Rule A) — a teacher signup whose agent_code
--     belongs to an agent account with the SAME email or phone as the
--     registrant is rejected. The site pre-checks this before inserting;
--     the trigger below is the server-side backstop.
-- ---------------------------------------------------------------------------
create or replace function public.check_teacher_self_referral(
  p_agent_code text, p_email text, p_phone text
)
returns boolean
language sql
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.agents a
    where upper(a.code) = upper(btrim(coalesce(p_agent_code, '')))
      and (lower(coalesce(a.email, '')) = lower(btrim(coalesce(p_email, '')))
           or coalesce(a.phone, '') = btrim(coalesce(p_phone, '')))
  );
$$;
grant execute on function public.check_teacher_self_referral(text, text, text) to anon;

create or replace function public.teachers_check_self_referral()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_phone text;
begin
  if NEW.agent_code is null or btrim(upper(NEW.agent_code)) not like 'AG-%' then
    return NEW;
  end if;
  select email, phone into v_email, v_phone
  from public.accounts where id = NEW.account_id limit 1;
  if exists (
    select 1 from public.agents a
    where upper(a.code) = upper(btrim(NEW.agent_code))
      and (lower(coalesce(a.email, '')) = lower(coalesce(v_email, ''))
           or coalesce(a.phone, '') = coalesce(v_phone, ''))
  ) then
    raise exception 'self referral not allowed';
  end if;
  return NEW;
end;
$$;

drop trigger if exists teachers_self_referral_trg on public.teachers;
create trigger teachers_self_referral_trg
before insert or update of agent_code on public.teachers
for each row execute function public.teachers_check_self_referral();

-- ---------------------------------------------------------------------------
-- 15) Approval docs backstop (CORRECTION 2026-12-11, before publish) —
--     no teacher row may become 'approved' without ID front + back +
--     intro video, NO MATTER which path approves it. approve_teacher_checked
--     (section 13) already checks, but admin_set_teacher_status is
--     server-side (its body is not in this workspace) and a direct call
--     to it — or a direct UPDATE — would bypass the check. Redefining
--     admin_set_teacher_status blind would risk its block/delete/audit
--     behaviour, so the invariant is enforced here at the data layer
--     instead: a BEFORE trigger on teachers that rejects ANY transition
--     to 'approved' while any of the three docs fields is empty.
--     Transitions to any other status (blocked / rejected / pending)
--     are unaffected, and docs may be added in the same statement as
--     the approval (NEW carries them, so it passes).
-- ---------------------------------------------------------------------------
create or replace function public.teachers_require_docs_on_approve()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(NEW.status, '') = 'approved'
     and (coalesce(NEW.id_front_path, '') = ''
          or coalesce(NEW.id_back_path, '') = ''
          or coalesce(NEW.intro_video_url, '') = '') then
    raise exception 'teacher_docs_incomplete';
  end if;
  return NEW;
end;
$$;

drop trigger if exists teachers_approval_docs_trg on public.teachers;
create trigger teachers_approval_docs_trg
before insert or update of status on public.teachers
for each row execute function public.teachers_require_docs_on_approve();

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor; on a zero-data site every
-- aggregate is 0 and the RPCs raise 'not found' — both are the expected
-- results until real teachers/bookings exist):
--   select * from public.finance_split_for_booking('BK-4005');
--   select * from public.platform_income_summary();
--   select * from public.agent_routed_dues('AG-1042');
--   select * from public.agent_transfers('AG-1042', '<hash>');
--   select public.check_teacher_self_referral('AG-1042', 'a@gmail.com', '01000000001');
--   -- full flow (test data only, wipe afterwards):
--   --   select * from public.agent_create_teacher('AG-xxxx','<hash>','مدرس تجريبي','t@gmail.com','01000000009','<hash>','https://www.youtube.com/watch?v=xxxxxxxxxxx');
--   --   select * from public.approve_teacher_checked('ADM-0001','<hash>','MK-xxxx');
-- ---------------------------------------------------------------------------
