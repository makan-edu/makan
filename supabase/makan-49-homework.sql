-- Makan-49 — AI homework auto-correction cycle.
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (IF NOT EXISTS / OR REPLACE guards; no DROP of existing
-- objects; no data deletes).
--
-- WHY (Wael, 2026-12-10 20:58 EET): when a student submits homework through
-- the platform it must be auto-corrected by AI; the homework errors must
-- reach the teacher AND the parent; AI must explain the most important part
-- of the homework; the student gets a NEW version to solve; and the
-- student's rating drops by the homework's weight in the rating.
--
-- SETTLED WEIGHT (guide §"أوزان النقاط", makan-guide-final.md line 80):
--   التحسّن 40%، الحضور والالتزام 25%، الواجبات في موعدها 20%، السلوك 10%،
--   الألعاب والمسابقات 5% — total points out of 100.
--   => HOMEWORK WEIGHT = 20 points. student_homework_points() returns
--   20 x (average score ratio over graded submissions), never below 0,
--   NULL when the student has no graded submission yet. A wrong answer
--   lowers the homework part proportionally (e.g. 8/10 -> 16 of 20).
--
-- FLOW (nothing here invents a grade — SQL never grades):
--   1) teacher creates an assignment (create_homework) for one of HIS
--      students (booking link or referring_teacher_code; others rejected).
--   2) student answers and submits (submit_homework) -> status
--      'pending_correction'. One graded submission per assignment; the NEW
--      version is a NEW assignment (create_homework_retry), never a re-grade.
--   3) the client calls the makan-ai Edge Function (mode 'homework') which
--      returns per-question verdicts + score + key-point explanation + a
--      fresh set of questions, then stores the result through
--      save_homework_grade (SECURITY DEFINER; validates ownership, score
--      range and assignment total; the client NEVER writes grades directly).
--      It also stores the AI's new_version questions on the submission so
--      the student can open the fresh version from the result view.
--   4) save_homework_grade inserts one notification row for the teacher and
--      one for each linked parent (parent_children). In-app only — NO
--      WhatsApp send is attempted anywhere (real WhatsApp delivery is
--      still unproven; same rule as the stopped-student follow-up).
--   5) the teacher stays the final authority: grade_homework lets him
--      correct/override an AI grade or grade manually when AI is down
--      (graded_by = 'teacher').
--   6) if AI is unavailable the submission stays 'pending_correction' and
--      the site shows a plain "AI temporarily unavailable" message with NO
--      invented grade; the teacher then grades it manually.
--
-- PRIVACY: the Edge Function prompt contains ONLY questions + answers +
-- subject/level — no names, phones or personal data. Notifications carry
-- only the student's FIRST name (never the phone/email) and the score.

-- ---------------------------------------------------------------------------
-- 0) Tables
-- ---------------------------------------------------------------------------
create table if not exists public.homework_assignments (
  id                   uuid primary key default gen_random_uuid(),
  teacher_code         text not null,
  student_code         text not null,
  subject              text not null,
  title                text not null,
  questions            jsonb not null,
  total_points         int not null check (total_points > 0),
  due_at               timestamptz,
  parent_assignment_id uuid references public.homework_assignments(id),
  status               text not null default 'active'
                       check (status in ('active', 'closed')),
  created_at           timestamptz not null default now()
);
alter table public.homework_assignments enable row level security;
create index if not exists hw_assign_teacher_idx
  on public.homework_assignments (teacher_code, created_at desc);
create index if not exists hw_assign_student_idx
  on public.homework_assignments (student_code, created_at desc);
create index if not exists hw_assign_parent_idx
  on public.homework_assignments (parent_assignment_id);

create table if not exists public.homework_submissions (
  id              uuid primary key default gen_random_uuid(),
  assignment_id   uuid not null references public.homework_assignments(id),
  student_code    text not null,
  answers         jsonb not null,
  score           numeric,
  total_points    int,
  errors          jsonb,
  ai_explanation  text,
  new_version     jsonb,
  status          text not null default 'pending_correction'
                  check (status in ('pending_correction', 'graded', 'teacher_overridden')),
  graded_by       text check (graded_by in ('ai', 'teacher')),
  graded_at       timestamptz,
  created_at      timestamptz not null default now(),
  unique (assignment_id, student_code)
);
alter table public.homework_submissions enable row level security;
create index if not exists hw_sub_assignment_idx
  on public.homework_submissions (assignment_id);
