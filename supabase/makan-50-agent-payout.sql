-- Makan-50 — Agent payout-mode choice (Wael confirmed 2026-12-10 21:31 EET).
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (IF NOT EXISTS / OR REPLACE guards; no DROP of tables
-- or data; the two DROP FUNCTION lines below only replace a function
-- overload with an extended signature — see the notes there — and are the
-- same pattern makan-43 used for list_teachers / list_teachers_for_viewer).
--
-- THE FEATURE (Wael's words, restated and confirmed "ايوا"):
--   At REGISTRATION the agent chooses how the teachers under him get paid:
--   * 'platform' (المنصة تحاسب المدرسين): teachers under him are paid from
--     the platform exactly as today — normal splits, payout after the 4th
--     lesson, teacher withdraws from his own wallet. NOTHING changes.
--   * 'agent' (الوكيل يحاسب المدرسين): the platform pays the teachers'
--     dues TO THE AGENT, and the agent pays the teachers himself. The
--     agent ALSO chooses whether the teachers' dues appear in the
--     teachers' own finances:
--       - show_teacher_dues = true: the teacher sees his dues in his
--         wallet as "مستحق من الوكيل AG-####", informational only —
--         he CANNOT withdraw them from the platform.
--       - show_teacher_dues = false: the teacher sees NOTHING about
--         those dues in his finances. When the platform pays, a payment
--         notification goes to BOTH the teacher and the agent at the same
--         time, so the teacher knows his money reached the agent.
--
-- DECISIONS MADE WHERE THE SPEC LEFT A DETAIL OPEN (confirm with Wael):
--   D1. Routing applies ONLY to the teaching teacher's own share row
--       (direction 'teacher'). The orig-teacher referral row and the
--       agent's own 5% referral row are untouched — they are referral
--       commission, not teacher dues.
--   D2. Routing happens only when the agent is 'active' AND
--       payout_mode='agent'. A pending / blocked / deleted agent never
--       receives routed dues; the teacher is paid by the platform instead.
--       Teacher-agents (AG code derived from a teacher's MK code, no
--       agents row) are always platform mode.
--   D3. The referral-program toggle does NOT gate routing: routing follows
--       the agent's payout_mode regardless of the referral offer state.
--   D4. Blocking / deleting an agent: his pending routed share rows go
--       back to the teachers (payee_type='teacher'), and his pending
--       withdrawal requests are cancelled, so a blocked agent can never
--       be paid through them. Paid (settled) share rows stay exactly as
--       recorded — history is never rewritten — and
--       execute_agent_withdrawal refuses a non-active agent.
--   D5. The agent's withdrawal is one ledger row PER TEACHER (teacher_code
--       set, payee agent), never one aggregate row across teachers — so
--       notify_agent_payment always knows exactly which teacher to notify.
--   D6. The teacher's withdrawal cap (execWithdraw) subtracts the
--       teacher's outstanding routed dues (ledger truth) from the local
--       due, so a teacher can never withdraw money owed to his agent —
--       even on a device whose local tx mirror still credits him.
--   D7. Changing an agent's payout mode AFTER registration is NOT built
--       (Wael only specified choosing at registration). It needs a
--       separate admin decision + migration.
--   D8. finance_ledger.payee_type='agent' uniformly means "owed to a pure
--       agent" (payee_code = AG code). It is set on routed share rows,
--       on the agent's own referral rows, and on agent withdrawal rows.
--       teacher_finance_summary counts only payee_type='teacher' rows.
--
-- ---------------------------------------------------------------------------
-- 0) agents.payout_mode / show_teacher_dues — the choice at registration.
--    Default 'platform' / true: existing agents (none live) keep today's
--    behaviour unless they chose otherwise.
-- ---------------------------------------------------------------------------
alter table public.agents
  add column if not exists payout_mode text not null default 'platform'
    check (payout_mode in ('platform', 'agent'));
alter table public.agents
  add column if not exists show_teacher_dues boolean not null default true;

-- ---------------------------------------------------------------------------
-- 1) finance_ledger.payee_type / payee_code — who the row is actually
--    OWED to. Default 'teacher' (payee_code null) leaves every existing
--    row's meaning unchanged.
-- ---------------------------------------------------------------------------
alter table public.finance_ledger
  add column if not exists payee_type text not null default 'teacher'
    check (payee_type in ('teacher', 'agent'));
alter table public.finance_ledger
  add column if not exists payee_code text;

create index if not exists finance_ledger_payee_idx
  on public.finance_ledger (payee_type, payee_code, status, created_at desc);

