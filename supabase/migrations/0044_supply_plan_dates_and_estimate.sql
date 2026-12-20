-- 0044_supply_plan_dates_and_estimate.sql : two things the supply plan was missing.
--
-- 1. A WAY TO SAY WHEN THE CYCLE STARTED. A plan line whose item had never been supplied fell due
--    on the contract's start date, and the screen printed "Due now" no matter what restock interval
--    was typed. For a contract that started three weeks ago that is technically true and completely
--    unhelpful: somebody sets a broom to 300 days and is told it is overdue.
--
--    The missing piece was never the arithmetic, it was that the plan had nowhere to record what
--    the office already knows - that the site was stocked when the contract was signed. So
--    last_supplied_on can now be set by hand, and the cycle runs from it. Left blank it still falls
--    due from the contract start, which is right for a site that genuinely has had nothing.
--
-- 2. THE CONSUMABLES ARE ALREADY IN THE ESTIMATE. Somebody priced this contract and listed the
--    consumables it needs, with quantities. Retyping that list into the supply plan is work the
--    system can do, and work nobody does accurately twice.

-- ---------------------------------------------------- the plan, with its dates worked out
/* The view v_contract_restock_due only covers active contracts, which is right for the nightly
   reminder - nobody wants to be chased about a draft. But the plan screen has to show sensible
   dates while the contract is still being set up, which is exactly when somebody is filling the
   plan in. This serves the screen for any contract, and leaves the view alone. */
create or replace function public.contract_supply_plan_rows(p_contract_id uuid)
returns table (
  plan_id uuid, cost_item_id uuid, item_code text, item_name text, unit text,
  site_id uuid, site_name text,
  quantity_per_cycle numeric, restock_days int, last_supplied_on date,
  due_on date, days_to_go int, never_supplied boolean,
  quantity_on_hand numeric, note text, active boolean
)
language sql stable security definer set search_path = public as $$
  select
    p.id, p.cost_item_id, ci.code, ci.name, ci.unit_of_measure,
    p.site_id, s.name,
    p.quantity_per_cycle, p.restock_days, p.last_supplied_on,
    coalesce(p.next_restock_on, c.start_date),
    (coalesce(p.next_restock_on, c.start_date) - current_date)::int,
    p.last_supplied_on is null,
    coalesce(sl.quantity, 0), p.note, p.active
  from public.contract_supply_plan p
  join public.contracts c on c.id = p.contract_id
  join public.cost_items ci on ci.id = p.cost_item_id
  left join public.contract_sites s on s.id = p.site_id
  left join public.stock_levels sl
    on sl.cost_item_id = p.cost_item_id
   and sl.location_id = (select id from public.stock_locations where is_default and archived_at is null limit 1)
  where p.contract_id = p_contract_id and p.active
  order by (coalesce(p.next_restock_on, c.start_date) - current_date), ci.name
$$;

revoke all on function public.contract_supply_plan_rows(uuid) from public;
grant execute on function public.contract_supply_plan_rows(uuid) to authenticated;

-- ------------------------------------------------- saving the plan, now with the start date
/* As before, except that last_supplied_on can be given. Three cases, in order:
     the caller sets a date   - use it, that is somebody telling us what happened
     the caller leaves it out - keep what is already recorded, or look through the supply history
     nothing anywhere         - leave it null, and the line falls due from the contract start

   A real delivery still overrides all of this through trg_supply_plan_restock, which moves the
   date forward when goods actually reach the site. Typing a date here sets where the clock starts;
   it does not freeze it. */