create index if not exists hw_sub_student_idx
  on public.homework_submissions (student_code, created_at desc);

create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_code  text not null,
  role       text not null,
  kind       text not null,
  title      text not null,
  body       text not null,
  link       text,
  ref_id     uuid,
  is_read    boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.notifications enable row level security;
create index if not exists notif_user_idx
  on public.notifications (user_code, created_at desc);
-- one notification per (user, kind, ref): re-grading never spams.
create unique index if not exists notif_dedupe_idx
  on public.notifications (user_code, kind, ref_id) where ref_id is not null;

-- ---------------------------------------------------------------------------
-- 1) Helpers
-- ---------------------------------------------------------------------------
-- Is this student the teacher's? True when a non-cancelled booking links
-- them, or the student was referred by this teacher. (Same link the
-- teacher-students tab uses: bookings.)
create or replace function public.mk_hw_is_teacher_student(
  p_teacher_code text, p_student_code text
)
returns boolean
language sql
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.bookings b
    where upper(b.teacher_code) = upper(p_teacher_code)
      and upper(b.student_code) = upper(p_student_code)
      and coalesce(b.cancelled, false) = false
  ) or exists (
    select 1 from public.students s
    where upper(s.code) = upper(p_student_code)
      and upper(s.referring_teacher_code) = upper(p_teacher_code)
  );
$$;

-- Validate a questions array: 1..20 questions; mcq needs 2..6 options and a
-- correct index in range; short needs a non-empty expected answer.
create or replace function public.mk_hw_validate_questions(p_questions jsonb)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n int;
  v_q jsonb;
  v_type text;
  v_opts jsonb;
  v_correct int;
  v_expected text;
  i int;
begin
  if p_questions is null or jsonb_typeof(p_questions) <> 'array' then
    raise exception 'questions must be an array';
  end if;
  v_n := jsonb_array_length(p_questions);
  if v_n < 1 or v_n > 20 then
    raise exception 'questions count must be 1..20';
  end if;
  for i in 0..v_n - 1 loop
    v_q := p_questions -> i;
    if jsonb_typeof(v_q) <> 'object'
       or coalesce(nullif(btrim(v_q ->> 'q'), ''), '') = '' then
      raise exception 'question % must have text', i;
    end if;
    v_type := coalesce(v_q ->> 'type', 'mcq');
    if v_type = 'mcq' then
      v_opts := v_q -> 'options';
      if v_opts is null or jsonb_typeof(v_opts) <> 'array'
         or jsonb_array_length(v_opts) < 2
         or jsonb_array_length(v_opts) > 6 then
        raise exception 'mcq question % needs 2..6 options', i;
      end if;
      v_correct := (v_q ->> 'correct')::int;
      if v_correct is null or v_correct < 0
         or v_correct >= jsonb_array_length(v_opts) then
        raise exception 'mcq question % needs a valid correct index', i;
      end if;
    elsif v_type = 'short' then
      v_expected := v_q ->> 'expected';
      if coalesce(nullif(btrim(v_expected), ''), '') = '' then
        raise exception 'short question % needs an expected answer', i;
      end if;
    else
      raise exception 'question % has unknown type', i;
    end if;
  end loop;
  return v_n;
end;
$$;

