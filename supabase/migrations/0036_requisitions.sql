-- 0036_requisitions.sql : item requisitions. Somebody asks the store for items, a manager approves,
-- the store keeper hands them over and the handover prints as a waybill.
--
-- The chain is: raise (many items on one form) -> submit -> approval (0035) -> issue -> waybill.
-- Stock only ever moves in issue_requisition, which writes stock_movements; the trigger from 0014
-- keeps stock_levels in step and refuses to let a balance go negative.

-- ---------------------------------------------------------------------------------- the store keeper
/* The person who keeps the store is a role of its own: they see what has been approved, hand items
   out and receive deliveries, but they do not approve anything themselves. */
insert into public.roles (code, name, description, sort_order) values
  ('store_keeper', 'Store Keeper',
   'Holds the store: issues approved requisitions, receives deliveries, raises purchase quotations and reports damage', 10)
on conflict (code) do update set name = excluded.name, description = excluded.description, sort_order = excluded.sort_order;

insert into public.document_sequences (doc_type, year, prefix, padding, per_year) values
  ('requisition', 0, 'REQ', 5, true),
  ('waybill', 0, 'WB', 5, true)
on conflict (doc_type, year) do nothing;

-- ------------------------------------------------------------------------------------- the request
create table if not exists public.item_requisitions (
  id uuid primary key default gen_random_uuid(),
  requisition_no text unique,
  purpose text not null default 'contract' check (purpose in ('contract','job_order','general')),
  contract_id uuid references public.contracts(id),
  job_order_id uuid references public.job_orders(id),
  site_id uuid references public.contract_sites(id) on delete set null,
  stock_location_id uuid references public.stock_locations(id),
  needed_by date,
  reason text,
  requested_by uuid references public.profiles(id) default public.current_profile_id(),
  status text not null default 'draft' check (status in
    ('draft','pending_approval','approved','rejected','part_issued','issued','cancelled')),
  status_reason text,
  submitted_at timestamptz,
  approved_by uuid references public.profiles(id),
  approved_at timestamptz,
  issued_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- a requisition for a contract has to say which contract, and one for a job which job
  constraint item_requisitions_target check (
    (purpose = 'contract'  and contract_id  is not null and job_order_id is null) or
    (purpose = 'job_order' and job_order_id is not null and contract_id  is null) or
    (purpose = 'general'   and contract_id  is null     and job_order_id is null)
  )
);
create index if not exists item_requisitions_status_idx on public.item_requisitions(status);
create index if not exists item_requisitions_contract_idx on public.item_requisitions(contract_id);
create index if not exists item_requisitions_job_idx on public.item_requisitions(job_order_id);
create index if not exists item_requisitions_requested_idx on public.item_requisitions(requested_by, created_at desc);
create index if not exists item_requisitions_location_idx on public.item_requisitions(stock_location_id);
create index if not exists item_requisitions_open_idx on public.item_requisitions(needed_by)
  where status in ('approved','part_issued');

create table if not exists public.requisition_lines (
  id uuid primary key default gen_random_uuid(),
  requisition_id uuid not null references public.item_requisitions(id) on delete cascade,
  line_no int not null default 1,
  cost_item_id uuid not null references public.cost_items(id),
  quantity_requested numeric(12,3) not null check (quantity_requested > 0),
  quantity_approved numeric(12,3) check (quantity_approved is null or quantity_approved >= 0),
  quantity_issued numeric(12,3) not null default 0 check (quantity_issued >= 0),
  note text,
  -- the same item twice on one form is a typing mistake, not two requests
  unique (requisition_id, cost_item_id)
);
create index if not exists requisition_lines_req_idx on public.requisition_lines(requisition_id, line_no);
create index if not exists requisition_lines_item_idx on public.requisition_lines(cost_item_id);

-- --------------------------------------------------------------------------- the handover (waybill)
/* One row per handover. A requisition can be issued more than once (the store had half of it today
   and the rest on Friday), so each handover gets its own waybill number. */
