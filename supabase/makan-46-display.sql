-- Makan-46 — Display fixes, server side (item 3 of 3)
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (OR REPLACE).
-- WHY: the display fixes in the client (net income on the platform balance
-- card, real values on the standalone wallet page) need stable read paths.
-- These two views are thin wrappers over the makan-46 ledger functions, so
-- the client can read them with a plain PostgREST select (no RPC call) and
-- both paths always agree on the numbers.
--
--   v_platform_balance : gross / shares / NET income + pending / paid.
--                        The platform balance card MUST show net_total.
--   v_teacher_wallet   : one row per teacher (from the ledger and from the
--                        teachers table, so a teacher with no movements yet
--                        still gets a row of zeros): pending / paid / total
--                        earned + last movement date. The standalone wallet
--                        page reads this instead of showing hardcoded 0.
-- NOTE: the audit-log payment-confirmation line already works
-- (confirm_settlement, verified live 2026-12-10) — nothing here touches it.

-- ---------------------------------------------------------------------------
-- 1) v_platform_balance
-- ---------------------------------------------------------------------------
create or replace view public.v_platform_balance as
select gross_total, shares_total, net_total,
       pending_total, paid_total, bookings_count
from public.platform_income_summary();

grant select on public.v_platform_balance to anon;

-- ---------------------------------------------------------------------------
-- 2) v_teacher_wallet
-- ---------------------------------------------------------------------------
create or replace view public.v_teacher_wallet as
select
  upper(c.code) as teacher_code,
  s.pending_total, s.paid_total, s.total_earned,
  s.pending_count, s.paid_count,
  (select max(l.created_at) from public.finance_ledger l
    where upper(l.teacher_code) = upper(c.code)) as last_movement_at
from (
  select code from public.teachers
  union
  select teacher_code from public.finance_ledger where teacher_code is not null
) c
cross join lateral public.teacher_finance_summary(c.code) s;

grant select on public.v_teacher_wallet to anon;

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor; on a zero-data site both
-- views return 0 rows / 0 totals — that is the expected result):
--   select * from public.v_platform_balance;
--   select * from public.v_teacher_wallet;
-- ---------------------------------------------------------------------------