-- Insert a notification unless one already exists for (user, kind, ref).
create or replace function public.mk_hw_notify(
  p_user_code text, p_role text, p_kind text,
  p_title text, p_body text, p_link text, p_ref_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.notifications
    (user_code, role, kind, title, body, link, ref_id)
  values (upper(p_user_code), p_role, p_kind, p_title, p_body, p_link, p_ref_id)
  on conflict (user_code, kind, ref_id) where ref_id is not null do nothing;
end;
$$;

-- Notify teacher + linked parents about a graded submission.
create or replace function public.mk_hw_notify_graded(p_submission_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sub public.homework_submissions%rowtype;
  v_asg public.homework_assignments%rowtype;
  v_student_name text;
  v_title text;
  v_body text;
  v_parent record;
begin
  select * into v_sub from public.homework_submissions where id = p_submission_id;
  if v_sub is null then return; end if;
  select * into v_asg from public.homework_assignments where id = v_sub.assignment_id;
  if v_asg is null then return; end if;
  select full_name into v_student_name from public.accounts
    where upper(code) = upper(v_sub.student_code) limit 1;
  v_student_name := coalesce(nullif(split_part(coalesce(v_student_name, ''), ' ', 1), ''), 'طالب');
  v_title := 'واجب ' || v_asg.subject || ' اتصحح';
  v_body := v_student_name || ' سلّم الواجب "' || v_asg.title || '" — الدرجة '
    || coalesce(v_sub.score::text, '?') || ' من ' || coalesce(v_sub.total_points::text, '?')
    || '. الأخطاء والشرح موجودين في صفحة الواجب.';
  perform public.mk_hw_notify(
    v_asg.teacher_code, 'teacher', 'homework_graded',
    v_title, v_body, '/student-center', p_submission_id);
  for v_parent in
    select parent_code from public.parent_children
    where upper(student_code) = upper(v_sub.student_code)
      and coalesce(verified, true) = true
  loop
    perform public.mk_hw_notify(
      v_parent.parent_code, 'parent', 'homework_graded',
      v_title, v_body, '/parent', p_submission_id);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2) create_homework — teacher assigns homework to one of HIS students.
-- ---------------------------------------------------------------------------
create or replace function public.create_homework(
  p_teacher_code text, p_hash text,
  p_student_code text, p_subject text, p_title text,
  p_questions jsonb, p_total_points int default null,
  p_due_at timestamptz default null
)
returns public.homework_assignments
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n int;
  v_total int;
  v_row public.homework_assignments;
begin
  if public.mk_verify_account(p_teacher_code, p_hash) is distinct from 'teacher' then
    raise exception 'not authorized';
  end if;
  if not public.mk_hw_is_teacher_student(p_teacher_code, p_student_code) then
    raise exception 'student is not yours';
  end if;
  if coalesce(nullif(btrim(p_subject), ''), '') = ''
     or coalesce(nullif(btrim(p_title), ''), '') = '' then
    raise exception 'subject and title are required';
  end if;
  v_n := public.mk_hw_validate_questions(p_questions);
  v_total := coalesce(p_total_points, v_n);
  if v_total <= 0 then raise exception 'total_points must be > 0'; end if;
  insert into public.homework_assignments
    (teacher_code, student_code, subject, title, questions, total_points, due_at)
  values (upper(p_teacher_code), upper(p_student_code), btrim(p_subject),
          btrim(p_title), p_questions, v_total, p_due_at)
  returning * into v_row;
  return v_row;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3) create_homework_retry — student opens the NEW version of a graded
--    homework. New assignment, same teacher/subject/total, parent link kept.
-- ---------------------------------------------------------------------------
create or replace function public.create_homework_retry(
  p_student_code text, p_student_hash text,
  p_submission_id uuid, p_questions jsonb
)
returns public.homework_assignments
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sub public.homework_submissions%rowtype;
  v_asg public.homework_assignments%rowtype;
  v_n int;
  v_row public.homework_assignments;
begin
  if public.mk_verify_account(p_student_code, p_student_hash) is distinct from 'student' then
    raise exception 'not authorized';
  end if;
  select * into v_sub from public.homework_submissions where id = p_submission_id;
  if v_sub is null or upper(v_sub.student_code) <> upper(p_student_code) then
    raise exception 'submission not found';
  end if;
  if v_sub.status not in ('graded', 'teacher_overridden') then
    raise exception 'homework is not graded yet';
  end if;
  select * into v_asg from public.homework_assignments where id = v_sub.assignment_id;
  if v_asg is null then raise exception 'assignment not found'; end if;
  v_n := public.mk_hw_validate_questions(p_questions);
  insert into public.homework_assignments
    (teacher_code, student_code, subject, title, questions, total_points,
     parent_assignment_id)
  values (v_asg.teacher_code, v_asg.student_code, v_asg.subject,
          v_asg.title || ' — نسخة جديدة', p_questions, v_asg.total_points,
          v_asg.id)
  returning * into v_row;
  return v_row;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4) list_teacher_homework / list_student_homework