create or replace function public.save_contract_supply_plan(p_contract_id uuid, p_lines jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_line jsonb;
  v_item uuid;
  v_site uuid;
  v_qty numeric;
  v_days int;
  v_last date;
  v_given boolean;
  v_kept uuid[] := '{}';
  v_id uuid;
  v_n int := 0;
begin
  perform public.require_role(array['manager','ops_officer','sales_exec','accountant']);
  if not exists (select 1 from public.contracts where id = p_contract_id) then
    raise exception 'That contract no longer exists';
  end if;

  for v_line in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    v_item := nullif(v_line ->> 'cost_item_id', '')::uuid;
    v_site := nullif(v_line ->> 'site_id', '')::uuid;
    v_qty  := nullif(v_line ->> 'quantity_per_cycle', '')::numeric;
    v_days := nullif(v_line ->> 'restock_days', '')::int;
    if v_item is null or coalesce(v_qty, 0) <= 0 or coalesce(v_days, 0) <= 0 then continue; end if;

    -- an absent key means "leave it alone"; a key set to null means "clear it"
    v_given := v_line ? 'last_supplied_on';
    v_last := nullif(v_line ->> 'last_supplied_on', '')::date;
    if v_last is not null and v_last > current_date then
      raise exception 'A supply date cannot be in the future';
    end if;

    select id into v_id from public.contract_supply_plan
    where contract_id = p_contract_id and cost_item_id = v_item
      and (site_id is not distinct from v_site);

    if v_id is null then
      if not v_given then
        /* A plan line is often added for an item the site has been getting for months. Starting
           its clock from the last delivery already on record is both more accurate and less
           annoying than declaring it due today. */
        select max(cs.supply_date) into v_last
        from public.contract_supplies cs
        where cs.contract_id = p_contract_id and cs.cost_item_id = v_item
          and (v_site is null or cs.site_id is not distinct from v_site);
      end if;

      insert into public.contract_supply_plan (contract_id, cost_item_id, site_id,
        quantity_per_cycle, restock_days, last_supplied_on, note, active)
      values (p_contract_id, v_item, v_site, v_qty, v_days, v_last,
        nullif(btrim(coalesce(v_line ->> 'note', '')), ''), true)
      returning id into v_id;
    else
      update public.contract_supply_plan
      set quantity_per_cycle = v_qty, restock_days = v_days,
          last_supplied_on = case when v_given then v_last else last_supplied_on end,
          note = nullif(btrim(coalesce(v_line ->> 'note', '')), ''),
          active = true, updated_at = now()
      where id = v_id;
    end if;

    v_kept := v_kept || v_id;
    v_n := v_n + 1;
  end loop;

  -- items taken off the plan stop being due, but keep their history
  update public.contract_supply_plan
  set active = false, updated_at = now()
  where contract_id = p_contract_id and active and not (id = any(v_kept));

  return v_n;
end $$;

revoke all on function public.save_contract_supply_plan(uuid, jsonb) from public;
grant execute on function public.save_contract_supply_plan(uuid, jsonb) to authenticated;

-- ------------------------------------------- fill the plan from the estimate it was priced on
/* Every contract that came from an estimate already has its consumables listed, with quantities,
   because somebody costed them to arrive at the price. This copies that list across so the only
   thing left to type is how long each one lasts.

   Quantities are carried over exactly as estimated and not adjusted for how the estimate counted
   them - per visit, per day or over the whole contract. Guessing between those would be wrong
   silently; the screen says where the numbers came from and asks for them to be checked.

   Items already on the plan are left alone, so this can be run again after the estimate changes
   without overwriting intervals somebody has since tuned. */
create or replace function public.supply_plan_from_estimate(
  p_contract_id uuid, p_restock_days int default 30
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c public.contracts;
  r record;
  v_added int := 0;
  v_skipped int := 0;
  v_days int := greatest(coalesce(p_restock_days, 30), 1);
begin
  perform public.require_role(array['manager','ops_officer','sales_exec','accountant']);

  select * into c from public.contracts where id = p_contract_id;
  if c.id is null then raise exception 'That contract no longer exists'; end if;
  if c.estimate_id is null then
    return jsonb_build_object('added', 0, 'skipped', 0,
      'message', 'This contract was not raised from an estimate, so there is no costing to copy from. Add the items by hand.');
  end if;

  for r in
    select el.cost_item_id, ci.name, sum(el.quantity) as quantity
    from public.estimate_lines el
    join public.cost_items ci on ci.id = el.cost_item_id
    where el.estimate_id = c.estimate_id
      and el.category = 'consumable'
      and el.cost_item_id is not null
      and el.quantity > 0
      and ci.archived_at is null
    group by el.cost_item_id, ci.name
  loop
    if exists (select 1 from public.contract_supply_plan
               where contract_id = p_contract_id and cost_item_id = r.cost_item_id) then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    insert into public.contract_supply_plan (contract_id, cost_item_id, quantity_per_cycle,
      restock_days, note, active)
    values (p_contract_id, r.cost_item_id, r.quantity, v_days, 'From the estimate', true);
    v_added := v_added + 1;
  end loop;

  if v_added = 0 and v_skipped = 0 then
    return jsonb_build_object('added', 0, 'skipped', 0,
      'message', 'The estimate for this contract has no consumable items costed on it.');
  end if;

  return jsonb_build_object('added', v_added, 'skipped', v_skipped,
    'message', case when v_added = 0
      then 'Every consumable on the estimate is already on the plan.'
      else v_added || ' item' || case when v_added = 1 then '' else 's' end
           || ' copied from the estimate. Check the quantities and set how long each one lasts.'
           || case when v_skipped > 0
                   then ' ' || v_skipped || ' already on the plan ' ||
                        case when v_skipped = 1 then 'was' else 'were' end || ' left alone.'
                   else '' end
      end);
end $$;

revoke all on function public.supply_plan_from_estimate(uuid, int) from public;
grant execute on function public.supply_plan_from_estimate(uuid, int) to authenticated;
