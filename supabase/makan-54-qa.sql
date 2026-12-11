-- ============================================================================
-- makan-54 — QA batch (Wael live test 2026-12-11 01:48 EET)
-- ----------------------------------------------------------------------------
-- HOW TO RUN: paste the WHOLE file into the Supabase SQL editor and run it.
-- Defensive throughout: IF NOT EXISTS / CREATE OR REPLACE / DO blocks that
-- check pg_proc / information_schema first. Nothing is dropped except the
-- two list_teachers* functions, which are re-created atomically with the
-- exact makan-46 bodies + photo_url/cover_url appended (same pattern as
-- makan-46 §7/§8). No tables or data are dropped. No test data.
--
-- DELIBERATELY NOT TOUCHED (server-side only, bodies live in the dashboard):
--   login / login_email / save_teacher_profile / admin_set_teacher_status /
--   admin_update_account / get_my_account / list_bookings_admin /
--   submit_teacher_request + friends IF they already exist live.
-- The site-side pending-login gate (Stage 2) enforces the login rule, and
-- the teacher_requests RPCs below are created ONLY when pg_proc has no
-- function of that name — so a live definition is never overwritten.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- §1) New columns (media + parent referral + agent docs/payout)
-- ----------------------------------------------------------------------------
alter table public.teachers add column if not exists photo_url text;
alter table public.teachers add column if not exists cover_url text;

alter table public.students add column if not exists photo_url text;
alter table public.students add column if not exists cover_url text;

alter table public.parents add column if not exists photo_url text;
alter table public.parents add column if not exists referring_teacher_code text;

alter table public.agents add column if not exists id_front_path text;
alter table public.agents add column if not exists id_back_path text;
alter table public.agents add column if not exists payout_method text default 'instapay';
alter table public.agents add column if not exists payout_details text;

-- ----------------------------------------------------------------------------
-- §2) Storage buckets: teacher-media (profile/cover photos) + teacher-files
--    (booklet PDFs). Public read; anon insert (site uploads with anon key).
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('teacher-media', 'teacher-media', true)
on conflict (id) do nothing;

insert into storage.buckets (id, name, public)
values ('teacher-files', 'teacher-files', true)
on conflict (id) do nothing;

drop policy if exists "teacher_media_insert" on storage.objects;
create policy "teacher_media_insert" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'teacher-media');

drop policy if exists "teacher_media_read" on storage.objects;
create policy "teacher_media_read" on storage.objects
  for select to anon, authenticated
  using (bucket_id = 'teacher-media');

drop policy if exists "teacher_files_insert" on storage.objects;
create policy "teacher_files_insert" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'teacher-files');

drop policy if exists "teacher_files_read" on storage.objects;
create policy "teacher_files_read" on storage.objects
  for select to anon, authenticated
  using (bucket_id = 'teacher-files');

-- §2b) teacher-docs: widen the insert policy so AG-… paths (agent ID photos,
--     uploaded with the same mkUploadTeacherDoc helper) are accepted too.
--     The old policy required name LIKE 'MK-%' and would reject them.
drop policy if exists "teacher_docs_insert" on storage.objects;
create policy "teacher_docs_insert" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'teacher-docs'
              and (name like 'MK-%' or name like 'AG-%'));