-- ---------------------------------------------------------------------------
-- 2) signup_agent — now accepts the payout choice. The old 4-arg overload
--    is dropped first: Postgres treats a 6-arg function as a DIFFERENT
--    function, so without the drop both overloads would coexist and the
--    old one would keep minting agents without a payout mode. Same
--    pattern as makan-43 (list_teachers DROP + CREATE).
-- ---------------------------------------------------------------------------
drop function if exists public.signup_agent(text, text, text, text);

create or replace function public.signup_agent(
  p_email text, p_phone text, p_full_name text, p_hash text,
  p_payout_mode text default 'platform',
  p_show_teacher_dues boolean default true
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
  v_mode  text := lower(btrim(coalesce(p_payout_mode, 'platform')));
  v_show  boolean := coalesce(p_show_teacher_dues, true);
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
  if v_mode not in ('platform', 'agent') then
    raise exception 'invalid payout mode';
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
  insert into public.agents (code, email, phone, full_name, password_hash, status,
                             payout_mode, show_teacher_dues)
  values (v_code, v_email, v_phone, v_name, p_hash, 'pending', v_mode, v_show);

  return jsonb_build_object(
    'code', v_code, 'email', v_email,
    'full_name', v_name, 'status', 'pending',
    'payout_mode', v_mode, 'show_teacher_dues', v_show
  );
end;
$$;
grant execute on function public.signup_agent(text, text, text, text, text, boolean) to anon;

-- ---------------------------------------------------------------------------
-- 3) agent_payout_settings — public read of an agent's payout choice.
--    Returns ONLY the two display flags (no private data). The teacher
--    wallet calls it to decide whether routed dues are shown.
-- ---------------------------------------------------------------------------
create or replace function public.agent_payout_settings(p_agent_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ag public.agents;
begin
  select * into v_ag from public.agents
  where upper(code) = upper(btrim(coalesce(p_agent_code, ''))) limit 1;
  if v_ag is null then
    raise exception 'agent not found';
  end if;
  return jsonb_build_object(
    'code', upper(v_ag.code),
    'payout_mode', v_ag.payout_mode,
    'show_teacher_dues', v_ag.show_teacher_dues,
    'status', v_ag.status
  );
end;
$$;
grant execute on function public.agent_payout_settings(text) to anon;

-- ---------------------------------------------------------------------------
-- 4) agent_routed_dues — one row per teacher referred by the agent, with
--    the dues routed to the agent for that teacher:
--      routed_pending / routed_paid: teacher-share rows (subscription /
--        transfer) with payee_type='agent' for this agent + teacher.
--      routed_withdrawn: withdrawal rows already requested / executed
--        for that teacher + agent (pending or paid — both are spoken for).
--      routed_due: pending + paid - withdrawn, floored at 0 — the amount
--        the agent may request. Teachers with no routed dues are skipped.
--    Teachers are identified by code + subjects only (no private data).
-- ---------------------------------------------------------------------------
create or replace function public.agent_routed_dues(p_agent_code text)
returns table (
  teacher_code text, subjects text,
  routed_pending numeric, routed_paid numeric,
  routed_total numeric, routed_withdrawn numeric,
  routed_due numeric, status text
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
    return next;
  end loop;
end;
$$;
grant execute on function public.agent_routed_dues(text) to anon;

-- ---------------------------------------------------------------------------
-- 5) agent_dashboard — makan-48 body plus payout_mode, show_teacher_dues,
--    routed_dues (from agent_routed_dues) and routed_due_total. The
--    agent's own referral commission is unchanged and stays separate.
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
      'routed_due', r.routed_due, 'status', r.status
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
-- 6) admin_list_agents — makan-48 body plus payout_mode + show_teacher_dues
--    per agent. RETURNS TABLE gains two columns, so (like makan-43) the
--    function is recreated atomically: DROP + CREATE with the same body
--    plus the two columns. Grants are re-issued after the drop.
-- ---------------------------------------------------------------------------
drop function if exists public.admin_list_agents(text, text);

