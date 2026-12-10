-- Makan-46 — Ratings storage (item 1 of 3)
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (IF NOT EXISTS / OR REPLACE / ON CONFLICT guards).
-- WHY: no rating/review column exists in any public table, so Teacher of the
-- Month cannot crown a real winner and list_teachers returns rating NULL /
-- reviews 0. This adds the store + the server-side aggregation + the RPCs
-- the client uses, and rewires list_teachers / list_teachers_for_viewer to
-- return REAL values (null/0 only when a teacher truly has no ratings).
--
-- RULES (from the guide §6 + Wael's decisions 2026-12-10):
--   * one review per booking; teacher rated only after a PAID completed
--     lesson (paid=true AND lessons_done >= lessons).
--   * 4 axes x 5 stars: clarity, punctuality, communication, improvement
--     (improvement = student level before/after grades).
--   * reviewer shown only as 'ولي أمر' / 'طالب' with a verified badge;
--     the real codes are visible ONLY to admin inside a report review.
--   * a reported review is FROZEN at once (excluded from averages and
--     ranking) until admin resolves it within 7 days.
--   * honor board: 5 verified reviews minimum, 6-month recency window.
--   * smart average: newer reviews weigh more (30d x1.5, 30-90d x1.25,
--     90-180d x1.0); reviews older than 6 months do not count.
--   * ranking score (TOTM + honor board): Bayesian-adjusted weighted mean,
--     prior = 5 pseudo-reviews at 3.5. So 40 reviews at 4.8 score
--     (40*4.8 + 5*3.5) / 45 = 4.66, while a single 5.0 scores
--     (5 + 17.5) / 6 = 3.75 — the 40-review teacher ranks first.
--   * the DISPLAY rating is the recency-weighted mean (rounded to 1 decimal);
--     the rank score is used only for ordering.

-- ---------------------------------------------------------------------------
-- 1) teacher_ratings — one row per booking (UNIQUE booking_id).
--    RLS enabled, NO permissive anon policy (Phase-2 pattern): all access
--    goes through the SECURITY DEFINER RPCs below, which run as the
--    function owner and bypass RLS. Grants are issued explicitly.
-- ---------------------------------------------------------------------------
create table if not exists public.teacher_ratings (
  id             uuid primary key default gen_random_uuid(),
  booking_id     text not null unique references public.bookings (id) on delete cascade,
  teacher_code   text not null,
  parent_code    text,
  student_code   text,
  reviewer_role  text not null check (reviewer_role in ('parent', 'student')),
  reviewer_label text not null default 'ولي أمر',
  clarity        smallint not null check (clarity between 1 and 5),
  punctuality    smallint not null check (punctuality between 1 and 5),
  communication  smallint not null check (communication between 1 and 5),
  improvement    smallint not null check (improvement between 1 and 5),
  comment        text,
  status         text not null default 'active'
                 check (status in ('active', 'frozen', 'invalidated')),
  reported       boolean not null default false,
  reported_at    timestamptz,
  report_reason  text,
  resolved_at    timestamptz,
  resolved_by    text,
  created_at     timestamptz not null default now()
);

alter table public.teacher_ratings enable row level security;
grant select, insert, update on public.teacher_ratings to anon;