-- ----------------------------------------------------------------------------
-- §3) Teacher media: save photo/cover on the teacher row.
--    Called by the site as save_teacher_media(p_code, p_hash,
--    p_photo_url, p_cover_url). null = leave unchanged; "" = clear.
-- ----------------------------------------------------------------------------
create or replace function public.save_teacher_media(
  p_code text, p_hash text, p_photo_url text default null,
  p_cover_url text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  r public.teachers%rowtype;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is null or v_role <> 'teacher' then
    raise exception 'unauthorized';
  end if;
  update public.teachers
     set photo_url = case when p_photo_url is null then photo_url else nullif(btrim(p_photo_url), '') end,
         cover_url = case when p_cover_url is null then cover_url else nullif(btrim(p_cover_url), '') end
   where upper(code) = upper(p_code)
  returning * into r;
  if r is null then raise exception 'teacher_not_found'; end if;
  return jsonb_build_object('code', r.code, 'photo_url', r.photo_url, 'cover_url', r.cover_url);
end;
$$;
grant execute on function public.save_teacher_media(text, text, text, text) to anon;

-- ----------------------------------------------------------------------------
-- §4) Student media: get + save photo/cover on the student row.
-- ----------------------------------------------------------------------------
create or replace function public.get_student_media(p_code text, p_hash text)
returns table (photo_url text, cover_url text)
language sql
security definer
set search_path = public
as $$
  select s.photo_url, s.cover_url
  from public.students s
  where upper(s.code) = upper(p_code)
    and public.mk_verify_account(p_code, p_hash) = 'student'
  limit 1;
$$;
grant execute on function public.get_student_media(text, text) to anon;

create or replace function public.save_student_media(
  p_code text, p_hash text, p_photo_url text default null,
  p_cover_url text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  r public.students%rowtype;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is null or v_role <> 'student' then
    raise exception 'unauthorized';
  end if;
  update public.students
     set photo_url = case when p_photo_url is null then photo_url else nullif(btrim(p_photo_url), '') end,
         cover_url = case when p_cover_url is null then cover_url else nullif(btrim(p_cover_url), '') end
   where upper(code) = upper(p_code)
  returning * into r;
  if r is null then raise exception 'student_not_found'; end if;
  return jsonb_build_object('code', r.code, 'photo_url', r.photo_url, 'cover_url', r.cover_url);
end;
$$;
grant execute on function public.save_student_media(text, text, text, text) to anon;

-- ----------------------------------------------------------------------------
-- §5) Parent media + profile: get photo / save name + phone + photo.
--    Phone is written to accounts.phone — the same column the admin teacher/
--    parent view already reads (mkMapAdm), so a changed number shows up in
--    the admin panel with no admin-side change.
-- ----------------------------------------------------------------------------
create or replace function public.get_parent_media(p_code text, p_hash text)
returns table (photo_url text)
language sql
security definer
set search_path = public
as $$
  select s.photo_url
  from public.parents s
  where upper(s.code) = upper(p_code)
    and public.mk_verify_account(p_code, p_hash) = 'parent'
  limit 1;
$$;
grant execute on function public.get_parent_media(text, text) to anon;

