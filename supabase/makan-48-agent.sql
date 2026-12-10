-- Makan-48 — Agent login tab: pure agents get an account, a login, and a dashboard.
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (IF NOT EXISTS / OR REPLACE guards; no DROP of existing
-- objects; no data deletes).
--
-- WHY: until now an "agent" was only a teacher: the AG code was derived from
-- the teacher's MK code (mkAgentCodeFromTeacher) and the agent panel lived on
-- the teacher page. A pure agent — someone who brings teachers but does not
-- teach — had NO account and NO way to log in. Wael confirmed 2026-12-10:
-- "we definitely need a fourth tab so agents can register."
--
-- SETTLED AGENT RULES (unchanged by this migration):
--   * agent code AG-#### (e.g. AG-1042), visually distinct from teacher
--     MK-#### and direct-student PL-####; no self-referral, no circular
--     referral (enforced client-side at teacher signup, as before);
--   * referral commission starts only from the FIRST PAID lesson of the
--     referred teacher; the trial lesson is excluded (bookings.is_trial,
--     added below; see the note on create_booking);
--   * the agent must stay active/approved — if blocked, his commission
--     stops at once and goes to the platform;
--   * deleting an agent does NOT delete his teachers/students — only his
--     commission stops; amounts already settled stay as recorded.
--   * referral splits are NOT changed here (teacher-under-teacher 20%:
--     platform 10 / first teacher 5 / second teacher 5; student-under-
--     teacher 15%: platform 10 / teacher 5; direct student 15% platform).
--
-- COMMISSION ECONOMICS — the one judgment call in this file, read before
-- running it: the live split (mkBookingSplit / finance_split_for_booking)
-- already totals 100% of the booking price (teacher 85% + platform 10% +
-- orig teacher 5% on a first move; teacher 100% on a same-teacher code
-- booking; teacher 85% + platform 15% direct). The agent's 5% (tt_first,
-- read live from platform_settings) is therefore paid by the PLATFORM out
-- of its own share — the teaching teacher's split is NOT touched (the
-- task forbids changing the live split). On a first-move booking the
-- platform's net is 10% - 5% = 5%; on a same-teacher code booking the
-- platform pays 5% out of pocket as an acquisition cost. The ledger
-- records the agent row with platform_share = amount, so
-- platform_income_summary counts it as a share owed and net income
-- already reflects it. If Wael instead wants the teaching teacher to
-- keep 80% on the first lesson (the decided 20% case, literally), that
-- is a split change for a later batch — not this one.
--
-- WHERE THE COMMISSION LIVES: the booking trigger below writes ONE
-- finance_ledger row per referred teacher (type 'referral',
-- direction 'agent', agent_code = the AG code, teacher_code NULL — the
-- row is owed to the agent, not to the teacher, so it can never inflate
-- a teacher's wallet in teacher_finance_summary; the teacher is reached
-- through the row's booking_id). The row flips pending -> paid when the
-- booking settles and pending -> cancelled when the booking is cancelled,
-- by the existing trigger branches (they filter on booking_id only).
-- agent_dashboard reads the ledger row when one exists and otherwise
-- computes the same 5% from the frozen booking values (first paid
-- non-trial booking of the referred teacher) — the same ledger-or-
-- fallback pattern as platform_income_summary. That fallback also covers
-- teachers whose first lesson was paid BEFORE this migration ran (the
-- trigger never fired for them) and agents re-activated after a block
-- (their cancelled row stays cancelled in history; the fallback shows
-- the commission as pending again from activation time).
--
-- TRIAL EXCLUSION: bookings.is_trial is added below and honoured by the
-- trigger and by agent_commission_rows. create_booking is NOT touched
-- here: its live body (with the orig_pct freeze) is not in the workspace,
-- and reconstructing it risks clobbering that logic. Until create_booking
-- accepts a trial flag, no booking is marked as a trial and the first
-- paid booking counts — the same client-side-only exclusion the ratings
-- RPC already has. Wiring the flag is a small follow-up once the live
-- create_booking definition is captured.

-- ---------------------------------------------------------------------------
-- 0) bookings.is_trial — additive flag; defaults to false (no behaviour
--    change for existing bookings or flows).
-- ---------------------------------------------------------------------------
alter table public.bookings
  add column if not exists is_trial boolean not null default false;