-- ---------------------------------------------------------------------------
-- 2) teacher_rating_stats — server-side aggregates for one teacher.
--    rating  : recency-weighted mean of the 4-axis average (1 decimal),
--              NULL when the teacher has no active review in 6 months.
--    reviews : count of active reviews in the last 6 months (0 when none).
--    improve : recency-weighted mean of the improvement axis (1 decimal).
--    attend  : % of 'present' rows in lesson_attendance, last 6 months
--              (NULL when the teacher has no confirmed attendance rows).
--    rank_score : Bayesian-adjusted weighted mean (see header) for TOTM /
--              honor-board ordering; NULL when there are no reviews.
-- ---------------------------------------------------------------------------
create or replace function public.teacher_rating_stats(p_teacher_code text)
returns table (
  rating numeric, reviews integer, improve numeric,
  attend numeric, rank_score numeric
)
language sql
security definer
set search_path = public
as $$
  with w as (
    select
      r.*,
      case
        when r.created_at > now() - interval '30 days' then 1.5
        when r.created_at > now() - interval '90 days' then 1.25
        else 1.0
      end as wt,
      (r.clarity + r.punctuality + r.communication + r.improvement) / 4.0 as axis_avg
    from public.teacher_ratings r
    where upper(r.teacher_code) = upper(p_teacher_code)
      and r.status = 'active'
      and r.created_at > now() - interval '6 months'
  ),
  agg as (
    select
      sum(wt * axis_avg) as wsum,
      sum(wt) as wtot,
      sum(wt * improvement) as isum,
      count(*)::integer as n
    from w
  ),
  att as (
    select
      count(*)::numeric as total,
      count(*) filter (where status = 'present')::numeric as present
    from public.lesson_attendance
    where upper(teacher_code) = upper(p_teacher_code)
      and confirmed_at > now() - interval '6 months'
  )
  select
    case when a.n = 0 then null
         else round((a.wsum / nullif(a.wtot, 0))::numeric, 1) end,
    coalesce(a.n, 0),
    case when a.n = 0 then null
         else round((a.isum / nullif(a.wtot, 0))::numeric, 1) end,
    case when coalesce(t.total, 0) = 0 then null
         else round((t.present / t.total * 100)::numeric, 1) end,
    case when a.n = 0 then null
         else round(((a.wsum + 5 * 3.5) / (a.wtot + 5))::numeric, 2) end
  from agg a
  cross join att t;
$$;
grant execute on function public.teacher_rating_stats(text) to anon;

-- ---------------------------------------------------------------------------
-- 3) submit_teacher_rating — parent (or the student, 17+) rates the teacher
--    after a paid completed lesson. Enforced server-side:
--      * caller is the booking's parent or the booking's student
--        (verified via mk_verify_account);
--      * booking is paid AND all its lessons are done;
--      * one review per booking (UNIQUE booking_id + explicit check);
--      * axes are 1..5; comment at most 500 chars.
--    The trial lesson is excluded by the client (no rating form is shown
--    for trial bookings); the RPC itself only requires paid + completed.
-- ---------------------------------------------------------------------------
create or replace function public.submit_teacher_rating(
  p_code text, p_hash text, p_booking_id text,
  p_clarity smallint, p_punctuality smallint,
  p_communication smallint, p_improvement smallint,
  p_comment text default null
)
returns public.teacher_ratings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_b public.bookings;
  v_role text;
  v_label text;
  v_row public.teacher_ratings;
begin
  select * into v_b from public.bookings where id = p_booking_id;
  if v_b is null then
    raise exception 'booking not found';
  end if;

  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role = 'parent' and upper(v_b.parent_code) = upper(p_code) then
    v_label := 'ولي أمر';
  elsif v_role = 'student' and upper(v_b.student_code) = upper(p_code) then
    v_label := 'طالب';
  else
    raise exception 'not authorized';
  end if;

  if not v_b.paid or v_b.lessons_done < v_b.lessons then
    raise exception 'rating requires a paid completed lesson';
  end if;
  if v_b.cancelled then
    raise exception 'cancelled booking';
  end if;

  if exists (select 1 from public.teacher_ratings where booking_id = p_booking_id) then
    raise exception 'already rated';
  end if;

  if p_clarity not between 1 and 5 or p_punctuality not between 1 and 5
     or p_communication not between 1 and 5 or p_improvement not between 1 and 5 then
    raise exception 'stars must be 1..5';
  end if;

  insert into public.teacher_ratings (
    booking_id, teacher_code, parent_code, student_code,
    reviewer_role, reviewer_label,
    clarity, punctuality, communication, improvement, comment
  ) values (
    p_booking_id, upper(v_b.teacher_code), upper(v_b.parent_code),
    upper(v_b.student_code), v_role, v_label,
    p_clarity, p_punctuality, p_communication, p_improvement,
    nullif(left(btrim(coalesce(p_comment, '')), 500), '')
  ) returning * into v_row;
  return v_row;
end;
$$;
grant execute on function public.submit_teacher_rating(text, text, text, smallint, smallint, smallint, smallint, text) to anon;

