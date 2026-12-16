-- 0037_contract_supply_plan.sql : what a contract is supposed to be supplied with, and how often.
--
-- When a contract is set up you list the items the site gets and how many days each one lasts
-- ("20 litres of bleach, restock after 30 days"). The system then works out what is due, shows it
-- on the contract, and turns the due items into a requisition with one button - which then goes
-- through the same approval and issuing chain as any other requisition.

create table if not exists public.contract_supply_plan (
  id uuid primary key default gen_random_uuid(),
  contract_id uuid not null references public.contracts(id) on delete cascade,
  cost_item_id uuid not null references public.cost_items(id),
  site_id uuid references public.contract_sites(id) on delete set null,
  quantity_per_cycle numeric(12,3) not null check (quantity_per_cycle > 0),
  restock_days int not null check (restock_days between 1 and 3650),
  last_supplied_on date,
  -- blank until the first supply goes out: that is what "never supplied, so it is due" looks like
  next_restock_on date generated always as (last_supplied_on + restock_days) stored,
  active boolean not null default true,
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by uuid references public.profiles(id) default public.current_profile_id()
);
create index if not exists contract_supply_plan_contract_idx on public.contract_supply_plan(contract_id);
create index if not exists contract_supply_plan_item_idx on public.contract_supply_plan(cost_item_id);
create index if not exists contract_supply_plan_due_idx on public.contract_supply_plan(next_restock_on) where active;

/* One plan line per item per site. Two partial indexes rather than one unique constraint, because
   a NULL site_id would make a plain unique over three columns stop catching duplicates. */
create unique index if not exists contract_supply_plan_one_per_site
  on public.contract_supply_plan(contract_id, cost_item_id, site_id) where site_id is not null;
create unique index if not exists contract_supply_plan_one_no_site
  on public.contract_supply_plan(contract_id, cost_item_id) where site_id is null;

-- A site on the plan has to belong to the contract the plan is for.
create or replace function public.trg_supply_plan_site() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.site_id is not null and not exists (
    select 1 from public.contract_sites s where s.id = new.site_id and s.contract_id = new.contract_id
  ) then
    raise exception 'That site is not on this contract';
  end if;
  return new;
end $$;
drop trigger if exists trg_supply_plan_site on public.contract_supply_plan;
create trigger trg_supply_plan_site before insert or update on public.contract_supply_plan
  for each row execute function public.trg_supply_plan_site();

-- ---------------------------------------------------------------- the clock starts when goods go out
/* Supplies reach a contract through issue_requisition (which writes contract_supplies) or by being
   logged by hand on the supplies screen. Either way this moves the plan line's clock forward, so
   the restock date is always counted from the day the items actually arrived rather than from a
   date somebody typed. pg_trigger_depth guards against looping back through contract_supplies. */
create or replace function public.trg_supply_plan_restock() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if pg_trigger_depth() > 1 then return null; end if;

  update public.contract_supply_plan p
  set last_supplied_on = greatest(coalesce(p.last_supplied_on, new.supply_date), new.supply_date),
      updated_at = now()
  where p.contract_id = new.contract_id
    and p.cost_item_id = new.cost_item_id
    and p.active
    and (p.site_id is null or p.site_id = new.site_id);

  return null;
end $$;
drop trigger if exists trg_supply_plan_restock on public.contract_supplies;
create trigger trg_supply_plan_restock after insert on public.contract_supplies
  for each row execute function public.trg_supply_plan_restock();

-- --------------------------------------------------------------------------------- what is due
/* Everything a live contract is owed, with the ones already overdue sorted to the top. A line that
   has never been supplied falls due on the contract's start date, so a new contract shows its first
   delivery straight away instead of sitting silent until somebody remembers. */