create or replace function public.admin_list_agents(
  p_admin_code text, p_admin_hash text
)
returns table (
  code text, email text, full_name text, phone text, status text,
  created_at timestamptz, teachers_count integer, teacher_codes text[],
  students_count integer, pending_total numeric, paid_total numeric,
  payout_mode text, show_teacher_dues boolean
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
    payout_mode := a.payout_mode;
    show_teacher_dues := a.show_teacher_dues;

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
-- 7) admin_set_agent_status — makan-48 body plus the makan-50 block/delete
--    consequences (decision D4): pending routed share rows go back to
--    their teachers, and pending withdrawal requests made by the agent
--    are cancelled. Paid (settled) rows stay exactly as recorded.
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

    -- makan-50: the agent stops collecting his teachers' dues. Pending
    -- routed share rows go back to the teachers (they withdraw them
    -- themselves from the platform from then on).
    update public.finance_ledger
       set payee_type = 'teacher', payee_code = null
     where upper(coalesce(payee_code, '')) = upper(p_agent_code)
       and payee_type = 'agent'
       and type in ('subscription', 'transfer')
       and status = 'pending';

    -- ...and his pending withdrawal requests are cancelled, so a blocked
    -- agent can never be paid through them.
    update public.finance_ledger
       set status = 'cancelled'
     where upper(coalesce(payee_code, '')) = upper(p_agent_code)
       and payee_type = 'agent'
       and type = 'withdrawal'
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
-- 8) teacher_finance_summary — makan-46 body plus one filter: rows owed
--    to an agent (payee_type='agent') are NOT the teacher's money and
--    must never appear in his pending / paid / total. Existing rows all
--    carry the default payee_type='teacher', so their sums are unchanged.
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
    and direction in ('teacher', 'agent')
    and coalesce(payee_type, 'teacher') = 'teacher';
$$;
grant execute on function public.teacher_finance_summary(text) to anon;

-- ---------------------------------------------------------------------------
-- 9) finance_ledger_on_booking — makan-48 body, VERBATIM, plus the
--    makan-50 routing (decision D1–D3). The teaching teacher's share row
--    (direction 'teacher') is written with payee_type='agent' /
--    payee_code=AG code when — and only when — the teacher's agent is an
--    ACTIVE pure agent with payout_mode='agent'. The agent's own 5%
--    referral row now also carries payee_type='agent' (decision D8).
--    The settled / cancelled branches are unchanged: they filter on
--    booking_id only, so routed rows flip / void together with the rest.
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
  v_route_agent text;