-- ---------------------------------------------------------------------------
-- 4) report_teacher_rating — the booking's parent/student (or an admin)
--    reports a review. It is FROZEN at once: status='frozen' removes it
--    from every average and ranking until admin resolves it.
-- ---------------------------------------------------------------------------
create or replace function public.report_teacher_rating(
  p_code text, p_hash text, p_rating_id uuid, p_reason text default null
)
returns public.teacher_ratings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_r public.teacher_ratings;
  v_role text;
  v_is_admin boolean := false;
begin
  select * into v_r from public.teacher_ratings where id = p_rating_id;
  if v_r is null then
    raise exception 'rating not found';
  end if;

  v_role := public.mk_verify_account(p_code, p_hash);
  v_is_admin := coalesce(public.mk_verify_admin_by_code(p_code, p_hash), false);
  if not v_is_admin
     and not ((v_role = 'parent' and upper(v_r.parent_code) = upper(p_code))
           or (v_role = 'student' and upper(v_r.student_code) = upper(p_code))) then
    raise exception 'not authorized';
  end if;

  update public.teacher_ratings
     set status = 'frozen', reported = true, reported_at = now(),
         report_reason = nullif(left(btrim(coalesce(p_reason, '')), 500), '')
   where id = p_rating_id
  returning * into v_r;
  return v_r;
end;
$$;
grant execute on function public.report_teacher_rating(text, text, uuid, text) to anon;