create or replace view public.v_contract_restock_due
with (security_invoker = true) as
select
  p.id                         as plan_id,
  p.contract_id,
  c.contract_no,
  c.title                      as contract_title,
  cu.display_name              as customer_name,
  p.cost_item_id,
  ci.code                      as item_code,
  ci.name                      as item_name,
  ci.unit_of_measure           as unit,
  p.site_id,
  s.name                       as site_name,
  p.quantity_per_cycle,
  p.restock_days,
  p.last_supplied_on,
  coalesce(p.next_restock_on, c.start_date)                   as due_on,
  (coalesce(p.next_restock_on, c.start_date) - current_date)   as days_to_go,
  coalesce(sl.quantity, 0)                                     as quantity_on_hand,
  p.note
from public.contract_supply_plan p
join public.contracts c on c.id = p.contract_id
join public.customers cu on cu.id = c.customer_id
join public.cost_items ci on ci.id = p.cost_item_id
left join public.contract_sites s on s.id = p.site_id
left join public.stock_levels sl
  on sl.cost_item_id = p.cost_item_id
 and sl.location_id = (select id from public.stock_locations where is_default and archived_at is null limit 1)
where p.active
  and c.archived_at is null
  and c.status = 'active'
order by (coalesce(p.next_restock_on, c.start_date) - current_date), c.title, ci.name;

grant select on public.v_contract_restock_due to authenticated;

-- ---------------------------------------------------------------------------- save the plan lines
/* The whole plan for one contract arrives in one call, the same shape as the requisition form, so
   the contract screen can show a list the user fills in row by row and saves once.

   Lines are matched on the item (and site) rather than replaced wholesale, because replacing them
   would throw away last_supplied_on and restart every restock clock. An item left out of the call
   is switched off rather than deleted, so its supply history stays attached to something. */