begin
  -- booking just got paid: create pending rows for the split
  if (TG_OP = 'INSERT' and NEW.paid)
     or (TG_OP = 'UPDATE' and NEW.paid and not coalesce(OLD.paid, false)) then
    if not exists (select 1 from public.finance_ledger
                   where booking_id = NEW.id and source = 'booking') then
      -- makan-50: route the teacher's share to his agent when the agent
      -- chose "agent pays teachers" and is active (decisions D2–D3).
      select upper(a.code) into v_route_agent
      from public.agents a
      where upper(a.code) = (
        select upper(coalesce(agent_code, '')) from public.teachers
        where upper(code) = upper(NEW.teacher_code) limit 1)
        and a.status = 'active'
        and a.payout_mode = 'agent';
      for r in select * from public.finance_split_for_booking(NEW.id) loop
        insert into public.finance_ledger (
          teacher_code, agent_code, booking_id,
          type, direction, amount, platform_share, teacher_share,
          status, source, note, created_by, payee_type, payee_code
        ) values (
          upper(NEW.teacher_code),
          case when r.direction = 'agent' then r.beneficiary_code else null end,
          NEW.id,
          'subscription', r.direction, r.amount,
          r.platform_share, r.teacher_share,
          'pending', 'booking',
          case when r.direction = 'teacher' and v_route_agent is not null
               then 'حصة من حجز ' || NEW.id || ' (' || coalesce(NEW.subject, '') || ') — تُدفع للوكيل ' || v_route_agent
               else 'حصة من حجز ' || NEW.id || ' (' || coalesce(NEW.subject, '') || ')' end,
          'system',
          case when r.direction = 'teacher' and v_route_agent is not null
               then 'agent' else 'teacher' end,
          case when r.direction = 'teacher' then v_route_agent else null end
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
              status, source, note, created_by, payee_type, payee_code
            ) values (
              null, upper(v_agent_code), NEW.id,
              'referral', 'agent',
              round(NEW.price * coalesce(v_tt_first, 5) / 100, 2),
              round(NEW.price * coalesce(v_tt_first, 5) / 100, 2),
              round(NEW.price * NEW.teacher_pct / 100, 2),
              'pending', 'booking',
              'عمولة وكيل ' || coalesce(v_tt_first, 5) || '% من أول حصة مدفوعة للمدرس '
                || upper(NEW.teacher_code) || ' (حجز ' || NEW.id || ')',
              'system',
              'agent', upper(v_agent_code)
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
-- 10) execute_agent_withdrawal — admin marks a pending AGENT withdrawal
--     row paid. Mirrors makan-47 execute_withdrawal exactly, except the
--     row is identified by its AGENT payee (payee_type='agent',
--     payee_code=AG code), the agent must be 'active' (decision D4), and
--     the executed amount is capped at the row's requested amount
--     (least()) so an over-amount can never be paid.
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
-- 11) notify_agent_payment — after an agent-payee withdrawal is executed,
--     notify BOTH sides at once (Wael's rule): the teacher (his money was
--     paid to his agent — go collect it from him) and the agent (he
--     received the teacher's dues — pay them to the teacher). Inserts go
--     into the makan-49 notifications table with kind 'agent_payment' and
--     ref_id = the ledger row id; the unique index on
--     (user_code, kind, ref_id) makes a second call a no-op (dedupe).
--     The row must already be 'paid' — calling this before the payment
--     is refused, so nobody is ever notified of a payment that did not
--     happen.
-- ---------------------------------------------------------------------------
create or replace function public.notify_agent_payment(
  p_admin_code text, p_admin_hash text, p_ledger_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_r public.finance_ledger;
  v_amt text;
begin
  if not coalesce(public.mk_verify_admin_by_code(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;
  if p_ledger_id is null then
    raise exception 'withdrawal not found';
  end if;

  select * into v_r from public.finance_ledger
   where finance_ledger.id = p_ledger_id;
  if v_r is null then
    raise exception 'withdrawal not found';
  end if;
  if v_r.type <> 'withdrawal' then
    raise exception 'not a withdrawal row';
  end if;
  if coalesce(v_r.payee_type, 'teacher') <> 'agent' then
    raise exception 'not an agent payment';
  end if;
  if v_r.status <> 'paid' then
    raise exception 'not paid yet';
  end if;
  if v_r.teacher_code is null or v_r.payee_code is null then
    raise exception 'missing teacher or agent';
  end if;

  v_amt := round(v_r.amount)::text;

  -- teacher: your money was paid to your agent — collect it from him.
  insert into public.notifications
    (user_code, role, kind, title, body, link, ref_id)
  values (
    upper(v_r.teacher_code), 'teacher', 'agent_payment',
    'دُفعت مستحقاتك للوكيل',
    'المنصة دفعت ' || v_amt || ' ج.م من مستحقاتك للوكيل ' || upper(v_r.payee_code)
      || ' — استلم المبلغ منه.',
    '/wallet', p_ledger_id
  ) on conflict (user_code, kind, ref_id) where ref_id is not null do nothing;

  -- agent: you received the teacher's dues — pay them to the teacher.
  insert into public.notifications
    (user_code, role, kind, title, body, link, ref_id)
  values (
    upper(v_r.payee_code), 'agent', 'agent_payment',
    'استلمت مستحقات مدرس',
    'المنصة دفعت لك ' || v_amt || ' ج.م من مستحقات المدرس ' || upper(v_r.teacher_code)
      || ' — ادفعها له.',
    '/agent/dashboard', p_ledger_id
  ) on conflict (user_code, kind, ref_id) where ref_id is not null do nothing;

  return jsonb_build_object(
    'ok', true, 'ledger_id', p_ledger_id,
    'teacher_code', upper(v_r.teacher_code),
    'agent_code', upper(v_r.payee_code),
    'amount', v_r.amount
  );
end;
$$;
grant execute on function public.notify_agent_payment(text, text, uuid) to anon;

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor; on a zero-data site every
-- aggregate is 0 and the RPCs raise 'agent not found' — both are the
-- expected results until real agents exist):
--   select * from public.agent_payout_settings('AG-1042');
--   select * from public.agent_routed_dues('AG-1042');
--   select * from public.agent_dashboard('AG-1042', '<hash>');
--   select * from public.admin_list_agents('ADM-0001', '<admin hash>');
--   -- full flow (test data only, wipe afterwards):
--   --   select * from public.signup_agent('a@test.com','01000000009','وكيل تجريبي','<hash>','agent',false);
--   --   (link a teacher to the AG code, pay + settle a booking, then:)
--   --   select * from public.agent_routed_dues('AG-xxxx');
--   --   (agent requests a withdrawal row, admin executes:)
--   --   select * from public.execute_agent_withdrawal('ADM-0001','<hash>', '<ledger id>', 'AG-xxxx', <amount>);
--   --   select * from public.notify_agent_payment('ADM-0001','<hash>', '<ledger id>');
--   --   select * from public.notify_agent_payment('ADM-0001','<hash>', '<ledger id>'); -- dedupe: same result, no second rows
-- ---------------------------------------------------------------------------
