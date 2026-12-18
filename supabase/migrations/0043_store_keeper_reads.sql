-- 0043_store_keeper_reads.sql : let the store keeper read the things their own screens show.
--
-- 0036 added the store_keeper role and gave it the stock tables, but not the reference tables those
-- screens join to. The result was a waybill listing quantities and values against blank item names:
-- row level security does not refuse an embedded read, it returns nothing, so the column simply
-- comes out empty and the page looks half broken rather than refused.
--
-- The tables below are the ones a store keeper's screens actually read:
--   cost_items      the catalogue - the names of the very items they are handing over
--   suppliers       to record what each supplier quoted, and to see who an order is with
--   contracts       what a requisition is for, shown on the requisition, waybill and issue screen
--   contract_sites  which site the goods are going to
--   job_orders      the same, for a one-off job
--
-- ONLY THE READ CHANGES. _apply_rls replaces a table's whole set of policies, which would mean
-- restating the insert, update and delete rules for five tables from memory - and getting one of
-- them slightly wrong would quietly hand somebody a power they did not have. So this drops and
-- recreates fm_select alone and leaves every other policy exactly as it stands.
--
-- WHAT THIS EXPOSES: reading contracts means a store keeper can see a contract's agreed value,
-- because row level security works on rows, not columns. For a team this size that is the usual
-- trade. If it is not wanted, these two reads can be narrowed to a view carrying only the title
-- and the site.

create or replace function public._widen_select(p_table text, p_extra text) returns void
language plpgsql as $$
declare v_qual text;
begin
  select qual into v_qual from pg_policies
  where schemaname = 'public' and tablename = p_table and policyname = 'fm_select';

  if v_qual is null then
    raise exception 'There is no fm_select policy on % to widen', p_table;
  end if;

  -- already widened: running this migration twice must not stack the same clause up
  if position(p_extra in v_qual) > 0 then
    return;
  end if;

  execute format('drop policy fm_select on public.%I', p_table);
  execute format('create policy fm_select on public.%I for select to authenticated using (%s or %s)',
    p_table, v_qual, p_extra);
end $$;

do $$
declare STORE text := public._r('store_keeper');
begin
  perform public._widen_select('cost_items', STORE);
  perform public._widen_select('suppliers', STORE);
  perform public._widen_select('contracts', STORE);
  perform public._widen_select('contract_sites', STORE);
  perform public._widen_select('job_orders', STORE);
end $$;

drop function if exists public._widen_select(text, text);