create or replace function public.save_parent_profile(
  p_code text, p_hash text, p_full_name text default null,
  p_phone text default null, p_photo_url text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  r public.parents%rowtype;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is null or v_role <> 'parent' then
    raise exception 'unauthorized';
  end if;
  update public.accounts
     set full_name = coalesce(nullif(btrim(p_full_name), ''), full_name),
         phone = case when p_phone is null then phone else nullif(btrim(p_phone), '') end
   where upper(code) = upper(p_code);
  update public.parents
     set photo_url = case when p_photo_url is null then photo_url else nullif(btrim(p_photo_url), '') end
   where upper(code) = upper(p_code)
  returning * into r;
  if r is null then raise exception 'parent_not_found'; end if;
  return jsonb_build_object('code', r.code, 'photo_url', r.photo_url);
end;
$$;
grant execute on function public.save_parent_profile(text, text, text, text, text) to anon;

-- ----------------------------------------------------------------------------
-- §6) Teacher account update (phone + name) — teacher-scoped.
--    The site Settings page saves the phone through this RPC; the admin
--    panel already reads accounts.phone, so the new number is visible there.
-- ----------------------------------------------------------------------------
create or replace function public.update_teacher_account(
  p_code text, p_hash text, p_phone text default null,
  p_full_name text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  r public.accounts%rowtype;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is null or v_role <> 'teacher' then
    raise exception 'unauthorized';
  end if;
  update public.accounts
     set phone = case when p_phone is null then phone else nullif(btrim(p_phone), '') end,
         full_name = coalesce(nullif(btrim(p_full_name), ''), full_name)
   where upper(code) = upper(p_code)
  returning * into r;
  if r is null then raise exception 'account_not_found'; end if;
  return jsonb_build_object('code', r.code, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email);
end;
$$;
grant execute on function public.update_teacher_account(text, text, text, text) to anon;

-- ----------------------------------------------------------------------------
-- §7) Agent docs + settings + self-delete + approval gate.
-- ----------------------------------------------------------------------------
create or replace function public.save_agent_docs(
  p_code text, p_hash text,
  p_id_front_path text default null, p_id_back_path text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.agents%rowtype;
begin
  select * into r from public.agents
   where upper(code) = upper(p_code) and password_hash = p_hash;
  if r is null then raise exception 'unauthorized'; end if;
  update public.agents
     set id_front_path = coalesce(p_id_front_path, id_front_path),
         id_back_path = coalesce(p_id_back_path, id_back_path)
   where upper(code) = upper(p_code)
  returning * into r;
  return jsonb_build_object(
    'code', r.code,
    'id_front_path', r.id_front_path,
    'id_back_path', r.id_back_path,
    'docs_complete', (r.id_front_path is not null and btrim(r.id_front_path) <> ''
                      and r.id_back_path is not null and btrim(r.id_back_path) <> '')
  );
end;
$$;
grant execute on function public.save_agent_docs(text, text, text, text) to anon;

create or replace function public.agent_docs_status(p_code text, p_hash text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.agents%rowtype;
begin
  select * into r from public.agents
   where upper(code) = upper(p_code) and password_hash = p_hash;
  if r is null then raise exception 'unauthorized'; end if;
  return jsonb_build_object(
    'code', r.code,
    'id_front_path', r.id_front_path,
    'id_back_path', r.id_back_path,
    'docs_complete', (r.id_front_path is not null and btrim(r.id_front_path) <> ''
                      and r.id_back_path is not null and btrim(r.id_back_path) <> '')
  );
end;
$$;
grant execute on function public.agent_docs_status(text, text) to anon;

create or replace function public.get_agent_settings(p_code text, p_hash text)
returns table (payout_method text, payout_details text)
language sql
security definer
set search_path = public
as $$
  select a.payout_method, a.payout_details
  from public.agents a
  where upper(a.code) = upper(p_code) and a.password_hash = p_hash
  limit 1;
$$;
grant execute on function public.get_agent_settings(text, text) to anon;

create or replace function public.update_agent_settings(
  p_code text, p_hash text,
  p_payout_method text default null, p_payout_details text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.agents%rowtype;
begin
  select * into r from public.agents
   where upper(code) = upper(p_code) and password_hash = p_hash;
  if r is null then raise exception 'unauthorized'; end if;
  if p_payout_method is not null
     and p_payout_method not in ('instapay', 'bank', 'wallet') then
    raise exception 'invalid_payout_method';
  end if;
  update public.agents
     set payout_method = coalesce(p_payout_method, payout_method),
         payout_details = case when p_payout_details is null then payout_details
                               else nullif(btrim(p_payout_details), '') end
   where upper(code) = upper(p_code)
  returning * into r;
  return jsonb_build_object('code', r.code, 'payout_method', r.payout_method, 'payout_details', r.payout_details);
end;
$$;
grant execute on function public.update_agent_settings(text, text, text, text) to anon;

create or replace function public.agent_delete_account(p_code text, p_hash text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.agents%rowtype;
begin
  select * into r from public.agents
   where upper(code) = upper(p_code) and password_hash = p_hash;
  if r is null then raise exception 'unauthorized'; end if;
  -- Self-delete mirrors admin delete (makan-48/50): the agent's commission
  -- stops and goes to the platform; teachers/students under him keep their
  -- independent accounts. Ledger rows already settled stay as recorded.
  update public.agents
     set status = 'deleted'
   where upper(code) = upper(p_code);
  return jsonb_build_object('code', r.code, 'status', 'deleted');
end;
$$;
grant execute on function public.agent_delete_account(text, text) to anon;

-- §7b) Data-layer gate: an agent CANNOT be approved until ID front+back
--      exist — mirrors teachers_approval_docs_trg (makan-52). Fires on the
--      underlying UPDATE whatever RPC performs it (incl. the server-side
--      admin_set_agent_status), so the UI can never bypass it.
create or replace function public.agents_require_docs_on_approve()
returns trigger
language plpgsql
as $$
begin
  if new.status = 'approved' and old.status is distinct from 'approved' then
    if new.id_front_path is null or btrim(new.id_front_path) = ''
       or new.id_back_path is null or btrim(new.id_back_path) = '' then
      raise exception 'agent_docs_incomplete';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists agents_approval_docs_trg on public.agents;
create trigger agents_approval_docs_trg
  before update of status on public.agents
  for each row execute function public.agents_require_docs_on_approve();

-- ----------------------------------------------------------------------------
-- §8) Chat: messages table + send/list RPCs.
--    Senders are accounts roles (teacher/parent/student); the admin is
--    ADM-0001. RLS is on and the RPCs are security definer, so the site
--    reaches the table only through these functions (anon key).
-- ----------------------------------------------------------------------------
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  sender_code text not null,
  receiver_code text not null,
  booking_id uuid,
  body text not null,
  created_at timestamptz not null default now()
);
alter table public.messages enable row level security;

create or replace function public.send_message(
  p_code text, p_hash text, p_receiver_code text,
  p_body text, p_booking_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  v_id uuid;
begin
  v_role := public.mk_verify_account(p_code, p_hash);
  if v_role is null then raise exception 'unauthorized'; end if;
  if p_receiver_code is null or btrim(p_receiver_code) = '' then
    raise exception 'missing_receiver';
  end if;
  if p_body is null or btrim(p_body) = '' then
    raise exception 'empty_message';
  end if;
  insert into public.messages (sender_code, receiver_code, booking_id, body)
  values (upper(p_code), upper(p_receiver_code), p_booking_id, btrim(p_body))
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'sender_code', upper(p_code),
                            'receiver_code', upper(p_receiver_code), 'body', btrim(p_body));
end;
$$;
grant execute on function public.send_message(text, text, text, text, uuid) to anon;

create or replace function public.list_messages(p_code text, p_hash text, p_other_code text)
returns setof public.messages
language sql
security definer
set search_path = public
as $$
  select m.*
  from public.messages m
  where public.mk_verify_account(p_code, p_hash) is not null
    and ((upper(m.sender_code) = upper(p_code) and upper(m.receiver_code) = upper(p_other_code))
         or (upper(m.sender_code) = upper(p_other_code) and upper(m.receiver_code) = upper(p_code)))
  order by m.created_at asc;
$$;
grant execute on function public.list_messages(text, text, text) to anon;

-- ----------------------------------------------------------------------------
-- §9) Booklet / offer / ad requests — created ONLY if they do not already
--    exist live (the site calls them, but no workspace SQL defines them).
--    Each DO block checks pg_proc first, so a live definition is never
--    overwritten. Table itself is IF NOT EXISTS.
-- ----------------------------------------------------------------------------
create table if not exists public.teacher_requests (
  id uuid primary key default gen_random_uuid(),
  teacher_code text not null,
  teacher_name text,
  kind text not null,
  title text not null,
  meta text,
  proposed_price numeric,
  final_price numeric,
  status text not null default 'قيد المراجعة',
  note text,
  created_at timestamptz not null default now()
);
alter table public.teacher_requests enable row level security;