create table if not exists public.goods_issues (
  id uuid primary key default gen_random_uuid(),
  waybill_no text unique,
  requisition_id uuid not null references public.item_requisitions(id),
  stock_location_id uuid not null references public.stock_locations(id),
  issue_date date not null default current_date,
  issued_by uuid references public.profiles(id) default public.current_profile_id(),
  received_by text,
  vehicle_reg text,
  destination text,
  note text,
  total_cost numeric(14,2) not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists goods_issues_req_idx on public.goods_issues(requisition_id);
create index if not exists goods_issues_date_idx on public.goods_issues(issue_date desc);

create table if not exists public.goods_issue_lines (
  id uuid primary key default gen_random_uuid(),
  goods_issue_id uuid not null references public.goods_issues(id) on delete cascade,
  requisition_line_id uuid not null references public.requisition_lines(id),
  cost_item_id uuid not null references public.cost_items(id),
  quantity numeric(12,3) not null check (quantity > 0),
  unit_cost numeric(14,2) not null default 0,
  amount numeric(14,2) not null default 0
);
create index if not exists goods_issue_lines_issue_idx on public.goods_issue_lines(goods_issue_id);
create index if not exists goods_issue_lines_line_idx on public.goods_issue_lines(requisition_line_id);

-- A waybill is a record of goods that physically left the store, so it is never edited away.
drop trigger if exists trg_goods_issues_lock on public.goods_issues;
create trigger trg_goods_issues_lock before delete on public.goods_issues
  for each row execute function public.trg_no_update_delete();
drop trigger if exists trg_goods_issue_lines_lock on public.goods_issue_lines;
create trigger trg_goods_issue_lines_lock before update or delete on public.goods_issue_lines
  for each row execute function public.trg_no_update_delete();

-- ------------------------------------------------------------------------------- what is on hand
/* Used on the requisition screen so the person asking can see what the store actually holds
   before a manager spends time approving something that cannot be issued. */
create or replace function public.requisition_availability(p_requisition_id uuid)
returns table (
  line_id uuid, cost_item_id uuid, item_code text, item_name text, unit text,
  quantity_requested numeric, quantity_approved numeric, quantity_issued numeric,
  quantity_on_hand numeric, shortfall numeric
)
language sql stable security definer set search_path = public as $$
  select l.id, l.cost_item_id, ci.code, ci.name, ci.unit_of_measure,
         l.quantity_requested, l.quantity_approved, l.quantity_issued,
         coalesce(sl.quantity, 0),
         greatest(coalesce(l.quantity_approved, l.quantity_requested) - l.quantity_issued
                  - coalesce(sl.quantity, 0), 0)
  from public.requisition_lines l
  join public.item_requisitions r on r.id = l.requisition_id
  join public.cost_items ci on ci.id = l.cost_item_id
  left join public.stock_levels sl
    on sl.cost_item_id = l.cost_item_id
   and sl.location_id = coalesce(r.stock_location_id,
         (select id from public.stock_locations where is_default and archived_at is null limit 1))
  where l.requisition_id = p_requisition_id
  order by l.line_no, ci.name
$$;

revoke all on function public.requisition_availability(uuid) from public;
grant execute on function public.requisition_availability(uuid) to authenticated;

-- ------------------------------------------------------------------------------- raise / edit one
/* The whole form arrives as one call: header plus every line. That is what makes the list view in
   item 6 possible - the officer types five items and presses Save once, instead of saving a row,
   waiting, saving the next. Lines are replaced wholesale, which is safe because a requisition can
   only be edited while it is a draft (or after it came back rejected). */
create or replace function public.save_requisition(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := nullif(p ->> 'id', '')::uuid;
  v_status text;
  v_purpose text := coalesce(nullif(p ->> 'purpose', ''), 'contract');
  v_location uuid := nullif(p ->> 'stock_location_id', '')::uuid;
  v_line jsonb;
  v_n int := 0;
  v_item uuid;
  v_qty numeric;
begin
  perform public.require_role(array['ops_officer','manager','sales_exec','fleet_manager','zonal_officer','store_keeper','accountant']);

  if v_location is null then
    select id into v_location from public.stock_locations
    where is_default and archived_at is null limit 1;
  end if;
  if v_location is null then
    raise exception 'There is no store to request from yet. Add a stock location under Supplies first.';
  end if;

  if v_id is null then
    insert into public.item_requisitions (purpose, contract_id, job_order_id, site_id,
      stock_location_id, needed_by, reason)
    values (v_purpose,
      nullif(p ->> 'contract_id', '')::uuid,
      nullif(p ->> 'job_order_id', '')::uuid,
      nullif(p ->> 'site_id', '')::uuid,
      v_location,
      nullif(p ->> 'needed_by', '')::date,
      nullif(btrim(coalesce(p ->> 'reason', '')), ''))
    returning id into v_id;
  else
    select status into v_status from public.item_requisitions where id = v_id;
    if v_status is null then raise exception 'That requisition no longer exists'; end if;
    if v_status not in ('draft','rejected') then
      raise exception 'This requisition is already % and cannot be changed. Raise a new one instead.', v_status;
    end if;
    update public.item_requisitions set
      purpose = v_purpose,
      contract_id = nullif(p ->> 'contract_id', '')::uuid,
      job_order_id = nullif(p ->> 'job_order_id', '')::uuid,
      site_id = nullif(p ->> 'site_id', '')::uuid,
      stock_location_id = v_location,
      needed_by = nullif(p ->> 'needed_by', '')::date,
      reason = nullif(btrim(coalesce(p ->> 'reason', '')), ''),
      status = 'draft', status_reason = null,
      updated_at = now()
    where id = v_id;
    delete from public.requisition_lines where requisition_id = v_id;
  end if;

  for v_line in select * from jsonb_array_elements(coalesce(p -> 'lines', '[]'::jsonb)) loop
    v_item := nullif(v_line ->> 'cost_item_id', '')::uuid;
    v_qty := nullif(v_line ->> 'quantity_requested', '')::numeric;
    -- blank rows are what an empty list view looks like; skip them rather than complain
    if v_item is null or coalesce(v_qty, 0) <= 0 then continue; end if;
    v_n := v_n + 1;
    insert into public.requisition_lines (requisition_id, line_no, cost_item_id, quantity_requested, note)
    values (v_id, v_n, v_item, v_qty, nullif(btrim(coalesce(v_line ->> 'note', '')), ''))
    on conflict (requisition_id, cost_item_id) do update
      set quantity_requested = public.requisition_lines.quantity_requested + excluded.quantity_requested,
          note = coalesce(public.requisition_lines.note, excluded.note);
  end loop;

  return v_id;
end $$;

revoke all on function public.save_requisition(jsonb) from public;
grant execute on function public.save_requisition(jsonb) to authenticated;

-- ------------------------------------------------------------------------------------- submit one
create or replace function public.submit_requisition(p_requisition_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare
  r public.item_requisitions;
  v_no text;
  v_lines int;
  v_short int;
  v_what text;
  v_summary text;
begin
  select * into r from public.item_requisitions where id = p_requisition_id for update;
  if r.id is null then raise exception 'That requisition no longer exists'; end if;
  if r.status not in ('draft','rejected') then
    raise exception 'This requisition is already %', r.status;
  end if;

  select count(*) into v_lines from public.requisition_lines where requisition_id = r.id;
  if v_lines = 0 then
    raise exception 'Add at least one item before sending this for approval';
  end if;

  v_no := coalesce(r.requisition_no, public.next_doc_no('requisition', current_date));

  -- what is it for, in words a manager can read in a text message
  v_what := case
    when r.purpose = 'contract' then
      coalesce((select c.title from public.contracts c where c.id = r.contract_id), 'a contract')
    when r.purpose = 'job_order' then
      coalesce((select j.job_no from public.job_orders j where j.id = r.job_order_id), 'a job order')
    else coalesce(r.reason, 'general store use')
  end;

  select count(*) into v_short from public.requisition_availability(r.id) where shortfall > 0;

  v_summary := v_lines || case when v_lines = 1 then ' item' else ' items' end
    || ' for ' || v_what
    || case when r.needed_by is not null then ', needed by ' || public.date_text(r.needed_by) else '' end
    || case when v_short > 0 then ' (' || v_short || ' not fully in stock)' else '' end;

  update public.item_requisitions
  set requisition_no = v_no, status = 'pending_approval', submitted_at = now(),
      status_reason = null, updated_at = now()
  where id = r.id;

  perform public.request_approval('item_requisition', r.id, v_no, v_summary, null,
    '/requisitions/' || r.id);

  return v_no;
end $$;

revoke all on function public.submit_requisition(uuid) from public;
grant execute on function public.submit_requisition(uuid) to authenticated;

-- ----------------------------------------------------------------------- what approval does to one
/* Called by decide_approval, so the rule about what approving a requisition means lives here with
   requisitions. Approving tells the store keeper, because nothing else would. */
create or replace function public.approve_item_requisition(p_requisition_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r public.item_requisitions; v_count int;
begin
  select * into r from public.item_requisitions where id = p_requisition_id for update;
  if r.id is null then raise exception 'That requisition no longer exists'; end if;
  if r.status <> 'pending_approval' then
    raise exception 'This requisition is %, so there is nothing to approve', r.status;
  end if;

  -- a manager who did not trim any quantity is approving what was asked for
  update public.requisition_lines
  set quantity_approved = quantity_requested
  where requisition_id = r.id and quantity_approved is null;

  update public.item_requisitions
  set status = 'approved', approved_by = public.current_profile_id(), approved_at = now(), updated_at = now()
  where id = r.id;

  select count(*) into v_count from public.requisition_lines where requisition_id = r.id;

  perform public.notify_role('store_keeper',
    r.requisition_no || ' is approved - items to give out',
    v_count || case when v_count = 1 then ' item' else ' items' end || ' to issue'
      || case when r.needed_by is not null then ', needed by ' || public.date_text(r.needed_by) else '' end,
    '/store/issue/' || r.id, 'info');

  perform public.queue_role_message('store_keeper', 'requisition_approved',
    jsonb_build_object('doc_no', r.requisition_no, 'item_count', v_count::text,
      'needed_by', coalesce(public.date_text(r.needed_by), 'as soon as possible')),
    'item_requisition', r.id, 'reqapproved-' || r.id);
end $$;

create or replace function public.reject_item_requisition(p_requisition_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.item_requisitions
  set status = 'rejected', status_reason = p_reason, updated_at = now()
  where id = p_requisition_id and status = 'pending_approval';
  if not found then
    raise exception 'That requisition is not waiting for approval';
  end if;
end $$;

-- A manager can cut a quantity down before approving rather than rejecting the whole form.
create or replace function public.set_approved_quantity(p_line_id uuid, p_quantity numeric) returns void
language plpgsql security definer set search_path = public as $$
declare v_status text; v_requested numeric;
begin
  perform public.require_role(array['manager']);
  select r.status, l.quantity_requested into v_status, v_requested
  from public.requisition_lines l join public.item_requisitions r on r.id = l.requisition_id
  where l.id = p_line_id;
  if v_status is null then raise exception 'That line no longer exists'; end if;
  if v_status <> 'pending_approval' then
    raise exception 'Quantities can only be changed while the requisition is waiting for approval';
  end if;
  if p_quantity is null or p_quantity < 0 then
    raise exception 'Give a quantity of zero or more';
  end if;
  if p_quantity > v_requested then
    raise exception 'You cannot approve more than the % that was asked for', v_requested;
  end if;
  update public.requisition_lines set quantity_approved = p_quantity where id = p_line_id;
end $$;

revoke all on function public.set_approved_quantity(uuid, numeric) from public;
grant execute on function public.set_approved_quantity(uuid, numeric) to authenticated;

-- --------------------------------------------------------------------------------------- issue it
/* The store keeper hands items over. Partial issues are normal: the store had three of the five
   mops, so three go out today and the requisition stays open for the rest.

   p_lines is [{ "line_id": uuid, "quantity": numeric }, ...]. Anything left out is not issued.

   HOW THE STOCK ACTUALLY MOVES. This function does not write stock_movements for a contract or a
   job order. Those already have their own path: a contract_supplies row (or a job_order_actual_costs
   row) fires trg_issue_stock from 0014, which writes the movement AND posts the Dr Consumables /
   Cr Inventory journal. Writing a movement here as well would take the goods off the shelf twice
   and leave the journal behind. So a contract requisition is issued by writing the contract's own
   supply line, a job requisition by writing the job's own cost line, and only a general store issue
   - which belongs to neither - writes the movement and posts the journal directly.

   Either way the negative-balance guard and the low-stock warning in trg_stock_levels apply, so a
   store keeper cannot hand out what is not there. */
create or replace function public.issue_requisition(
  p_requisition_id uuid, p_lines jsonb,
  p_received_by text default null, p_vehicle_reg text default null,
  p_destination text default null, p_note text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r public.item_requisitions;
  v_issue_id uuid;
  v_waybill text;
  v_line jsonb;
  v_line_id uuid;
  v_qty numeric;
  l public.requisition_lines;
  ci public.cost_items;
  v_allowed numeric;
  v_amount numeric;
  v_total numeric := 0;
  v_count int := 0;
  v_outstanding numeric;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager']);

  select * into r from public.item_requisitions where id = p_requisition_id for update;
  if r.id is null then raise exception 'That requisition no longer exists'; end if;
  if r.status not in ('approved','part_issued') then
    raise exception 'Only an approved requisition can be issued. This one is %.', r.status;
  end if;
  if coalesce(btrim(p_received_by), '') = '' then
    raise exception 'Write down who collected the items, so the waybill shows who signed for them';
  end if;

  v_waybill := public.next_doc_no('waybill', current_date);

  insert into public.goods_issues (waybill_no, requisition_id, stock_location_id,
    received_by, vehicle_reg, destination, note)
  values (v_waybill, r.id, r.stock_location_id,
    btrim(p_received_by), nullif(btrim(coalesce(p_vehicle_reg, '')), ''),
    nullif(btrim(coalesce(p_destination, '')), ''), nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_issue_id;

  for v_line in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    v_line_id := nullif(v_line ->> 'line_id', '')::uuid;
    v_qty := nullif(v_line ->> 'quantity', '')::numeric;
    if v_line_id is null or coalesce(v_qty, 0) <= 0 then continue; end if;

    select * into l from public.requisition_lines where id = v_line_id and requisition_id = r.id for update;
    if l.id is null then
      raise exception 'One of those lines is not part of this requisition';
    end if;
    select * into ci from public.cost_items where id = l.cost_item_id;

    v_allowed := coalesce(l.quantity_approved, l.quantity_requested) - l.quantity_issued;
    if v_qty > v_allowed then
      raise exception 'Only % % of % is still approved to go out', v_allowed, ci.unit_of_measure, ci.name;
    end if;

    v_amount := round(v_qty * ci.unit_cost, 2);

    insert into public.goods_issue_lines (goods_issue_id, requisition_line_id, cost_item_id,
      quantity, unit_cost, amount)
    values (v_issue_id, l.id, l.cost_item_id, v_qty, ci.unit_cost, v_amount);

    if r.contract_id is not null then
      -- the contract's own supply log moves the stock and posts the journal (trg_issue_stock)
      insert into public.contract_supplies (contract_id, cost_item_id, quantity, unit_cost, amount,
        site_id, stock_location_id, issued_by, received_by, notes)
      values (r.contract_id, l.cost_item_id, v_qty, ci.unit_cost, v_amount,
        r.site_id, r.stock_location_id, public.current_profile_id(), btrim(p_received_by),
        'Waybill ' || v_waybill || ' on ' || coalesce(r.requisition_no, 'a requisition'));

    elsif r.job_order_id is not null then
      -- the job's own cost line does the same thing for a one-off job
      /* The catalogue's own category carries straight across - every value cost_items allows is
         also a job cost category - so the job's cost breakdown stays truthful instead of lumping
         everything that is not a consumable under "other". */
      insert into public.job_order_actual_costs (job_order_id, category, cost_item_id, description,
        quantity, unit_cost, amount, stock_location_id)
      values (r.job_order_id, ci.category,
        l.cost_item_id, ci.name || ' (waybill ' || v_waybill || ')',
        v_qty, ci.unit_cost, v_amount, r.stock_location_id);

    else
      -- a general store issue belongs to no contract or job, so it is recorded here directly
      if ci.track_stock then
        insert into public.stock_movements (cost_item_id, location_id, movement_type, quantity,
          unit_cost, reference_type, reference_id, note)
        values (l.cost_item_id, r.stock_location_id, 'issue', -v_qty, ci.unit_cost,
          'goods_issue', v_issue_id,
          'Waybill ' || v_waybill || ' on ' || coalesce(r.requisition_no, 'a requisition'));

        if v_amount > 0 then
          perform public._post_journal(current_date, 'Stock issued: ' || ci.name,
            'goods_issue', v_issue_id, 'stock_issue', jsonb_build_array(
              jsonb_build_object('account_id', public.rule_debit('stock_issue'), 'debit', v_amount,
                'description', ci.name || ' on waybill ' || v_waybill),
              jsonb_build_object('account_id', public.rule_credit('stock_issue'), 'credit', v_amount,
                'description', ci.name || ' on waybill ' || v_waybill)));
        end if;
      end if;
    end if;

    update public.requisition_lines set quantity_issued = quantity_issued + v_qty where id = l.id;

    v_total := v_total + v_amount;
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'Nothing was entered to issue';
  end if;

  update public.goods_issues set total_cost = v_total where id = v_issue_id;

  select coalesce(sum(coalesce(quantity_approved, quantity_requested) - quantity_issued), 0)
  into v_outstanding from public.requisition_lines where requisition_id = r.id;

  update public.item_requisitions
  set status = case when v_outstanding <= 0 then 'issued' else 'part_issued' end,
      issued_at = case when v_outstanding <= 0 then now() else issued_at end,
      updated_at = now()
  where id = r.id;

  if r.requested_by is not null then
    perform public.notify_profile(r.requested_by,
      case when v_outstanding <= 0 then r.requisition_no || ' has been issued in full'
           else r.requisition_no || ' has been part issued' end,
      v_count || case when v_count = 1 then ' item' else ' items' end
        || ' collected by ' || btrim(p_received_by) || ' on waybill ' || v_waybill
        || case when v_outstanding > 0 then '. ' || v_outstanding || ' still to come.' else '' end,
      '/requisitions/' || r.id, 'success');
  end if;

  return jsonb_build_object('goods_issue_id', v_issue_id, 'waybill_no', v_waybill,
    'lines', v_count, 'total_cost', v_total,
    'status', case when v_outstanding <= 0 then 'issued' else 'part_issued' end,
    'outstanding', v_outstanding);
end $$;

revoke all on function public.issue_requisition(uuid, jsonb, text, text, text, text) from public;
grant execute on function public.issue_requisition(uuid, jsonb, text, text, text, text) to authenticated;

-- --------------------------------------------------------------------------------------- cancel it
create or replace function public.cancel_requisition(p_requisition_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare r public.item_requisitions;
begin
  select * into r from public.item_requisitions where id = p_requisition_id for update;
  if r.id is null then raise exception 'That requisition no longer exists'; end if;
  if r.status in ('issued','cancelled') then
    raise exception 'This requisition is already %', r.status;
  end if;
  if r.requested_by <> public.current_profile_id() and not public.has_any_role(array['manager','store_keeper']) then
    raise exception 'Only the person who raised this, or a manager, can cancel it';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception 'Give a reason for cancelling';
  end if;

  update public.approval_requests set status = 'cancelled', decided_at = now()
  where doc_type = 'item_requisition' and doc_id = r.id and status = 'pending';

  update public.item_requisitions
  set status = 'cancelled', status_reason = btrim(p_reason), updated_at = now()
  where id = r.id;
end $$;

revoke all on function public.cancel_requisition(uuid, text) from public;
grant execute on function public.cancel_requisition(uuid, text) to authenticated;

-- ------------------------------------------------------------------------------------- the queues
/* What the store keeper opens in the morning: everything approved and not yet fully handed over. */
create or replace function public.store_issue_queue()
returns table (
  id uuid, requisition_no text, purpose text, what_for text, needed_by date,
  requested_by_name text, location_name text, lines int, outstanding numeric, status text,
  approved_at timestamptz
)
language sql stable security definer set search_path = public as $$
  select r.id, r.requisition_no, r.purpose,
         case r.purpose
           when 'contract'  then coalesce(c.title, 'A contract')
           when 'job_order' then coalesce(j.job_no, 'A job order')
           else coalesce(r.reason, 'General store use')
         end,
         r.needed_by,
         p.full_name,
         sl.name,
         (select count(*)::int from public.requisition_lines l where l.requisition_id = r.id),
         (select coalesce(sum(coalesce(l.quantity_approved, l.quantity_requested) - l.quantity_issued), 0)
            from public.requisition_lines l where l.requisition_id = r.id),
         r.status,
         r.approved_at
  from public.item_requisitions r
  left join public.contracts c on c.id = r.contract_id
  left join public.job_orders j on j.id = r.job_order_id
  left join public.profiles p on p.id = r.requested_by
  left join public.stock_locations sl on sl.id = r.stock_location_id
  where r.status in ('approved','part_issued')
  order by r.needed_by nulls last, r.approved_at
$$;

revoke all on function public.store_issue_queue() from public;
grant execute on function public.store_issue_queue() to authenticated;

-- ----------------------------------------------------------------------------- approval dispatch
/* decide_approval from 0035 hands the decision to the document's own functions. Requisitions and
   damage reports were listed in approval_routes from the start but had nothing to dispatch to;
   this replaces that function now that approve_item_requisition exists. Damage reports are added
   in 0039 and this is rewritten again there. */
create or replace function public.decide_approval(p_request_id uuid, p_approve boolean, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.approval_requests; v_me uuid;
begin
  v_me := public.current_profile_id();
  select * into r from public.approval_requests where id = p_request_id for update;
  if r.id is null then raise exception 'That approval request no longer exists'; end if;
  if r.status <> 'pending' then raise exception 'This was already %', r.status; end if;

  -- the routed approver decides; a Super Admin can act when that person is away
  if r.approver_profile_id is not null and r.approver_profile_id <> v_me and not public.has_role('super_admin') then
    raise exception 'This one is for someone else to approve';
  end if;
  if r.approver_profile_id is null and not (public.has_role('manager') or public.has_role('super_admin')) then
    raise exception 'You do not have permission to approve this';
  end if;

  if not p_approve and coalesce(btrim(p_reason), '') = '' then
    raise exception 'Give a reason when rejecting, so the person who raised it knows what to change';
  end if;

  if p_approve then
    case r.doc_type
      when 'estimate'         then perform public.approve_estimate(r.doc_id);
      when 'job_order'        then perform public.approve_job_order(r.doc_id);
      when 'contract'         then perform public.approve_contract(r.doc_id);
      when 'supplier_bill'    then perform public.approve_bill(r.doc_id);
      when 'item_requisition' then perform public.approve_item_requisition(r.doc_id);
      else null;  -- document types whose approval is the record itself
    end case;
  else
    case r.doc_type
      when 'estimate'         then perform public.reject_estimate(r.doc_id, p_reason);
      when 'job_order'        then perform public.reject_job_order(r.doc_id, p_reason);
      when 'contract'         then perform public.reject_contract(r.doc_id, p_reason);
      when 'supplier_bill'    then perform public.reject_bill(r.doc_id, p_reason);
      when 'item_requisition' then perform public.reject_item_requisition(r.doc_id, p_reason);
      else null;
    end case;
  end if;

  update public.approval_requests
  set status = case when p_approve then 'approved' else 'rejected' end,
      decided_by = v_me, decided_at = now(), reason = nullif(btrim(p_reason), '')
  where id = p_request_id;

  if r.requested_by is not null then
    perform public.notify_profile(r.requested_by,
      coalesce(r.doc_no, 'Your request') || case when p_approve then ' was approved' else ' was rejected' end,
      case when p_approve then null else p_reason end, r.link,
      case when p_approve then 'success' else 'warning' end);
  end if;

  return jsonb_build_object('status', case when p_approve then 'approved' else 'rejected' end);
end $$;

revoke all on function public.decide_approval(uuid, boolean, text) from public;
grant execute on function public.decide_approval(uuid, boolean, text) to authenticated;

-- ------------------------------------------------------------------- the margin alert's own gate
/* Issuing stock to a contract writes contract_supplies, which fires the contract margin check from
   0014. That check reads contract_month_figures, which asks the caller to hold an office role -
   a sensible gate on a report somebody opens, but wrong here: a store keeper handing over mops is
   not reading contract financials, a background alert is. The gate now applies only to a direct
   call (trigger depth 0), so the report stays shut to the store while the alert still runs.
   The body below is the one from 0013 unchanged apart from those two lines. */
create or replace function public.contract_month_figures(p_contract_id uuid, p_month date,
  out revenue numeric, out collected numeric, out supplies numeric, out labour numeric, out vehicle numeric, out other numeric,
  out direct_cost numeric, out overhead numeric, out gross_profit numeric, out margin_pct numeric)
language plpgsql stable security definer set search_path = public as $$
declare v_from date := date_trunc('month', p_month)::date; v_to date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date; k public.contracts;
begin
  if pg_trigger_depth() = 0 then
  perform public.require_role(array['manager','ops_officer','sales_exec','accountant','executive']);
  end if;
  select * into k from public.contracts where id = p_contract_id;
  select coalesce(sum(i.total - i.tax_total), 0) into revenue from public.invoices i
    where i.contract_id = p_contract_id and i.status <> 'draft' and coalesce(i.period_start, i.issue_date) between v_from and v_to;
  revenue := revenue - coalesce((select sum(cn.amount - cn.tax_amount) from public.credit_notes cn join public.invoices i on i.id = cn.invoice_id
    where i.contract_id = p_contract_id and coalesce(i.period_start, i.issue_date) between v_from and v_to), 0);
  select coalesce(sum(pa.amount), 0) into collected from public.payment_allocations pa join public.invoices i on i.id = pa.invoice_id join public.payments p on p.id = pa.payment_id
    where i.contract_id = p_contract_id and p.payment_date between v_from and v_to;
  select coalesce(sum(cs.amount) filter (where ci.category <> 'vehicle'), 0), coalesce(sum(cs.amount) filter (where ci.category = 'vehicle'), 0)
    into supplies, vehicle from public.contract_supplies cs join public.cost_items ci on ci.id = cs.cost_item_id
    where cs.contract_id = p_contract_id and cs.supply_date between v_from and v_to;
  select coalesce(sum(amount) filter (where kind = 'labour'), 0), vehicle + coalesce(sum(amount) filter (where kind = 'vehicle'), 0),
         coalesce(sum(amount) filter (where kind = 'other'), 0)
    into labour, vehicle, other from public.contract_labour where contract_id = p_contract_id and work_date between v_from and v_to;
  other := other + coalesce((select sum(amount) from public.expenses where contract_id = p_contract_id and status in ('approved','paid') and expense_date between v_from and v_to), 0)
                 + coalesce((select sum(bl.amount) from public.bill_lines bl join public.bills b on b.id = bl.bill_id
                             where b.contract_id = p_contract_id and b.status in ('approved','partially_paid','paid') and b.bill_date between v_from and v_to), 0);
  -- one-off contracts: costs recorded on the contract's job orders count too
  labour := labour + coalesce((select sum(ac.amount) from public.job_order_actual_costs ac join public.job_orders j on j.id = ac.job_order_id
              where j.contract_id = p_contract_id and ac.category = 'labour' and coalesce(j.completed_at::date, ac.created_at::date) between v_from and v_to), 0);
  vehicle := vehicle + coalesce((select sum(ac.amount) from public.job_order_actual_costs ac join public.job_orders j on j.id = ac.job_order_id
              where j.contract_id = p_contract_id and ac.category in ('vehicle','fuel') and coalesce(j.completed_at::date, ac.created_at::date) between v_from and v_to), 0)
           + coalesce((select sum(f.cost) from public.fuel_logs f join public.job_orders j on j.id = f.job_order_id where j.contract_id = p_contract_id and f.log_date between v_from and v_to), 0);
  supplies := supplies + coalesce((select sum(ac.amount) from public.job_order_actual_costs ac join public.job_orders j on j.id = ac.job_order_id
              where j.contract_id = p_contract_id and ac.category in ('consumable','equipment') and coalesce(j.completed_at::date, ac.created_at::date) between v_from and v_to), 0);
  other := other + coalesce((select sum(ac.amount) from public.job_order_actual_costs ac join public.job_orders j on j.id = ac.job_order_id
              where j.contract_id = p_contract_id and ac.category in ('subcontract','overhead','other') and coalesce(j.completed_at::date, ac.created_at::date) between v_from and v_to), 0);
  direct_cost := supplies + labour + vehicle + other;
  overhead := round(revenue * coalesce(k.overhead_pct, 0) / 100, 2);
  gross_profit := revenue - direct_cost;
  margin_pct := case when revenue > 0 then round(gross_profit / revenue * 100, 2) when direct_cost > 0 then -100 else 0 end;
end $$;

revoke all on function public.contract_month_figures(uuid, date) from public;
grant execute on function public.contract_month_figures(uuid, date) to authenticated;

-- ---------------------------------------------------------------------------- message template
insert into public.notification_templates (event_code, channel, name, body, active) values
  ('requisition_approved', 'sms', 'Requisition approved (store keeper)',
   '{{company_name}}: {{doc_no}} is approved. {{item_count}} item(s) to give out, needed by {{needed_by}}. Open the Store screen to issue them.', true)
on conflict (event_code, channel) do nothing;

-- -------------------------------------------------------------------------------------------- RLS
do $$
declare
  me text := '(select public.current_profile_id())';
  REQ_VIEW text := public._r('manager,ops_officer,sales_exec,accountant,executive,store_keeper,fleet_manager');
  REQ_RAISE text := public._r('manager,ops_officer,sales_exec,fleet_manager,zonal_officer,store_keeper,accountant');
  STORE text := public._r('store_keeper,ops_officer,manager');
begin
  -- anyone who can raise one sees their own; the store, managers and the office see them all
  perform public._apply_rls('item_requisitions',
    format('%s or requested_by = %s', REQ_VIEW, me),
    REQ_RAISE,
    format('%s or (requested_by = %s and status in (''draft'',''rejected''))', public._r('manager,store_keeper'), me),
    format('%s and status = ''draft''', public._r('manager')));

  perform public._apply_rls('requisition_lines',
    'exists (select 1 from public.item_requisitions r where r.id = requisition_id)',
    'exists (select 1 from public.item_requisitions r where r.id = requisition_id)',
    'exists (select 1 from public.item_requisitions r where r.id = requisition_id)',
    'exists (select 1 from public.item_requisitions r where r.id = requisition_id)');

  perform public._apply_rls('goods_issues', REQ_VIEW, null, null, null);
  perform public._apply_rls('goods_issue_lines',
    'exists (select 1 from public.goods_issues g where g.id = goods_issue_id)', null, null, null);

  -- the store keeper needs to see and move stock, which SUP_VIEW in 0016 did not cover
  perform public._apply_rls('stock_locations',
    format('%s or %s', public._r('manager,ops_officer,accountant,executive'), public._r('store_keeper')),
    STORE, STORE, public._r('super_admin'));
  perform public._apply_rls('stock_levels',
    format('%s or %s', public._r('manager,ops_officer,accountant,executive'), public._r('store_keeper')),
    null, null, null);
  perform public._apply_rls('stock_movements',
    format('%s or %s', public._r('manager,ops_officer,accountant,executive'), public._r('store_keeper')),
    null, null, null);
  perform public._apply_rls('contract_supplies',
    format('%s or %s', public._r('manager,ops_officer,accountant,executive'), public._r('store_keeper')),
    format('%s or %s', public._r('manager,ops_officer'), public._r('store_keeper')),
    public._r('manager,ops_officer'), public._r('manager,ops_officer'));
end $$;

grant select on public.item_requisitions to authenticated;
grant insert, update, delete on public.item_requisitions to authenticated;
grant select, insert, update, delete on public.requisition_lines to authenticated;
grant select on public.goods_issues to authenticated;
grant select on public.goods_issue_lines to authenticated;