-- ---------------------------------------------------------------------------
-- 1) agents — pure agents. code is the natural PK (AG-####).
--    RLS on, NO anon policy (deny-by-default, like the Phase 2 tables and
--    audit_log): all access is via the SECURITY DEFINER RPCs below.
-- ---------------------------------------------------------------------------
create table if not exists public.agents (
  code          text primary key,
  email         text not null unique,
  phone         text not null unique,
  full_name     text not null,
  password_hash text not null,
  status        text not null default 'pending'
                check (status in ('pending', 'active', 'blocked', 'deleted')),
  created_at    timestamptz not null default now()
);

alter table public.agents enable row level security;

create index if not exists agents_email_idx on public.agents (lower(email));
create index if not exists agents_status_idx on public.agents (status, created_at desc);

-- ---------------------------------------------------------------------------
-- 2) mk_generate_agent_code — server-side AG code generation, mirroring
--    the client Dt(): "AG-" + a random number in 1300..9999 (the same
--    number space as teacher MK codes, because a teacher-agent's AG code
--    is AG- + his MK digits). A candidate is accepted only if it
--    collides with NEITHER an existing agents code NOR a teacher's
--    derived AG code (AG- + MK digits) — so a pure agent can never be
--    assigned a code that already belongs to a teacher-agent, and AG
--    codes never collide with MK-/PL- codes (different prefixes anyway).
-- ---------------------------------------------------------------------------
create or replace function public.mk_generate_agent_code()
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n int;
  v_code text;
begin
  for i in 1..20 loop
    v_n := 1300 + floor(random() * 8700)::int;
    v_code := 'AG-' || v_n::text;
    if not exists (select 1 from public.agents where upper(code) = v_code)
       and not exists (select 1 from public.teachers where upper(code) = 'MK-' || v_n::text) then
      return v_code;
    end if;
  end loop;
  raise exception 'could not generate agent code';
end;
$$;
grant execute on function public.mk_generate_agent_code() to anon;