-- ---------------------------------------------------------------------------
create or replace function public.list_teacher_homework(
  p_code text, p_hash text
)
returns table (
  assignment_id uuid, student_code text, student_name text,
  subject text, title text, total_points int,
  due_at timestamptz, created_at timestamptz,
  parent_assignment_id uuid, questions jsonb, submission jsonb
)
language sql
security definer
set search_path = public
as $$
  select a.id, a.student_code,
         coalesce(acc.full_name, a.student_code),
         a.subject, a.title, a.total_points, a.due_at, a.created_at,
         a.parent_assignment_id, a.questions,
         (select row_to_json(s) from public.homework_submissions s
           where s.assignment_id = a.id limit 1)
  from public.homework_assignments a
  left join public.accounts acc on upper(acc.code) = upper(a.student_code)
  where public.mk_verify_account(p_code, p_hash) = 'teacher'
    and upper(a.teacher_code) = upper(p_code)
  order by a.created_at desc;
$$;

create or replace function public.list_student_homework(
  p_code text, p_hash text
)
returns table (
  assignment_id uuid, teacher_code text, teacher_name text,
  subject text, title text, total_points int,
  due_at timestamptz, created_at timestamptz,
  parent_assignment_id uuid, retry_assignment_id uuid,
  questions jsonb, submission jsonb
)
language sql
security definer
set search_path = public
as $$
  select a.id, a.teacher_code,
         coalesce(acc.full_name, a.teacher_code),
         a.subject, a.title, a.total_points, a.due_at, a.created_at,
         a.parent_assignment_id,
         (select r.id from public.homework_assignments r
           where r.parent_assignment_id = a.id
           order by r.created_at desc limit 1),
         a.questions,
         (select row_to_json(s) from public.homework_submissions s
           where s.assignment_id = a.id limit 1)
  from public.homework_assignments a
  left join public.accounts acc on upper(acc.code) = upper(a.teacher_code)
  where public.mk_verify_account(p_code, p_hash) = 'student'
    and upper(a.student_code) = upper(p_code)
  order by a.created_at desc;
$$;

-- ---------------------------------------------------------------------------
-- 5) submit_homework — student submits answers. Status pending_correction;
--    correction happens via the Edge Function, never here.
-- ---------------------------------------------------------------------------
create or replace function public.submit_homework(
  p_student_code text, p_hash text,
  p_assignment_id uuid, p_answers jsonb
)
returns public.homework_submissions
language plpgsql
security definer
set search_path = public
as $$
declare
  v_asg public.homework_assignments%rowtype;
  v_row public.homework_submissions;
begin
  if public.mk_verify_account(p_student_code, p_hash) is distinct from 'student' then
    raise exception 'not authorized';
  end if;
  select * into v_asg from public.homework_assignments where id = p_assignment_id;
  if v_asg is null or upper(v_asg.student_code) <> upper(p_student_code) then
    raise exception 'assignment not found';
  end if;
  if v_asg.status is distinct from 'active' then
    raise exception 'assignment is closed';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array'
     or jsonb_array_length(p_answers) <> jsonb_array_length(v_asg.questions) then
    raise exception 'answers must match the questions count';
  end if;
  insert into public.homework_submissions
    (assignment_id, student_code, answers, status)
  values (p_assignment_id, upper(p_student_code), p_answers, 'pending_correction')
  returning * into v_row;
  return v_row;
exception when unique_violation then
  raise exception 'already submitted';
end;
$$;

-- ---------------------------------------------------------------------------
-- 6) save_homework_grade — stores the Edge Function (AI) result.
--    Caller MUST be the student who owns the submission. Validates the
--    score range and the assignment total. The client never writes grades
--    directly to the table. Notifications go to teacher + linked parents.
-- ---------------------------------------------------------------------------
create or replace function public.save_homework_grade(
  p_student_code text, p_hash text,
  p_submission_id uuid, p_score numeric, p_total int,
  p_errors jsonb, p_ai_explanation text, p_new_version jsonb default null
)
returns public.homework_submissions
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sub public.homework_submissions%rowtype;
  v_asg public.homework_assignments%rowtype;
  v_row public.homework_submissions;
  i int;