do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'submit_teacher_request'
  ) then
    create function public.submit_teacher_request(
      p_code text, p_hash text, p_kind text, p_title text,
      p_meta text default '', p_proposed_price numeric default null
    )
    returns jsonb
    language plpgsql
    security definer
    set search_path = public
    as $fn$
    declare
      v_role text;
      v_name text;
      r public.teacher_requests%rowtype;
    begin
      v_role := public.mk_verify_account(p_code, p_hash);
      if v_role is null or v_role <> 'teacher' then
        raise exception 'unauthorized';
      end if;
      select full_name into v_name from public.accounts where upper(code) = upper(p_code);
      insert into public.teacher_requests (teacher_code, teacher_name, kind, title, meta, proposed_price)
      values (upper(p_code), v_name, p_kind, btrim(p_title), coalesce(p_meta, ''), p_proposed_price)
      returning * into r;
      return to_jsonb(r);
    end;
    $fn$;
    grant execute on function public.submit_teacher_request(text, text, text, text, text, numeric) to anon;
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'list_my_requests'
  ) then
    create function public.list_my_requests(p_code text, p_hash text)
    returns setof public.teacher_requests
    language sql
    security definer
    set search_path = public
    as $fn$
      select r.*
      from public.teacher_requests r
      where public.mk_verify_account(p_code, p_hash) = 'teacher'
        and upper(r.teacher_code) = upper(p_code)
      order by r.created_at desc;
    $fn$;
    grant execute on function public.list_my_requests(text, text) to anon;
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'list_teacher_requests'
  ) then
    create function public.list_teacher_requests(p_admin_code text, p_admin_hash text)
    returns setof public.teacher_requests
    language sql
    security definer
    set search_path = public
    as $fn$
      select r.*
      from public.teacher_requests r
      where public.mk_verify_admin_owner(p_admin_code, p_admin_hash) is not null
      order by r.created_at desc;
    $fn$;
    grant execute on function public.list_teacher_requests(text, text) to anon;
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'decide_teacher_request'
  ) then
    create function public.decide_teacher_request(
      p_admin_code text, p_admin_hash text, p_id uuid,
      p_status text, p_note text default null, p_final_price numeric default null
    )
    returns jsonb
    language plpgsql
    security definer
    set search_path = public
    as $fn$
    declare
      r public.teacher_requests%rowtype;
    begin
      if public.mk_verify_admin_owner(p_admin_code, p_admin_hash) is null then
        raise exception 'unauthorized';
      end if;
      update public.teacher_requests
         set status = p_status,
             note = p_note,
             final_price = coalesce(p_final_price, final_price)
       where id = p_id
      returning * into r;
      if r is null then raise exception 'request_not_found'; end if;
      return to_jsonb(r);
    end;
    $fn$;
    grant execute on function public.decide_teacher_request(text, text, uuid, text, text, numeric) to anon;
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- §10) list_teachers() + list_teachers_for_viewer() — makan-46 bodies
--      verbatim + photo_url / cover_url appended as the last two columns
--      (28 and 30 columns). DROP + CREATE atomically, same as makan-46 §7/§8.
-- ----------------------------------------------------------------------------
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
  rank_score numeric,
  photo_url text, cover_url text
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
    s.rating, s.reviews, s.improve, s.attend, s.rank_score,
    t.photo_url, t.cover_url
  from public.teachers t
  join public.accounts a on upper(a.code) = upper(t.code)
  left join lateral public.teacher_rating_stats(t.code) s on true
  where a.status = 'active'
    and t.status = 'approved'
    and t.is_listed = true
  order by a.created_at asc;
$$;
grant execute on function public.list_teachers() to anon;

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
  rank_score numeric,
  photo_url text, cover_url text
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
    s.rating, s.reviews, s.improve, s.attend, s.rank_score,
    t.photo_url, t.cover_url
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

-- ============================================================================
-- END makan-54. Verify after running:
--   select column_name from information_schema.columns
--    where table_name in ('teachers','students','parents','agents')
--      and column_name in ('photo_url','cover_url','referring_teacher_code',
--                          'id_front_path','id_back_path','payout_method','payout_details');
--   select proname from pg_proc where proname in
--     ('save_teacher_media','get_student_media','save_student_media',
--      'get_parent_media','save_parent_profile','update_teacher_account',
--      'save_agent_docs','agent_docs_status','get_agent_settings',
--      'update_agent_settings','agent_delete_account','send_message',
--      'list_messages','submit_teacher_request','list_my_requests',
--      'list_teacher_requests','decide_teacher_request');
-- ============================================================================