-- ---------------------------------------------------------------------------
-- 5) resolve_teacher_rating — admin resolves a frozen report (within 7 days
--    per the guide). p_decision: 'restore' (back to active) or 'invalidate'
--    (removed for good). The teacher is notified by the client afterwards.
-- ---------------------------------------------------------------------------
create or replace function public.resolve_teacher_rating(
  p_admin_code text, p_admin_hash text, p_rating_id uuid, p_decision text
)
returns public.teacher_ratings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_r public.teacher_ratings;
begin
  if not coalesce(public.mk_verify_admin_by_code(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;
  if p_decision not in ('restore', 'invalidate') then
    raise exception 'invalid decision';
  end if;

  select * into v_r from public.teacher_ratings where id = p_rating_id;
  if v_r is null then
    raise exception 'rating not found';
  end if;

  update public.teacher_ratings
     set status = case when p_decision = 'restore' then 'active' else 'invalidated' end,
         resolved_at = now(), resolved_by = upper(p_admin_code)
   where id = p_rating_id
  returning * into v_r;
  return v_r;
end;
$$;
grant execute on function public.resolve_teacher_rating(text, text, uuid, text) to anon;

-- ---------------------------------------------------------------------------
-- 6) list_teacher_ratings_admin — admin moderation list (the ONLY read path
--    that returns reviewer codes; the teacher himself never sees them).
--    p_status: 'active' | 'frozen' | 'invalidated' | null (all).
-- ---------------------------------------------------------------------------
create or replace function public.list_teacher_ratings_admin(
  p_admin_code text, p_admin_hash text, p_status text default null,
  p_limit int default 50, p_offset int default 0
)
returns setof public.teacher_ratings
language plpgsql
security definer
set search_path = public
as $$
begin
  if not coalesce(public.mk_verify_admin_by_code(p_admin_code, p_admin_hash), false) then
    raise exception 'not authorized';
  end if;
  return query
  select * from public.teacher_ratings r
  where (p_status is null or r.status = p_status)
  order by r.created_at desc
  limit greatest(p_limit, 1) offset greatest(p_offset, 0);
end;
$$;
grant execute on function public.list_teacher_ratings_admin(text, text, text, int, int) to anon;

-- ---------------------------------------------------------------------------
-- 7) list_teachers() — SAME 26 columns, SAME order as the live version
--    (fix37 base 19 + the 6 appended 2026-12-10: seasonal, agent_code,
--    rating, reviews, improve, attend + rank_score, the Bayesian-adjusted
--    weighted mean Teacher of the Month orders by). The last five are now
--    REAL: joined from teacher_rating_stats instead of NULL / 0.
--    NOTE: adding rank_score changes the return type, so this function is
--    DROPped + CREATEd atomically (same pattern as the 2026-12-10 RPC
--    update); the client reads the new column via mkMapTeacher.rank.
-- ---------------------------------------------------------------------------
drop function if exists public.list_teachers();
create function public.list_teachers()
returns table (
  id uuid, account_id uuid, code text, name text,
  subject text, subjects text[], bio text, city text, years int,
  method text, certs text, prices jsonb, price_visible jsonb,
  schedule jsonb,
  video_intro_url text, video_lesson_url text,
  status text, is_listed boolean, created_at timestamptz,
  seasonal text, agent_code text,
  rating numeric, reviews integer, improve numeric, attend numeric,
  rank_score numeric
)
language sql
security definer
set search_path = public
as $$
  select t.id, t.account_id, t.code, a.full_name,
    t.subject, t.subjects, t.bio, t.city, t.years,
    t.method,
    case when t.certs is null then null::text
         when pg_typeof(t.certs) = 'jsonb'::regtype then (t.certs #>> '{}')
         else t.certs::text end,
    t.prices::jsonb, t.price_visible::jsonb, t.schedule::jsonb,
    t.video_intro_url, t.video_lesson_url,
    t.status, t.is_listed, a.created_at,
    t.seasonal, t.agent_code,
    s.rating, s.reviews, s.improve, s.attend, s.rank_score
  from public.teachers t
  join public.accounts a on upper(a.code) = upper(t.code)
  left join lateral public.teacher_rating_stats(t.code) s on true
  where a.status = 'active'
    and t.status = 'approved'
    and t.is_listed = true
  order by a.created_at asc;
$$;
grant execute on function public.list_teachers() to anon;

-- ---------------------------------------------------------------------------
-- 8) list_teachers_for_viewer() — SAME 28 columns, SAME order as the live
--    version (fix35d base 21 + the 6 appended 2026-12-10 + rank_score).
--    Rating fields are now REAL via the same lateral join. Visibility +
--    payout rules are byte-identical to the fix35d version. Return-type
--    change (rank_score added) → DROP + CREATE atomically.
-- ---------------------------------------------------------------------------
drop function if exists public.list_teachers_for_viewer(text, text);
create function public.list_teachers_for_viewer(
  p_viewer_code text default null,
  p_viewer_hash text default null
)
returns table (
  id uuid, account_id uuid, code text, name text,
  subject text, subjects text[], bio text, city text, years int,
  method text, certs text, prices jsonb, price_visible jsonb,
  schedule jsonb, payout_method text, payout_details text,
  video_intro_url text, video_lesson_url text,
  status text, is_listed boolean, created_at timestamptz,
  seasonal text, agent_code text,
  rating numeric, reviews integer, improve numeric, attend numeric,
  rank_score numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code text;
  v_role text;
  v_own_codes text[] := '{}'::text[];
  v_hidden_subjects text[] := '{}'::text[];
begin
  v_code := nullif(btrim(coalesce(p_viewer_code, '')), '');

  if v_code is null then
    v_role := 'guest';
  else
    v_role := public.mk_verify_account(v_code, p_viewer_hash);
    if v_role is null then
      return;
    end if;
  end if;

  if v_role = 'student' then
    select coalesce(array_agg(distinct upper(x.code)), '{}'::text[])
      into v_own_codes
    from (
      select teacher_code as code
      from public.bookings
      where upper(student_code) = upper(v_code) and not cancelled
      union
      select referring_teacher_code as code
      from public.students st
      where upper(st.code) = upper(v_code)
      union
      select teacher_code as code
      from public.lesson_sessions
      where upper(student_code) = upper(v_code)
    ) x
    where x.code is not null and btrim(x.code) <> '';

    select coalesce(array_agg(distinct lower(btrim(x.s))), '{}'::text[])
      into v_hidden_subjects
    from (
      select b.subject as s
      from public.bookings b
      where upper(b.student_code) = upper(v_code) and not b.cancelled
      union
      select t.subject as s
      from public.teachers t
      where upper(t.code) in (
        select upper(referring_teacher_code) from public.students st
        where upper(st.code) = upper(v_code)
          and referring_teacher_code is not null
      )
      union
      select t.subject as s
      from public.teachers t
      join public.lesson_sessions s2
        on upper(s2.teacher_code) = upper(t.code)
      where upper(s2.student_code) = upper(v_code)
    ) x
    where x.s is not null and btrim(x.s) <> '';

  elsif v_role = 'parent' then
    select coalesce(array_agg(distinct upper(x.code)), '{}'::text[])
      into v_own_codes
    from (
      select teacher_code as code
      from public.bookings
      where not cancelled
        and (upper(parent_code) = upper(v_code)
             or upper(student_code) in (
               select upper(student_code) from public.parent_children
               where upper(parent_code) = upper(v_code)))
      union
      select s.referring_teacher_code as code
      from public.students s
      where upper(s.code) in (
        select upper(student_code) from public.parent_children
        where upper(parent_code) = upper(v_code))
      union
      select teacher_code as code
      from public.lesson_sessions
      where upper(student_code) in (
        select upper(student_code) from public.parent_children
        where upper(parent_code) = upper(v_code))
    ) x
    where x.code is not null and btrim(x.code) <> '';

    select coalesce(array_agg(distinct lower(btrim(x.s))), '{}'::text[])
      into v_hidden_subjects
    from (
      select b.subject as s
      from public.bookings b
      where not b.cancelled
        and (upper(b.parent_code) = upper(v_code)
             or upper(b.student_code) in (
               select upper(student_code) from public.parent_children
               where upper(parent_code) = upper(v_code)))
      union
      select t.subject as s
      from public.teachers t
      where upper(t.code) in (
        select upper(s.referring_teacher_code) from public.students s
        where upper(s.code) in (
          select upper(student_code) from public.parent_children
          where upper(parent_code) = upper(v_code))
          and s.referring_teacher_code is not null
      )
      union
      select t.subject as s
      from public.teachers t
      join public.lesson_sessions s2
        on upper(s2.teacher_code) = upper(t.code)
      where upper(s2.student_code) in (
        select upper(student_code) from public.parent_children
        where upper(parent_code) = upper(v_code))
    ) x
    where x.s is not null and btrim(x.s) <> '';
  end if;

  return query
  select t.id, t.account_id, t.code, a.full_name,
    t.subject, t.subjects, t.bio, t.city, t.years,
    t.method,
    case when t.certs is null then null::text
         when pg_typeof(t.certs) = 'jsonb'::regtype then (t.certs #>> '{}')
         else t.certs::text end,
    t.prices::jsonb, t.price_visible::jsonb, t.schedule::jsonb,
    case when v_role = 'teacher' and upper(v_code) = upper(t.code)
         then t.payout_method else null end,
    case when v_role = 'teacher' and upper(v_code) = upper(t.code)
         then case when t.payout_details is null then null::text
                   when pg_typeof(t.payout_details) = 'jsonb'::regtype
                     then (t.payout_details #>> '{}')
                   else t.payout_details::text end
         else null end,
    t.video_intro_url, t.video_lesson_url,
    t.status, t.is_listed, a.created_at,
    t.seasonal, t.agent_code,
    s.rating, s.reviews, s.improve, s.attend, s.rank_score
  from public.teachers t
  join public.accounts a on upper(a.code) = upper(t.code)
  left join lateral public.teacher_rating_stats(t.code) s on true
  where a.status = 'active'
    and t.status = 'approved'
    and t.is_listed = true
    and (
      v_role not in ('parent', 'student')
      or upper(t.code) = any (v_own_codes)
      or not exists (
        select 1 from unnest(v_hidden_subjects) hs
        where hs = lower(btrim(coalesce(t.subject, '')))
           or hs = any (
             select lower(btrim(u))
             from unnest(coalesce(t.subjects, '{}'::text[])) u
           )
      )
    )
  order by a.created_at asc;
end;
$$;

grant execute on function public.list_teachers_for_viewer(text, text) to anon;

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor, on a zero-data site every
-- call returns 0 rows / nulls — that is the expected result):
--   select * from public.teacher_rating_stats('MK-TEST1');
--   select * from public.list_teachers();
--   select * from public.list_teachers_for_viewer();
--   -- submit requires a real paid completed booking; it must fail on a
--   -- missing booking with 'booking not found', and a second submit for
--   -- the same booking must fail with 'already rated'.
-- ---------------------------------------------------------------------------
