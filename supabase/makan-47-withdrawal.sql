-- Makan-47 — Withdrawal execution wired to the finance ledger
-- Run in the Supabase dashboard SQL editor, project "makan" (ref gzmdrphfaamgnpqapnry).
-- Safe to run twice (CREATE OR REPLACE only; no DROP, no DELETE).
-- WHY: makan-46 posts a withdrawal REQUEST to finance_ledger as a pending
-- row, but execWithdraw only updated local state — the pending row stayed
-- pending forever, so the ledger never showed the withdrawal as paid and
-- the teacher's pending total never went down. This adds the admin-only
-- step that marks the row paid.
--
-- IDENTIFICATION: the ledger row id is primary. Since makan-47 the teacher
-- wallet stores the created ledger row id on the local withdrawal request
-- (wd.ledger_id, via postLedger returning the created row), and
-- execWithdraw passes it. The fallback (no ledger id — requests made
-- before makan-47, or a request whose ledger post failed) matches the
-- latest pending withdrawal row for the teacher, preferring an exact
-- amount match. The live DB has zero ledger rows today, so the fallback
-- is insurance for legacy rows only.
--
-- IDEMPOTENCY: a second execute of the same row is a no-op — the RPC
-- returns the row with already_paid = true and changes nothing, so a
-- double click or a retry can never pay twice. The client marks the
-- local request "اتنفذ" without adding a second local payout entry.
-- The executed (capped) amount is stored on the row: amount and
-- teacher_share become the amount actually paid, and the note records
-- the originally requested amount when they differ.

-- ---------------------------------------------------------------------------
-- 1) execute_withdrawal — admin marks a pending withdrawal row paid.
--    p_amount: the amount actually executed (already capped by the client
--    to min(requested, due)). When null, the row's requested amount stands.
-- ---------------------------------------------------------------------------
create or replace function public.execute_withdrawal(
  p_admin_code text, p_admin_hash text,
  p_ledger_id uuid default null,
  p_teacher_code text default null,
  p_amount numeric default null
)
returns table (
  id uuid, teacher_code text, amount numeric, status text,
  already_paid boolean, confirmed_by text, confirmed_at timestamptz
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_r public.finance_ledger;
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
  else
    if p_teacher_code is null then
      raise exception 'withdrawal not found';
    end if;
    select * into v_r from public.finance_ledger
     where upper(finance_ledger.teacher_code) = upper(p_teacher_code)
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

  -- idempotent: already paid -> return the row, change nothing.
  if v_r.status = 'paid' then
    id := v_r.id;
    teacher_code := v_r.teacher_code;
    amount := v_r.amount;
    status := v_r.status;
    already_paid := true;
    confirmed_by := v_r.confirmed_by;
    confirmed_at := v_r.confirmed_at;
    return next;
    return;
  end if;

  update public.finance_ledger
     set status = 'paid',
         amount = coalesce(p_amount, finance_ledger.amount),
         teacher_share = coalesce(p_amount, finance_ledger.teacher_share),
         confirmed_by = upper(p_admin_code),
         confirmed_at = now(),
         note = case when p_amount is not null and p_amount <> finance_ledger.amount
                     then coalesce(finance_ledger.note, 'طلب سحب')
                          || ' — نُفذ ' || p_amount::text
                          || ' من أصل ' || finance_ledger.amount::text
                     else finance_ledger.note end
   where finance_ledger.id = v_r.id
  returning * into v_r;

  id := v_r.id;
  teacher_code := v_r.teacher_code;
  amount := v_r.amount;
  status := v_r.status;
  already_paid := false;
  confirmed_by := v_r.confirmed_by;
  confirmed_at := v_r.confirmed_at;
  return next;
end;
$$;
grant execute on function public.execute_withdrawal(text, text, uuid, text, numeric) to anon;

-- ---------------------------------------------------------------------------
-- Verification (run by hand in the SQL editor; on a zero-data site every
-- call below raises 'withdrawal not found' / 'no pending withdrawal' —
-- that is the expected result until a real withdrawal request exists):
--   select * from public.execute_withdrawal('ADM-0001', '<admin-hash>', null, 'MK-TEST1', 340);
--   select * from public.execute_withdrawal('ADM-0001', 'wrong-hash', null, 'MK-TEST1', 340);
-- ---------------------------------------------------------------------------