begin
  if public.mk_verify_account(p_student_code, p_hash) is distinct from 'student' then
    raise exception 'not authorized';
  end if;
  select * into v_sub from public.homework_submissions where id = p_submission_id;
  if v_sub is null or upper(v_sub.student_code) <> upper(p_student_code) then
    raise exception 'submission not found';
  end if;
  if v_sub.status is distinct from 'pending_correction' then
    raise exception 'submission already graded';
  end if;
  select * into v_asg from public.homework_assignments where id = v_sub.assignment_id;
  if v_asg is null then raise exception 'assignment not found'; end if;
  if p_total is distinct from v_asg.total_points then
    raise exception 'total does not match the assignment';
  end if;
  if p_score is null or p_score < 0 or p_score > p_total then
    raise exception 'score out of range';
  end if;
  if p_errors is not null and jsonb_typeof(p_errors) <> 'array' then
    raise exception 'errors must be an array';
  end if;
  if p_new_version is not null
     and (jsonb_typeof(p_new_version) <> 'array'
          or jsonb_array_length(p_new_version) <> jsonb_array_length(v_asg.questions)) then
    raise exception 'new_version must match the questions count';
  end if;
  if p_errors is not null then
    for i in 0..jsonb_array_length(p_errors) - 1 loop
      if (p_errors -> i ->> 'q') is null
         or (p_errors -> i ->> 'q')::int < 0
         or (p_errors -> i ->> 'q')::int >= jsonb_array_length(v_asg.questions) then
        raise exception 'error question index out of range';
      end if;
    end loop;
  end if;
  update public.homework_submissions
  set score = p_score, total_points = p_total,
      errors = coalesce(p_errors, '[]'::jsonb),
      ai_explanation = nullif(btrim(coalesce(p_ai_explanation, '')), ''),
      new_version = p_new_version,
      status = 'graded', graded_by = 'ai', graded_at = now()
  where id = p_submission_id
  returning * into v_row;
  perform public.mk_hw_notify_graded(p_submission_id);
  return v_row;
end;
$$;

-- ---------------------------------------------------------------------------
-- 7) grade_homework — teacher override / manual grading. The teacher is
--    the final authority (same pattern as teacher-confirms-attendance).
--    Works on a pending submission (manual grading when AI is down) and on
--    a graded one (override). Notifications are inserted only if none
--    exist yet for this submission (mk_hw_notify dedupes).
-- ---------------------------------------------------------------------------
create or replace function public.grade_homework(
  p_teacher_code text, p_hash text,
  p_submission_id uuid, p_score numeric, p_total int,
  p_errors jsonb, p_ai_explanation text
)
returns public.homework_submissions
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sub public.homework_submissions%rowtype;
  v_asg public.homework_assignments%rowtype;
  v_row public.homework_submissions;
  i int;
begin
  if public.mk_verify_account(p_teacher_code, p_hash) is distinct from 'teacher' then
    raise exception 'not authorized';
  end if;
  select * into v_sub from public.homework_submissions where id = p_submission_id;
  if v_sub is null then raise exception 'submission not found'; end if;
  select * into v_asg from public.homework_assignments where id = v_sub.assignment_id;
  if v_asg is null or upper(v_asg.teacher_code) <> upper(p_teacher_code) then
    raise exception 'not your homework';
  end if;
  if p_total is distinct from v_asg.total_points then
    raise exception 'total does not match the assignment';
  end if;
  if p_score is null or p_score < 0 or p_score > p_total then
    raise exception 'score out of range';
  end if;
  if p_errors is not null and jsonb_typeof(p_errors) <> 'array' then
    raise exception 'errors must be an array';
  end if;
  if p_errors is not null then
    for i in 0..jsonb_array_length(p_errors) - 1 loop
      if (p_errors -> i ->> 'q') is null
         or (p_errors -> i ->> 'q')::int < 0
         or (p_errors -> i ->> 'q')::int >= jsonb_array_length(v_asg.questions) then
        raise exception 'error question index out of range';
      end if;
    end loop;
  end if;
  update public.homework_submissions
  set score = p_score, total_points = p_total,
      errors = coalesce(p_errors, '[]'::jsonb),
      ai_explanation = coalesce(nullif(btrim(coalesce(p_ai_explanation, '')), ''),
                                ai_explanation),
      status = 'teacher_overridden', graded_by = 'teacher', graded_at = now()
  where id = p_submission_id
  returning * into v_row;
  perform public.mk_hw_notify_graded(p_submission_id);
  return v_row;
