-- 0039_damaged_goods.sql : writing off items that broke, spoiled or went missing.
--
-- The point of this module is the order of events: the stock does NOT leave when the report is
-- written. It leaves when a manager approves it. Until then the balance on the shelf still shows
-- the damaged items, which is what makes a count match the system and makes the write-off somebody's
-- decision rather than a quiet correction.
--
-- Evidence is required before it can be sent for approval - a photo of the broken item, the spoiled
-- drum, the empty shelf. A manager approving a write-off from their phone needs to see something.

insert into public.document_sequences (doc_type, year, prefix, padding, per_year) values
  ('damage_report', 0, 'DMG', 5, true)
on conflict (doc_type, year) do nothing;

/* The chart of accounts is reference data from seed.sql, so on a database that has been seeded this
   adds the rule straight away, and on a fresh one built from migrations alone it is skipped and
   seed.sql carries the same row. Either way the rule is there before anything can be written off. */
insert into public.posting_rules (event_code, description, debit_account_id, credit_account_id, notes)
select 'stock_damage', 'Damaged or lost stock written off', dr.id, cr.id,
       'Dr Consumables / Cr Consumables inventory'
from public.accounts dr, public.accounts cr
where dr.code = '5010' and cr.code = '1200'
on conflict (event_code) do nothing;