create or replace function public.save_contract_supply_plan(p_contract_id uuid, p_lines jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_line jsonb;
  v_item uuid;
  v_site uuid;
  v_qty numeric;
  v_days int;
  v_last date;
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

    select id into v_id from public.contract_supply_plan
    where contract_id = p_contract_id and cost_item_id = v_item
      and (site_id is not distinct from v_site);

    if v_id is null then
      /* A plan line is often added for an item the site has been getting for months. Starting its
         clock from the last delivery already on record is both more accurate and less annoying than
         declaring it due today - the cycle picks up where the contract actually left off. */
      select max(cs.supply_date) into v_last
      from public.contract_supplies cs
      where cs.contract_id = p_contract_id and cs.cost_item_id = v_item
        and (v_site is null or cs.site_id is not distinct from v_site);

      insert into public.contract_supply_plan (contract_id, cost_item_id, site_id,
        quantity_per_cycle, restock_days, last_supplied_on, note, active)
      values (p_contract_id, v_item, v_site, v_qty, v_days, v_last,
        nullif(btrim(coalesce(v_line ->> 'note', '')), ''), true)
      returning id into v_id;
    else
      update public.contract_supply_plan
      set quantity_per_cycle = v_qty, restock_days = v_days,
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

-- ------------------------------------------------------------------- the button on the contract
/* Turns the items that are due into a draft requisition. It stops at a draft on purpose: the
   officer looks it over, adjusts a quantity if the site asked for something different this month,
   and then submits it for approval like any other requisition.

   p_days_ahead lets somebody order a week early so the goods are there on the day. */
create or replace function public.requisition_from_contract(
  p_contract_id uuid, p_days_ahead int default 0, p_site_id uuid default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c public.contracts;
  v_req uuid;
  v_location uuid;
  r record;
  v_n int := 0;
  v_existing uuid;
begin
  perform public.require_role(array['manager','ops_officer','sales_exec','store_keeper','zonal_officer']);

  select * into c from public.contracts where id = p_contract_id;
  if c.id is null then raise exception 'That contract no longer exists'; end if;
  if c.status <> 'active' then
    raise exception 'Only an active contract can be restocked. This one is %.', c.status;
  end if;

  -- a draft already waiting for this contract is filled in rather than duplicated
  select id into v_existing from public.item_requisitions
  where contract_id = p_contract_id and status = 'draft'
    and requested_by = public.current_profile_id()
  order by created_at desc limit 1;

  select id into v_location from public.stock_locations where is_default and archived_at is null limit 1;
  if v_location is null then
    raise exception 'There is no store to request from yet. Add a stock location under Supplies first.';
  end if;

  if v_existing is not null then
    v_req := v_existing;
    update public.item_requisitions
    set needed_by = least(coalesce(needed_by, current_date + coalesce(p_days_ahead, 0)),
                          current_date + coalesce(p_days_ahead, 0)),
        site_id = coalesce(p_site_id, site_id), updated_at = now()
    where id = v_req;
  else
    insert into public.item_requisitions (purpose, contract_id, site_id, stock_location_id,
      needed_by, reason)
    values ('contract', p_contract_id, p_site_id, v_location,
      current_date + coalesce(p_days_ahead, 0),
      'Scheduled restock for ' || c.title)
    returning id into v_req;
  end if;

  for r in
    select d.cost_item_id, d.quantity_per_cycle, d.item_name, d.due_on
    from public.v_contract_restock_due d
    where d.contract_id = p_contract_id
      and d.days_to_go <= coalesce(p_days_ahead, 0)
      and (p_site_id is null or d.site_id is null or d.site_id = p_site_id)
  loop
    insert into public.requisition_lines (requisition_id, line_no, cost_item_id,
      quantity_requested, note)
    values (v_req,
      coalesce((select max(line_no) from public.requisition_lines where requisition_id = v_req), 0) + 1,
      r.cost_item_id, r.quantity_per_cycle,
      'Due ' || public.date_text(r.due_on))
    on conflict (requisition_id, cost_item_id) do update
      set quantity_requested = greatest(public.requisition_lines.quantity_requested,
                                        excluded.quantity_requested);
    v_n := v_n + 1;
  end loop;

  if v_n = 0 then
    -- nothing was due, so do not leave an empty draft lying around
    if v_existing is null then
      delete from public.item_requisitions where id = v_req;
    end if;
    return jsonb_build_object('created', false, 'lines', 0,
      'message', 'Nothing is due for restock on this contract yet.');
  end if;

  return jsonb_build_object('created', true, 'requisition_id', v_req, 'lines', v_n,
    'message', v_n || case when v_n = 1 then ' item' else ' items' end
      || ' added to a draft requisition. Check it over, then send it for approval.');
end $$;

revoke all on function public.requisition_from_contract(uuid, int, uuid) from public;
grant execute on function public.requisition_from_contract(uuid, int, uuid) to authenticated;

-- --------------------------------------------------------------------------- the daily reminder
/* Runs from the same nightly job as the other reminders. Tells the operations officers once a day
   what is due or overdue, so a restock is not missed because nobody opened the contract. */
create or replace function public.notify_restock_due() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in
    select contract_id, contract_title, count(*)::int as items,
           min(days_to_go) as worst
    from public.v_contract_restock_due
    where days_to_go <= 0
    group by contract_id, contract_title
  loop
    perform public.notify_role('ops_officer',
      'Restock due: ' || r.contract_title,
      r.items || case when r.items = 1 then ' item is' else ' items are' end || ' due'
        || case when r.worst < 0 then ' (' || (-r.worst) || ' days overdue)' else ' today' end,
      '/contracts/' || r.contract_id, 'warning',
      'restock-' || r.contract_id || '-' || current_date);
    n := n + 1;
  end loop;
  return n;
end $$;

revoke all on function public.notify_restock_due() from public;
grant execute on function public.notify_restock_due() to authenticated;

-- -------------------------------------------------------------------------------------------- RLS
do $$
declare
  CON_VIEW text := public._r('manager,ops_officer,sales_exec,accountant,executive');
  CON_WRITE text := public._r('manager,ops_officer,sales_exec,accountant');
  STORE text := public._r('store_keeper');
begin
  perform public._apply_rls('contract_supply_plan',
    format('%s or %s', CON_VIEW, STORE), CON_WRITE, CON_WRITE, CON_WRITE);
end $$;

grant select, insert, update, delete on public.contract_supply_plan to authenticated;