end;
$$;

-- ---------------------------------------------------------------------------
-- 8) student_homework_points — homework component of the 100-point rating.
--    Settled weight: 20 (guide: الواجبات في موعدها 20%). Average score
--    ratio over graded submissions x 20, rounded to 1 decimal, never < 0.
--    NULL points when the student has no graded submission yet.
-- ---------------------------------------------------------------------------
create or replace function public.student_homework_points(
  p_student_code text
)
returns table (points numeric, graded_count int, avg_ratio numeric)
language sql
security definer
set search_path = public
as $$
  select
    case when count(*) = 0 then null
         else greatest(0, round(20 * avg(s.score / nullif(s.total_points, 0)), 1))
    end,
    count(*)::int,
    case when count(*) = 0 then null
         else round(avg(s.score / nullif(s.total_points, 0)), 3)
    end
  from public.homework_submissions s
  where upper(s.student_code) = upper(p_student_code)
    and s.status in ('graded', 'teacher_overridden')
    and s.score is not null and s.total_points > 0;
$$;

-- ---------------------------------------------------------------------------
-- 9) Notifications — in-app only. No WhatsApp send anywhere.
-- ---------------------------------------------------------------------------
create or replace function public.list_notifications(
  p_code text, p_hash text, p_role text
)
returns table (
  id uuid, kind text, title text, body text, link text,
  is_read boolean, created_at timestamptz
)
language sql
security definer
set search_path = public
as $$
  select n.id, n.kind, n.title, n.body, n.link, n.is_read, n.created_at
  from public.notifications n
  where public.mk_verify_account(p_code, p_hash) = p_role
    and upper(n.user_code) = upper(p_code)
    and n.role = p_role
  order by n.created_at desc
  limit 30;
$$;

create or replace function public.mark_notification_read(
  p_code text, p_hash text, p_id uuid
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is null then raise exception 'not authorized'; end if;
  update public.notifications set is_read = true
  where id = p_id and upper(user_code) = upper(p_code);
  return found;
end;
$$;

-- Manual re-notify (admin/teacher use; dedupes by the unique index).
create or replace function public.notify_homework_graded(
  p_teacher_code text, p_teacher_hash text, p_submission_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_asg public.homework_assignments%rowtype;
  v_sub public.homework_submissions%rowtype;
begin
  if public.mk_verify_account(p_teacher_code, p_teacher_hash) is distinct from 'teacher' then
    raise exception 'not authorized';
  end if;
  select * into v_sub from public.homework_submissions where id = p_submission_id;
  if v_sub is null then raise exception 'submission not found'; end if;
  select * into v_asg from public.homework_assignments where id = v_sub.assignment_id;
  if v_asg is null or upper(v_asg.teacher_code) <> upper(p_teacher_code) then
    raise exception 'not your homework';
  end if;
  perform public.mk_hw_notify_graded(p_submission_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- 10) Grants
-- ---------------------------------------------------------------------------
grant execute on function public.mk_hw_is_teacher_student(text, text) to anon;
grant execute on function public.mk_hw_validate_questions(jsonb) to anon;
grant execute on function public.mk_hw_notify(text, text, text, text, text, text, uuid) to anon;
grant execute on function public.mk_hw_notify_graded(uuid) to anon;
grant execute on function public.create_homework(text, text, text, text, text, jsonb, int, timestamptz) to anon;
grant execute on function public.create_homework_retry(text, text, uuid, jsonb) to anon;
grant execute on function public.list_teacher_homework(text, text) to anon;
grant execute on function public.list_student_homework(text, text) to anon;
grant execute on function public.submit_homework(text, text, uuid, jsonb) to anon;
grant execute on function public.save_homework_grade(text, text, uuid, numeric, int, jsonb, text, jsonb) to anon;
grant execute on function public.grade_homework(text, text, uuid, numeric, int, jsonb, text) to anon;
grant execute on function public.student_homework_points(text) to anon;
grant execute on function public.list_notifications(text, text, text) to anon;
grant execute on function public.mark_notification_read(text, text, uuid) to anon;
grant execute on function public.notify_homework_graded(text, text, uuid) to anon;