create table if not exists public.damage_reports (
  id uuid primary key default gen_random_uuid(),
  damage_no text unique,
  stock_location_id uuid not null references public.stock_locations(id),
  report_date date not null default current_date,
  discovered_on date,
  circumstances text,
  contract_id uuid references public.contracts(id),
  job_order_id uuid references public.job_orders(id),
  reported_by uuid references public.profiles(id) default public.current_profile_id(),
  status text not null default 'draft' check (status in
    ('draft','pending_approval','approved','rejected','cancelled')),
  status_reason text,
  total_cost numeric(14,2) not null default 0,
  submitted_at timestamptz,
  approved_by uuid references public.profiles(id),
  approved_at timestamptz,
  journal_entry_id uuid references public.journal_entries(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists damage_reports_status_idx on public.damage_reports(status);
create index if not exists damage_reports_location_idx on public.damage_reports(stock_location_id);
create index if not exists damage_reports_date_idx on public.damage_reports(report_date desc);
create index if not exists damage_reports_reporter_idx on public.damage_reports(reported_by, created_at desc);

create table if not exists public.damage_report_lines (
  id uuid primary key default gen_random_uuid(),
  damage_report_id uuid not null references public.damage_reports(id) on delete cascade,
  line_no int not null default 1,
  cost_item_id uuid not null references public.cost_items(id),
  quantity numeric(12,3) not null check (quantity > 0),
  unit_cost numeric(14,2) not null default 0 check (unit_cost >= 0),
  amount numeric(14,2) not null default 0,
  cause text not null default 'damaged' check (cause in
    ('damaged','expired','spoiled','lost','stolen','faulty_on_delivery','other')),
  note text,
  unique (damage_report_id, cost_item_id, cause)
);
create index if not exists damage_report_lines_report_idx on public.damage_report_lines(damage_report_id, line_no);
create index if not exists damage_report_lines_item_idx on public.damage_report_lines(cost_item_id);

-- ----------------------------------------------------------------------------- the evidence
/* Photos and documents hang off the shared attachments table with entity_type 'damage_report'.
   This counts them, because the submit step refuses to go ahead without at least one. */
create or replace function public.damage_evidence_count(p_damage_report_id uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.attachments
  where entity_type = 'damage_report' and entity_id = p_damage_report_id
$$;

revoke all on function public.damage_evidence_count(uuid) from public;
grant execute on function public.damage_evidence_count(uuid) to authenticated;

-- ---------------------------------------------------------------------------- write the report
/* Header and every damaged item in one call, so the screen is a list the store keeper fills in.
   Unit costs are taken from the catalogue at the time of writing, not typed, so the value of a
   write-off cannot be talked up or down on the form. */
create or replace function public.save_damage_report(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := nullif(p ->> 'id', '')::uuid;
  v_status text;
  v_location uuid := nullif(p ->> 'stock_location_id', '')::uuid;
  v_line jsonb;
  v_item uuid;
  v_qty numeric;
  v_cause text;
  ci public.cost_items;
  v_n int := 0;
  v_total numeric := 0;
  v_on_hand numeric;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager','fleet_manager']);

  if v_location is null then
    select id into v_location from public.stock_locations where is_default and archived_at is null limit 1;
  end if;
  if v_location is null then
    raise exception 'There is no store to report against yet. Add a stock location under Supplies first.';
  end if;

  if v_id is null then
    insert into public.damage_reports (damage_no, stock_location_id, discovered_on, circumstances,
      contract_id, job_order_id)
    values (public.next_doc_no('damage_report', current_date), v_location,
      nullif(p ->> 'discovered_on', '')::date,
      nullif(btrim(coalesce(p ->> 'circumstances', '')), ''),
      nullif(p ->> 'contract_id', '')::uuid,
      nullif(p ->> 'job_order_id', '')::uuid)
    returning id into v_id;
  else
    select status into v_status from public.damage_reports where id = v_id;
    if v_status is null then raise exception 'That damage report no longer exists'; end if;
    if v_status not in ('draft','rejected') then
      raise exception 'This report is already % and cannot be changed. Write a new one instead.', v_status;
    end if;
    update public.damage_reports set
      stock_location_id = v_location,
      discovered_on = nullif(p ->> 'discovered_on', '')::date,
      circumstances = nullif(btrim(coalesce(p ->> 'circumstances', '')), ''),
      contract_id = nullif(p ->> 'contract_id', '')::uuid,
      job_order_id = nullif(p ->> 'job_order_id', '')::uuid,
      status = 'draft', status_reason = null, updated_at = now()
    where id = v_id;
    delete from public.damage_report_lines where damage_report_id = v_id;
  end if;

  for v_line in select * from jsonb_array_elements(coalesce(p -> 'lines', '[]'::jsonb)) loop
    v_item := nullif(v_line ->> 'cost_item_id', '')::uuid;
    v_qty := nullif(v_line ->> 'quantity', '')::numeric;
    v_cause := coalesce(nullif(v_line ->> 'cause', ''), 'damaged');
    if v_item is null or coalesce(v_qty, 0) <= 0 then continue; end if;

    select * into ci from public.cost_items where id = v_item;
    if ci.id is null then raise exception 'One of those items is not in the catalogue'; end if;

    -- you cannot write off more than the store is holding
    select coalesce(quantity, 0) into v_on_hand from public.stock_levels
    where cost_item_id = v_item and location_id = v_location;
    if v_qty > coalesce(v_on_hand, 0) then
      raise exception 'There are only % % of % at this store, so % cannot be written off',
        coalesce(v_on_hand, 0), ci.unit_of_measure, ci.name, v_qty;
    end if;

    v_n := v_n + 1;
    insert into public.damage_report_lines (damage_report_id, line_no, cost_item_id, quantity,
      unit_cost, amount, cause, note)
    values (v_id, v_n, v_item, v_qty, ci.unit_cost, round(v_qty * ci.unit_cost, 2), v_cause,
      nullif(btrim(coalesce(v_line ->> 'note', '')), ''))
    on conflict (damage_report_id, cost_item_id, cause) do update
      set quantity = public.damage_report_lines.quantity + excluded.quantity,
          amount = round((public.damage_report_lines.quantity + excluded.quantity)
                         * public.damage_report_lines.unit_cost, 2);
    v_total := v_total + round(v_qty * ci.unit_cost, 2);
  end loop;

  if v_n = 0 then
    raise exception 'Add at least one damaged item';
  end if;

  update public.damage_reports set total_cost = v_total, updated_at = now() where id = v_id;
  return v_id;
end $$;

revoke all on function public.save_damage_report(jsonb) from public;
grant execute on function public.save_damage_report(jsonb) to authenticated;

-- ------------------------------------------------------------------------------- send it up
create or replace function public.submit_damage_report(p_damage_report_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare d public.damage_reports; v_lines int; v_evidence int; v_where text;
begin
  select * into d from public.damage_reports where id = p_damage_report_id for update;
  if d.id is null then raise exception 'That damage report no longer exists'; end if;
  if d.status not in ('draft','rejected') then
    raise exception 'This report is already %', d.status;
  end if;

  select count(*) into v_lines from public.damage_report_lines where damage_report_id = d.id;
  if v_lines = 0 then raise exception 'Add at least one damaged item before sending this up'; end if;

  v_evidence := public.damage_evidence_count(d.id);
  if v_evidence = 0 then
    raise exception 'Attach at least one photo or document as evidence before sending this for approval';
  end if;

  if coalesce(btrim(coalesce(d.circumstances, '')), '') = '' then
    raise exception 'Write down how the damage happened, so the manager knows what they are approving';
  end if;

  select name into v_where from public.stock_locations where id = d.stock_location_id;

  update public.damage_reports
  set status = 'pending_approval', submitted_at = now(), status_reason = null, updated_at = now()
  where id = d.id;

  perform public.request_approval('damaged_goods', d.id, d.damage_no,
    v_lines || case when v_lines = 1 then ' item' else ' items' end
      || ' to write off at ' || coalesce(v_where, 'the store')
      || ' (' || v_evidence || case when v_evidence = 1 then ' photo' else ' photos' end || ')',
    d.total_cost, '/store/damage/' || d.id);

  return d.damage_no;
end $$;

revoke all on function public.submit_damage_report(uuid) from public;
grant execute on function public.submit_damage_report(uuid) to authenticated;

-- ------------------------------------------------------- approval is what takes it out of stock
/* Only here does the stock actually move. The movements are adjustments, which the trigger from
   0014 applies to stock_levels and which that trigger will refuse if the balance has moved on in
   the meantime - if the items were issued while the report sat waiting, the write-off fails rather
   than driving the balance negative. */
create or replace function public.approve_damage_report(p_damage_report_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  d public.damage_reports;
  l record;
  v_lines jsonb := '[]'::jsonb;
  v_j uuid;
  v_total numeric := 0;
begin
  select * into d from public.damage_reports where id = p_damage_report_id for update;
  if d.id is null then raise exception 'That damage report no longer exists'; end if;
  if d.status <> 'pending_approval' then
    raise exception 'This report is %, so there is nothing to approve', d.status;
  end if;

  for l in
    select drl.*, ci.name as item_name
    from public.damage_report_lines drl
    join public.cost_items ci on ci.id = drl.cost_item_id
    where drl.damage_report_id = d.id
    order by drl.line_no
  loop
    insert into public.stock_movements (cost_item_id, location_id, movement_date, movement_type,
      quantity, unit_cost, reference_type, reference_id, contract_id, job_order_id, note)
    values (l.cost_item_id, d.stock_location_id, d.report_date, 'adjustment',
      -l.quantity, l.unit_cost, 'damage_report', d.id, d.contract_id, d.job_order_id,
      d.damage_no || ': ' || l.cause || coalesce(' - ' || l.note, ''));

    v_lines := v_lines || jsonb_build_object(
      'account_id', public.rule_debit('stock_damage'), 'debit', l.amount,
      'description', l.item_name || ' (' || l.cause || ')',
      'contract_id', d.contract_id, 'job_order_id', d.job_order_id);
    v_total := v_total + l.amount;
  end loop;

  if v_total > 0 then
    v_lines := v_lines || jsonb_build_object(
      'account_id', public.rule_credit('stock_damage'), 'credit', v_total,
      'description', 'Stock written off on ' || d.damage_no);
    v_j := public._post_journal(d.report_date, 'Damaged stock written off ' || d.damage_no,
      'damage_report', d.id, 'stock_damage', v_lines);
  end if;

  update public.damage_reports
  set status = 'approved', approved_by = public.current_profile_id(), approved_at = now(),
      journal_entry_id = v_j, total_cost = v_total, updated_at = now()
  where id = d.id;

  perform public.notify_role('accountant',
    d.damage_no || ' written off',
    'GH' || chr(8373) || ' ' || public.money_text(v_total) || ' of stock has left the books',
    '/store/damage/' || d.id, 'info');
end $$;

create or replace function public.reject_damage_report(p_damage_report_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.damage_reports
  set status = 'rejected', status_reason = p_reason, updated_at = now()
  where id = p_damage_report_id and status = 'pending_approval';
  if not found then raise exception 'That damage report is not waiting for approval'; end if;
end $$;

create or replace function public.cancel_damage_report(p_damage_report_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare d public.damage_reports;
begin
  select * into d from public.damage_reports where id = p_damage_report_id for update;
  if d.id is null then raise exception 'That damage report no longer exists'; end if;
  if d.status in ('approved','cancelled') then
    raise exception 'This report is already %', d.status;
  end if;
  if d.reported_by <> public.current_profile_id() and not public.has_any_role(array['manager','store_keeper']) then
    raise exception 'Only the person who wrote this, or a manager, can cancel it';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'Give a reason for cancelling'; end if;

  update public.approval_requests set status = 'cancelled', decided_at = now()
  where doc_type = 'damaged_goods' and doc_id = d.id and status = 'pending';

  update public.damage_reports
  set status = 'cancelled', status_reason = btrim(p_reason), updated_at = now() where id = d.id;
end $$;

revoke all on function public.cancel_damage_report(uuid, text) from public;
grant execute on function public.cancel_damage_report(uuid, text) to authenticated;

-- An approved write-off is a posted financial record, so it is never edited or deleted.
create or replace function public.trg_damage_report_locked() returns trigger
language plpgsql as $$
begin
  if tg_op = 'DELETE' then
    if old.status = 'approved' then
      raise exception 'An approved write-off is a posted record. Receive the items back in if they turned up.';
    end if;
    return old;
  end if;
  if old.status = 'approved' and new.status is distinct from old.status then
    raise exception 'An approved write-off cannot be changed. Receive the items back in if they turned up.';
  end if;
  return new;
end $$;
drop trigger if exists trg_damage_report_locked on public.damage_reports;
create trigger trg_damage_report_locked before update or delete on public.damage_reports
  for each row execute function public.trg_damage_report_locked();

-- ---------------------------------------------------------------------- register the handler
insert into public.approval_handlers (doc_type, approve_fn, reject_fn, note) values
  ('damaged_goods', 'approve_damage_report', 'reject_damage_report',
   'Approving a damage report is what takes the items out of stock and off the books')
on conflict (doc_type) do update
  set approve_fn = excluded.approve_fn, reject_fn = excluded.reject_fn, note = excluded.note;

-- -------------------------------------------------------------------------------------- RLS
/* The store keeper role did not exist when 0016 wrote the attachments and comments policies, so
   their "any staff role" lists leave it out - which would stop the one person who has to attach
   the evidence from attaching it. Both are re-applied here with the role added and nothing else
   changed. */
do $$
declare
  me text := '(select public.current_profile_id())';
  SUPER text := public._r('super_admin');
  ANY_ROLE text := public._r('manager,ops_officer,sales_exec,zonal_officer,accountant,fleet_manager,driver,executive,store_keeper');
begin
  perform public._apply_rls('attachments', ANY_ROLE, ANY_ROLE, null, format('uploaded_by = %s or %s', me, SUPER));
  perform public._apply_rls('comments', ANY_ROLE, format('%s and author_id = %s', ANY_ROLE, me), null, format('author_id = %s', me));
end $$;

do $$
declare
  me text := '(select public.current_profile_id())';
  DMG_VIEW text := public._r('manager,ops_officer,accountant,executive,store_keeper,fleet_manager');
  DMG_WRITE text := public._r('manager,ops_officer,store_keeper,fleet_manager');
begin
  perform public._apply_rls('damage_reports',
    format('%s or reported_by = %s', DMG_VIEW, me),
    DMG_WRITE,
    format('%s or (reported_by = %s and status in (''draft'',''rejected''))',
      public._r('manager,store_keeper'), me),
    format('%s and status = ''draft''', public._r('manager')));
  perform public._apply_rls('damage_report_lines',
    'exists (select 1 from public.damage_reports d where d.id = damage_report_id)',
    'exists (select 1 from public.damage_reports d where d.id = damage_report_id)',
    'exists (select 1 from public.damage_reports d where d.id = damage_report_id)',
    'exists (select 1 from public.damage_reports d where d.id = damage_report_id)');
end $$;

grant select, insert, update, delete on public.damage_reports to authenticated;
grant select, insert, update, delete on public.damage_report_lines to authenticated;