-- ---------------------------------------------------------------------------
-- 3) signup_agent — creates a pure-agent account (status pending: the
--    agent waits for admin approval before he can log in and earn).
--    Duplicate email / phone are rejected with a clear error. The AG code
--    is generated server-side; the caller never picks it (so a double
--    assignment can never happen: the code is minted inside this one
--    transaction, collision-checked, and stored as the row's PK).
-- ---------------------------------------------------------------------------
create or replace function public.signup_agent(
  p_email text, p_phone text, p_full_name text, p_hash text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_phone text := btrim(coalesce(p_phone, ''));
  v_name  text := btrim(coalesce(p_full_name, ''));
  v_code  text;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'invalid email';
  end if;
  if length(v_name) < 3 then
    raise exception 'invalid name';
  end if;
  if length(v_phone) = 0 then
    raise exception 'phone required';
  end if;
  if p_hash is null or length(btrim(p_hash)) = 0 then
    raise exception 'invalid password';
  end if;
  if exists (select 1 from public.agents where lower(email) = v_email) then
    raise exception 'email already registered';
  end if;
  if exists (select 1 from public.agents where btrim(phone) = v_phone) then
    raise exception 'phone already registered';
  end if;

  -- mint the code (retries inside mk_generate_agent_code); the PK
  -- guarantees a double assignment fails loudly instead of silently.
  v_code := public.mk_generate_agent_code();
  insert into public.agents (code, email, phone, full_name, password_hash, status)
  values (v_code, v_email, v_phone, v_name, p_hash, 'pending');

  return jsonb_build_object(
    'code', v_code, 'email', v_email,
    'full_name', v_name, 'status', 'pending'
  );
end;
$$;
grant execute on function public.signup_agent(text, text, text, text) to anon;

-- ---------------------------------------------------------------------------
-- 4) login_agent — email + password_hash, exactly like login_email for
--    accounts. Returns the agent row (code, email, full_name, phone,
--    status) ONLY on hash match AND status active. Pending accounts get
--    'agent_pending' (waiting for admin approval); blocked/deleted get
--    'agent_blocked'. Wrong email/password and unknown accounts both
--    answer 'agent_not_found' (never reveal which half was wrong).
--    The hash is NEVER returned.
-- ---------------------------------------------------------------------------
create or replace function public.login_agent(p_email text, p_hash text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ag public.agents;
begin
  select * into v_ag from public.agents
  where lower(email) = lower(btrim(coalesce(p_email, ''))) limit 1;
  if v_ag is null or v_ag.password_hash is distinct from p_hash then
    raise exception 'agent_not_found';
  end if;
  if v_ag.status = 'pending' then
    raise exception 'agent_pending';
  end if;
  if v_ag.status in ('blocked', 'deleted') then
    raise exception 'agent_blocked';
  end if;
  return jsonb_build_object(
    'code', upper(v_ag.code), 'email', v_ag.email,
    'full_name', v_ag.full_name, 'phone', v_ag.phone, 'status', v_ag.status
  );
end;
$$;
grant execute on function public.login_agent(text, text) to anon;

-- ---------------------------------------------------------------------------
-- 5) agent_commission_rows — ONE row per teacher referred by the agent
--    (teachers.agent_code = the AG code), with that teacher's commission:
--      * ledger row first: an active (pending/paid) finance_ledger row
--        of type 'referral' / direction 'agent' for this agent + teacher
--        (written by the booking trigger below; the teacher is reached
--        through the row's booking_id);
--      * otherwise, computed from the frozen booking values: the
--        teacher's FIRST paid non-trial non-cancelled booking, amount =
--        round(price * tt_first / 100) from the live referral settings,
--        status 'paid' when that booking is settled, else 'pending'.
--        Computed rows appear only while the agent is active or pending;
--        a blocked/deleted agent earns nothing new (his pending rows
--        were cancelled by admin_set_agent_status; history stays in the
--        ledger and is returned by agent_dashboard separately).
--    Teachers with no commission yet are still listed (amount null,
--    status 'none', source 'none'). NO names / phones / emails of
--    teachers or students are returned here — codes and subjects only.
-- ---------------------------------------------------------------------------
create or replace function public.agent_commission_rows(p_agent_code text)
returns table (
  teacher_code text, subjects text,
  booking_id text, first_price numeric,
  amount numeric, status text, source text
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_enabled boolean := true;
  v_tt_first numeric := 5;
  t record;
  v_led record;
  v_first record;
begin
  select status into v_status from public.agents
  where upper(code) = upper(p_agent_code) limit 1;
  if v_status is null then
    raise exception 'agent not found';
  end if;

  select enabled, tt_first into v_enabled, v_tt_first
  from public.platform_settings where key = 'referral';

  for t in
    select code, subject, subjects from public.teachers
    where upper(coalesce(agent_code, '')) = upper(p_agent_code)
    order by code
  loop
    teacher_code := upper(t.code);
    subjects := case
      when t.subjects is not null and array_length(t.subjects, 1) > 0
        then array_to_string(t.subjects, '، ')
      else coalesce(t.subject, '')
    end;
    booking_id := null;
    first_price := null;
    amount := null;
    status := 'none';
    source := 'none';

    -- ledger row first (one active row per teacher, by trigger guard)
    select fl.amount, fl.status, fl.booking_id, b.price
      into v_led
      from public.finance_ledger fl
      join public.bookings b on b.id = fl.booking_id
      where fl.type = 'referral' and fl.direction = 'agent'
        and upper(fl.agent_code) = upper(p_agent_code)
        and upper(b.teacher_code) = upper(t.code)
        and fl.status in ('pending', 'paid')
      order by fl.created_at asc limit 1;
    if found then
      booking_id := v_led.booking_id;
      first_price := v_led.price;
      amount := v_led.amount;
      status := v_led.status;
      source := 'ledger';
    elsif v_status in ('active', 'pending') and coalesce(v_enabled, true) then
      -- fallback: first paid non-trial lesson of this teacher
      select id, price, settled
        into v_first
        from public.bookings
        where upper(teacher_code) = upper(t.code)
          and paid and not coalesce(cancelled, false)
          and not coalesce(is_trial, false)
        order by booked_at asc, id asc limit 1;
      if found then
        booking_id := v_first.id;
        first_price := v_first.price;
        amount := round(v_first.price * coalesce(v_tt_first, 5) / 100, 2);
        status := case when v_first.settled then 'paid' else 'pending' end;
        source := 'computed';
      end if;
    end if;

    return next;
  end loop;
end;
$$;
grant execute on function public.agent_commission_rows(text) to anon;

-- ---------------------------------------------------------------------------
-- 6) agent_dashboard — what the agent's own dashboard reads. Verifies
--    the agent (code + hash, same pattern as the other authed RPCs) and
--    returns: code + status; referred teachers (codes + subjects only);
--    referred students count (students whose referring teacher is one of
--    the agent's teachers); pending / paid / total commission; and the
--    full history (ledger rows, any status — cancelled rows stay visible
--    after a block/delete, so the balance can be zeroed without erasing
--    history). No private data about teachers or students is returned.
--    A pending agent may view his dashboard (he is logged in right after
--    signup); a blocked agent sees his commission stopped (pending 0)
--    with the history intact.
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

  return jsonb_build_object(
    'code', upper(v_ag.code),
    'name', v_ag.full_name,
    'email', v_ag.email,
    'status', v_ag.status,
    'program_enabled', coalesce(
      (select enabled from public.platform_settings where key = 'referral'), true),
    'rate_pct', coalesce(
      (select tt_first from public.platform_settings where key = 'referral'), 5),
    'teachers', v_rows,
    'students_count', v_students,
    'pending_total', v_pending,
    'paid_total', v_paid,
    'total_earned', v_pending + v_paid,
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
-- 7) admin_list_agents — the admin "إدارة الوكلاء" tab lists pure agents
--    from the agents table (code, email, status, who they brought,
--    due/pending commission). Manager-only (mk_verify_admin_owner, same
--    as admin_set_teacher_status). Teacher-agents (AG code derived from
--    a teacher's MK code) keep their existing localStorage-based rows in
--    the tab; this RPC covers the pure agents only.
-- ---------------------------------------------------------------------------
create or replace function public.admin_list_agents(
  p_admin_code text, p_admin_hash text
)
returns table (
  code text, email text, full_name text, phone text, status text,
  created_at timestamptz, teachers_count integer, teacher_codes text[],
  students_count integer, pending_total numeric, paid_total numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  a record;
begin
  if not coalesce(public.mk_verify_admin_owner(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;

  for a in select * from public.agents order by created_at asc loop
    code := upper(a.code);
    email := a.email;
    full_name := a.full_name;
    phone := a.phone;
    status := a.status;
    created_at := a.created_at;

    select array_agg(upper(code) order by code), count(*)
      into teacher_codes, teachers_count
    from public.teachers
    where upper(coalesce(agent_code, '')) = upper(a.code);
    teacher_codes := coalesce(teacher_codes, '{}'::text[]);
    teachers_count := coalesce(teachers_count, 0);

    select count(*) into students_count
    from public.students s
    where upper(coalesce(s.referring_teacher_code, '')) in (
      select upper(code) from public.teachers
      where upper(coalesce(agent_code, '')) = upper(a.code)
    );

    select coalesce(sum(amount) filter (where status = 'pending'), 0),
           coalesce(sum(amount) filter (where status = 'paid'), 0)
      into pending_total, paid_total
    from public.agent_commission_rows(upper(a.code));

    return next;
  end loop;
end;
$$;
grant execute on function public.admin_list_agents(text, text) to anon;

-- ---------------------------------------------------------------------------
-- 8) admin_set_agent_status — activate / block / delete a pure agent.
--    Mirrors admin_set_teacher_status + admin_block_account: manager-only,
--    mandatory reason (recorded in the audit detail), audited via
--    mk_admin_audit. Blocking or deleting an agent CANCELS his pending
--    referral ledger rows (status 'cancelled' — history stays, nothing
--    is deleted); his teachers and students are untouched (they keep
--    their independent accounts). Re-activating restores the commission
--    from activation time (the computed fallback in
--    agent_commission_rows picks the first paid lesson up again).
-- ---------------------------------------------------------------------------
create or replace function public.admin_set_agent_status(
  p_admin_code text, p_admin_hash text,
  p_agent_code text, p_status text, p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_admin_email text;
  v_old text;
  v_new text := btrim(coalesce(p_status, ''));
begin
  if not coalesce(public.mk_verify_admin_owner(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;
  if v_new not in ('active', 'blocked', 'deleted') then
    raise exception 'invalid status';
  end if;
  if p_reason is null or length(btrim(p_reason)) = 0 then
    raise exception 'reason required';
  end if;

  select email into v_admin_email from public.admins
  where upper(code) = upper(p_admin_code) limit 1;

  select status into v_old from public.agents
  where upper(code) = upper(p_agent_code) limit 1;
  if v_old is null then
    raise exception 'agent not found';
  end if;

  update public.agents set status = v_new
  where upper(code) = upper(p_agent_code);

  -- block/delete: commission stops at once, goes to the platform.
  -- Pending rows are voided (history stays); paid rows are untouched.
  if v_new in ('blocked', 'deleted') then
    update public.finance_ledger
       set status = 'cancelled'
     where upper(agent_code) = upper(p_agent_code)
       and type = 'referral' and direction = 'agent'
       and status = 'pending';
  end if;

  perform public.mk_admin_audit(p_admin_code, v_admin_email, 'set_agent_status',
    upper(p_agent_code), 'agent',
    jsonb_build_object('old', v_old, 'new', v_new, 'reason', btrim(p_reason)));

  return jsonb_build_object('code', upper(p_agent_code), 'status', v_new);
end;
$$;
grant execute on function public.admin_set_agent_status(text, text, text, text, text) to anon;

-- ---------------------------------------------------------------------------
-- 9) finance_ledger_on_booking — makan-46 body, VERBATIM, plus the agent
--    referral row (makan-48). CREATE OR REPLACE keeps the existing trigger
--    (finance_ledger_booking_trg) attached. The new block runs only when
--    a booking flips to paid:
--      * the teaching teacher has an agent_code (AG-####);
--      * the referral program is enabled;
--      * a pure agent listed in the agents table must be 'active'
--        (a teacher-agent code has no agents row and is accepted as-is —
--        its block state lives in the teacher world, not here);
--      * this booking is the teacher's FIRST paid non-trial
--        non-cancelled lesson (earlier paid lessons block it);
--      * no live (pending/paid) referral row exists yet for this
--        teacher (advisory lock per teacher closes the race between two
--        bookings flipping paid at once — a double assignment can never
--        happen).
--    The row: type 'referral', direction 'agent', agent_code = AG code,
--    teacher_code NULL (owed to the agent, not the teacher — see the
--    header note), amount = round(price * tt_first / 100), platform_share
--    = amount (the platform bears it), teacher_share = the teacher's
--    frozen share (informational). The existing settled/cancelled
--    branches flip/void this row together with the split rows, because
--    they filter on booking_id only.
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

    -- -- makan-48: agent referral row (first paid lesson only) -- --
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

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor; on a zero-data site every
-- aggregate is 0 and the RPCs raise 'agent not found' — both are the
-- expected results until real agents exist):
--   select public.mk_generate_agent_code();
--   select * from public.agent_commission_rows('AG-1042');
--   select * from public.admin_list_agents('ADM-0001', '<admin hash>');
--   -- full flow (test data only, wipe afterwards):
--   --   select * from public.signup_agent('a@test.com','01000000009','وكيل تجريبي','<hash>');
--   --   select * from public.login_agent('a@test.com','<hash>');  -- agent_pending
--   --   select * from public.admin_set_agent_status('ADM-0001','<hash>','AG-xxxx','active','تفعيل تجريبي');
--   --   select * from public.agent_dashboard('AG-xxxx','<hash>');
-- ---------------------------------------------------------------------------
