-- 0038_purchasing.sql : buying what the store does not have.
--
-- The chain starts where a requisition runs out of stock. The store keeper raises a purchase
-- quotation listing what is short, enters what each supplier quoted, compares them side by side,
-- awards one, and that becomes a purchase order. When the goods arrive they are received against
-- the order on a goods receive note, which is what puts them into the store.
--
-- WHERE THE MONEY IS RECORDED. A delivery and its invoice rarely arrive on the same day, so the two
-- are posted separately through a goods-received-not-invoiced account:
--
--   receiving the goods   Dr Consumables inventory   Cr Goods received not invoiced
--   approving the bill    Dr Goods received not invoiced   Cr Accounts payable
--
-- That way the stock is worth something on the books from the day it lands, the money owed appears
-- when the supplier actually invoices, and the clearing account nets to nil once both have happened
-- - so anything left sitting in it is a delivery nobody has been billed for, which is worth knowing.
--
-- Bills raised from a receipt deliberately carry no stock location, because approve_bill (0013)
-- writes a stock movement for any line that has one and the receipt has already done that; two
-- movements for one delivery would count the goods twice.

/* Reference data lives in seed.sql, so these land straight away on a database that has been seeded
   and are skipped on one built from migrations alone, where seed.sql carries the same rows. */
insert into public.accounts (code, name, account_type, subtype, is_system, description)
values ('2050', 'Goods received not invoiced', 'liability', 'accrual', true,
        'Deliveries received into store that the supplier has not yet invoiced')
on conflict (code) do nothing;

insert into public.posting_rules (event_code, description, debit_account_id, credit_account_id, notes)
select 'goods_received', 'Delivery received into store', dr.id, cr.id,
       'Dr Consumables inventory / Cr Goods received not invoiced'
from public.accounts dr, public.accounts cr
where dr.code = '1200' and cr.code = '2050'
on conflict (event_code) do nothing;

insert into public.document_sequences (doc_type, year, prefix, padding, per_year) values
  ('purchase_quotation', 0, 'PQ', 5, true),
  ('purchase_order', 0, 'PO', 5, true),
  ('goods_receipt', 0, 'GRN', 5, true)
on conflict (doc_type, year) do nothing;

-- ------------------------------------------------------------------- asking suppliers for prices
create table if not exists public.purchase_quotations (
  id uuid primary key default gen_random_uuid(),
  pq_no text unique,
  requisition_id uuid references public.item_requisitions(id),
  stock_location_id uuid references public.stock_locations(id),
  needed_by date,
  reason text,
  status text not null default 'draft' check (status in ('draft','quoting','awarded','cancelled')),
  status_reason text,
  raised_by uuid references public.profiles(id) default public.current_profile_id(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists purchase_quotations_status_idx on public.purchase_quotations(status);
create index if not exists purchase_quotations_req_idx on public.purchase_quotations(requisition_id);

create table if not exists public.purchase_quotation_lines (
  id uuid primary key default gen_random_uuid(),
  purchase_quotation_id uuid not null references public.purchase_quotations(id) on delete cascade,
  line_no int not null default 1,
  cost_item_id uuid not null references public.cost_items(id),
  quantity numeric(12,3) not null check (quantity > 0),
  note text,
  unique (purchase_quotation_id, cost_item_id)
);
create index if not exists purchase_quotation_lines_pq_idx
  on public.purchase_quotation_lines(purchase_quotation_id, line_no);

/* One row per supplier who came back with a price. */
create table if not exists public.supplier_quotes (
  id uuid primary key default gen_random_uuid(),
  purchase_quotation_id uuid not null references public.purchase_quotations(id) on delete cascade,
  supplier_id uuid not null references public.suppliers(id),
  quoted_on date not null default current_date,
  valid_until date,
  delivery_days int check (delivery_days is null or delivery_days >= 0),
  reference text,
  note text,
  total numeric(14,2) not null default 0,
  complete boolean not null default false,       -- did they price every item?
  awarded boolean not null default false,
  created_by uuid references public.profiles(id) default public.current_profile_id(),
  created_at timestamptz not null default now(),
  unique (purchase_quotation_id, supplier_id)
);
create index if not exists supplier_quotes_pq_idx on public.supplier_quotes(purchase_quotation_id);
create index if not exists supplier_quotes_supplier_idx on public.supplier_quotes(supplier_id);

create table if not exists public.supplier_quote_prices (
  id uuid primary key default gen_random_uuid(),
  supplier_quote_id uuid not null references public.supplier_quotes(id) on delete cascade,
  purchase_quotation_line_id uuid not null references public.purchase_quotation_lines(id) on delete cascade,
  unit_price numeric(14,2) not null default 0 check (unit_price >= 0),
  available boolean not null default true,
  note text,
  unique (supplier_quote_id, purchase_quotation_line_id)
);
create index if not exists supplier_quote_prices_quote_idx on public.supplier_quote_prices(supplier_quote_id);

-- only one supplier can win a given quotation
create unique index if not exists supplier_quotes_one_award
  on public.supplier_quotes(purchase_quotation_id) where awarded;

-- --------------------------------------------------------------------------------- the order
create table if not exists public.purchase_orders (
  id uuid primary key default gen_random_uuid(),
  po_no text unique,
  supplier_id uuid not null references public.suppliers(id),
  purchase_quotation_id uuid references public.purchase_quotations(id),
  supplier_quote_id uuid references public.supplier_quotes(id),
  requisition_id uuid references public.item_requisitions(id),
  stock_location_id uuid not null references public.stock_locations(id),
  order_date date not null default current_date,
  expected_date date,
  status text not null default 'draft' check (status in
    ('draft','pending_approval','approved','rejected','part_received','received','cancelled')),
  status_reason text,
  total numeric(14,2) not null default 0,
  note text,
  raised_by uuid references public.profiles(id) default public.current_profile_id(),
  submitted_at timestamptz,
  approved_by uuid references public.profiles(id),
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists purchase_orders_status_idx on public.purchase_orders(status);
create index if not exists purchase_orders_supplier_idx on public.purchase_orders(supplier_id);
create index if not exists purchase_orders_req_idx on public.purchase_orders(requisition_id);
create index if not exists purchase_orders_open_idx on public.purchase_orders(expected_date)
  where status in ('approved','part_received');

create table if not exists public.purchase_order_lines (
  id uuid primary key default gen_random_uuid(),
  purchase_order_id uuid not null references public.purchase_orders(id) on delete cascade,
  line_no int not null default 1,
  cost_item_id uuid not null references public.cost_items(id),
  quantity_ordered numeric(12,3) not null check (quantity_ordered > 0),
  quantity_received numeric(12,3) not null default 0 check (quantity_received >= 0),
  unit_price numeric(14,2) not null default 0 check (unit_price >= 0),
  amount numeric(14,2) not null default 0,
  note text,
  unique (purchase_order_id, cost_item_id)
);
create index if not exists purchase_order_lines_po_idx on public.purchase_order_lines(purchase_order_id, line_no);

-- ------------------------------------------------------------------------- the goods receive note
create table if not exists public.goods_receipts (
  id uuid primary key default gen_random_uuid(),
  grn_no text unique,
  purchase_order_id uuid not null references public.purchase_orders(id),
  supplier_id uuid not null references public.suppliers(id),
  stock_location_id uuid not null references public.stock_locations(id),
  receipt_date date not null default current_date,
  supplier_waybill_no text,
  received_by uuid references public.profiles(id) default public.current_profile_id(),
  delivered_by text,
  note text,
  total_cost numeric(14,2) not null default 0,
  bill_id uuid references public.bills(id),
  journal_entry_id uuid references public.journal_entries(id),
  created_at timestamptz not null default now()
);
create index if not exists goods_receipts_po_idx on public.goods_receipts(purchase_order_id);
create index if not exists goods_receipts_date_idx on public.goods_receipts(receipt_date desc);
create index if not exists goods_receipts_bill_idx on public.goods_receipts(bill_id);

create table if not exists public.goods_receipt_lines (
  id uuid primary key default gen_random_uuid(),
  goods_receipt_id uuid not null references public.goods_receipts(id) on delete cascade,
  purchase_order_line_id uuid not null references public.purchase_order_lines(id),
  cost_item_id uuid not null references public.cost_items(id),
  quantity numeric(12,3) not null check (quantity > 0),
  unit_cost numeric(14,2) not null default 0 check (unit_cost >= 0),
  amount numeric(14,2) not null default 0,
  note text
);
create index if not exists goods_receipt_lines_grn_idx on public.goods_receipt_lines(goods_receipt_id);
create index if not exists goods_receipt_lines_line_idx on public.goods_receipt_lines(purchase_order_line_id);

-- A receipt says goods physically arrived, so it is a record, not a draft.
drop trigger if exists trg_goods_receipts_lock on public.goods_receipts;
create trigger trg_goods_receipts_lock before delete on public.goods_receipts
  for each row execute function public.trg_no_update_delete();
drop trigger if exists trg_goods_receipt_lines_lock on public.goods_receipt_lines;
create trigger trg_goods_receipt_lines_lock before update or delete on public.goods_receipt_lines
  for each row execute function public.trg_no_update_delete();

-- ------------------------------------------------------------- raise one from what is short
/* The usual way in: a requisition was approved but the store cannot fill part of it. This picks up
   exactly the shortfall - what is still owed on the requisition minus what is on the shelf. */
create or replace function public.purchase_quotation_from_requisition(p_requisition_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r public.item_requisitions;
  v_pq uuid;
  v_no text;
  rec record;
  v_n int := 0;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager','accountant']);

  select * into r from public.item_requisitions where id = p_requisition_id;
  if r.id is null then raise exception 'That requisition no longer exists'; end if;
  if r.status not in ('approved','part_issued') then
    raise exception 'Only an approved requisition can be bought against. This one is %.', r.status;
  end if;

  -- an open quotation for this requisition is added to rather than duplicated
  select id into v_pq from public.purchase_quotations
  where requisition_id = p_requisition_id and status in ('draft','quoting')
  order by created_at desc limit 1;

  if v_pq is null then
    v_no := public.next_doc_no('purchase_quotation', current_date);
    insert into public.purchase_quotations (pq_no, requisition_id, stock_location_id, needed_by, reason)
    values (v_no, r.id, r.stock_location_id, r.needed_by,
      'Short on ' || coalesce(r.requisition_no, 'a requisition'))
    returning id into v_pq;
  else
    select pq_no into v_no from public.purchase_quotations where id = v_pq;
  end if;

  for rec in
    select a.cost_item_id, a.shortfall, a.item_name
    from public.requisition_availability(p_requisition_id) a
    where a.shortfall > 0
  loop
    insert into public.purchase_quotation_lines (purchase_quotation_id, line_no, cost_item_id, quantity, note)
    values (v_pq,
      coalesce((select max(line_no) from public.purchase_quotation_lines
                where purchase_quotation_id = v_pq), 0) + 1,
      rec.cost_item_id, rec.shortfall,
      'Short on ' || coalesce(r.requisition_no, 'requisition'))
    on conflict (purchase_quotation_id, cost_item_id) do update
      set quantity = greatest(public.purchase_quotation_lines.quantity, excluded.quantity);
    v_n := v_n + 1;
  end loop;

  if v_n = 0 then
    if v_no is not null and not exists (
      select 1 from public.purchase_quotation_lines where purchase_quotation_id = v_pq
    ) then
      delete from public.purchase_quotations where id = v_pq;
    end if;
    return jsonb_build_object('created', false, 'lines', 0,
      'message', 'Everything on this requisition is in stock, so there is nothing to buy.');
  end if;

  return jsonb_build_object('created', true, 'purchase_quotation_id', v_pq, 'pq_no', v_no,
    'lines', v_n,
    'message', v_n || case when v_n = 1 then ' item' else ' items' end
      || ' to get prices for. Add what each supplier quoted, then award the best one.');
end $$;

revoke all on function public.purchase_quotation_from_requisition(uuid) from public;
grant execute on function public.purchase_quotation_from_requisition(uuid) to authenticated;

-- ---------------------------------------------------------------- raise or edit one by hand
create or replace function public.save_purchase_quotation(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := nullif(p ->> 'id', '')::uuid;
  v_status text;
  v_location uuid := nullif(p ->> 'stock_location_id', '')::uuid;
  v_line jsonb;
  v_item uuid;
  v_qty numeric;
  v_n int := 0;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager','accountant']);

  if v_location is null then
    select id into v_location from public.stock_locations where is_default and archived_at is null limit 1;
  end if;
  if v_location is null then
    raise exception 'There is no store to buy into yet. Add a stock location under Supplies first.';
  end if;

  if v_id is null then
    insert into public.purchase_quotations (pq_no, requisition_id, stock_location_id, needed_by, reason)
    values (public.next_doc_no('purchase_quotation', current_date),
      nullif(p ->> 'requisition_id', '')::uuid, v_location,
      nullif(p ->> 'needed_by', '')::date,
      nullif(btrim(coalesce(p ->> 'reason', '')), ''))
    returning id into v_id;
  else
    select status into v_status from public.purchase_quotations where id = v_id;
    if v_status is null then raise exception 'That purchase quotation no longer exists'; end if;
    if v_status not in ('draft','quoting') then
      raise exception 'This quotation is already % and cannot be changed', v_status;
    end if;
    update public.purchase_quotations set
      stock_location_id = v_location,
      needed_by = nullif(p ->> 'needed_by', '')::date,
      reason = nullif(btrim(coalesce(p ->> 'reason', '')), ''),
      updated_at = now()
    where id = v_id;
  end if;

  for v_line in select * from jsonb_array_elements(coalesce(p -> 'lines', '[]'::jsonb)) loop
    v_item := nullif(v_line ->> 'cost_item_id', '')::uuid;
    v_qty := nullif(v_line ->> 'quantity', '')::numeric;
    if v_item is null or coalesce(v_qty, 0) <= 0 then continue; end if;
    v_n := v_n + 1;
    insert into public.purchase_quotation_lines (purchase_quotation_id, line_no, cost_item_id, quantity, note)
    values (v_id, v_n, v_item, v_qty, nullif(btrim(coalesce(v_line ->> 'note', '')), ''))
    on conflict (purchase_quotation_id, cost_item_id) do update
      set quantity = excluded.quantity, note = excluded.note;
  end loop;

  if v_n = 0 then
    raise exception 'Add at least one item to get prices for';
  end if;

  return v_id;
end $$;

revoke all on function public.save_purchase_quotation(jsonb) from public;
grant execute on function public.save_purchase_quotation(jsonb) to authenticated;

-- ------------------------------------------------------------- what a supplier came back with
/* One supplier's whole quote in one call: their terms plus a price against every line. A supplier
   who cannot supply an item at all is recorded with available = false rather than left blank, so
   the comparison can say "they do not have it" instead of silently showing nothing. */
create or replace function public.record_supplier_quote(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_pq uuid := nullif(p ->> 'purchase_quotation_id', '')::uuid;
  v_supplier uuid := nullif(p ->> 'supplier_id', '')::uuid;
  v_quote uuid;
  v_status text;
  v_price jsonb;
  v_line uuid;
  v_total numeric := 0;
  v_priced int := 0;
  v_lines int;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager','accountant']);

  if v_pq is null then raise exception 'Say which purchase quotation this is for'; end if;
  if v_supplier is null then raise exception 'Choose the supplier who gave this price'; end if;

  select status into v_status from public.purchase_quotations where id = v_pq;
  if v_status is null then raise exception 'That purchase quotation no longer exists'; end if;
  if v_status not in ('draft','quoting') then
    raise exception 'This quotation is already %, so no more prices can be added', v_status;
  end if;

  insert into public.supplier_quotes (purchase_quotation_id, supplier_id, quoted_on, valid_until,
    delivery_days, reference, note)
  values (v_pq, v_supplier,
    coalesce(nullif(p ->> 'quoted_on', '')::date, current_date),
    nullif(p ->> 'valid_until', '')::date,
    nullif(p ->> 'delivery_days', '')::int,
    nullif(btrim(coalesce(p ->> 'reference', '')), ''),
    nullif(btrim(coalesce(p ->> 'note', '')), ''))
  on conflict (purchase_quotation_id, supplier_id) do update
    set quoted_on = excluded.quoted_on, valid_until = excluded.valid_until,
        delivery_days = excluded.delivery_days, reference = excluded.reference, note = excluded.note
  returning id into v_quote;

  if (select awarded from public.supplier_quotes where id = v_quote) then
    raise exception 'This supplier has already been awarded the order. Cancel the award first.';
  end if;

  delete from public.supplier_quote_prices where supplier_quote_id = v_quote;

  for v_price in select * from jsonb_array_elements(coalesce(p -> 'prices', '[]'::jsonb)) loop
    v_line := nullif(v_price ->> 'purchase_quotation_line_id', '')::uuid;
    if v_line is null then continue; end if;
    if not exists (select 1 from public.purchase_quotation_lines
                   where id = v_line and purchase_quotation_id = v_pq) then
      raise exception 'One of those prices is against an item that is not on this quotation';
    end if;

    insert into public.supplier_quote_prices (supplier_quote_id, purchase_quotation_line_id,
      unit_price, available, note)
    values (v_quote, v_line,
      coalesce(nullif(v_price ->> 'unit_price', '')::numeric, 0),
      coalesce((v_price ->> 'available')::boolean, true),
      nullif(btrim(coalesce(v_price ->> 'note', '')), ''));
  end loop;

  select coalesce(sum(round(pl.quantity * sp.unit_price, 2)), 0), count(*) filter (where sp.available)
  into v_total, v_priced
  from public.supplier_quote_prices sp
  join public.purchase_quotation_lines pl on pl.id = sp.purchase_quotation_line_id
  where sp.supplier_quote_id = v_quote and sp.available;

  select count(*) into v_lines from public.purchase_quotation_lines where purchase_quotation_id = v_pq;

  update public.supplier_quotes
  set total = v_total, complete = (v_priced >= v_lines)
  where id = v_quote;

  update public.purchase_quotations set status = 'quoting', updated_at = now()
  where id = v_pq and status = 'draft';

  return v_quote;
end $$;

revoke all on function public.record_supplier_quote(jsonb) from public;
grant execute on function public.record_supplier_quote(jsonb) to authenticated;

-- ------------------------------------------------------------------------- compare them
/* One row per item per supplier, with the cheapest available price on each item flagged. The
   screen pivots this into a grid; keeping it long means a new supplier needs no code change. */
create or replace function public.compare_supplier_quotes(p_purchase_quotation_id uuid)
returns table (
  line_id uuid, item_code text, item_name text, unit text, quantity numeric,
  supplier_quote_id uuid, supplier_id uuid, supplier_name text,
  unit_price numeric, available boolean, line_total numeric, is_cheapest boolean,
  supplier_total numeric, delivery_days int, complete boolean, awarded boolean
)
language sql stable security definer set search_path = public as $$
  with priced as (
    select pl.id as line_id, ci.code, ci.name, ci.unit_of_measure, pl.quantity, pl.line_no,
           sq.id as sq_id, sq.supplier_id, s.name as supplier_name,
           sp.unit_price, sp.available,
           round(pl.quantity * sp.unit_price, 2) as line_total,
           sq.total as supplier_total, sq.delivery_days, sq.complete, sq.awarded
    from public.purchase_quotation_lines pl
    join public.cost_items ci on ci.id = pl.cost_item_id
    join public.supplier_quotes sq on sq.purchase_quotation_id = pl.purchase_quotation_id
    join public.suppliers s on s.id = sq.supplier_id
    left join public.supplier_quote_prices sp
      on sp.supplier_quote_id = sq.id and sp.purchase_quotation_line_id = pl.id
    where pl.purchase_quotation_id = p_purchase_quotation_id
  )
  select line_id, code, name, unit_of_measure, quantity,
         sq_id, supplier_id, supplier_name,
         unit_price, coalesce(available, false), line_total,
         coalesce(available, false)
           and line_total = min(case when available then line_total end) over (partition by line_id),
         supplier_total, delivery_days, complete, awarded
  from priced
  order by line_no, supplier_name
$$;

revoke all on function public.compare_supplier_quotes(uuid) from public;
grant execute on function public.compare_supplier_quotes(uuid) to authenticated;

-- ---------------------------------------------------------------------------------- award one
/* Buying from one supplier, as asked: the winning quote becomes a purchase order, which then goes
   for approval before anybody commits the company's money. Items the winner cannot supply are left
   off the order and reported back, so they can be bought elsewhere rather than quietly dropped. */
create or replace function public.award_supplier_quote(p_supplier_quote_id uuid, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  q public.supplier_quotes;
  pq public.purchase_quotations;
  v_po uuid;
  v_no text;
  rec record;
  v_n int := 0;
  v_skipped int := 0;
  v_total numeric := 0;
  v_supplier text;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager','accountant']);

  select * into q from public.supplier_quotes where id = p_supplier_quote_id for update;
  if q.id is null then raise exception 'That supplier quote no longer exists'; end if;
  if q.awarded then raise exception 'This quote has already been awarded'; end if;

  select * into pq from public.purchase_quotations where id = q.purchase_quotation_id for update;
  if pq.status = 'awarded' then
    raise exception 'This quotation has already been awarded to a supplier';
  end if;
  if pq.status = 'cancelled' then
    raise exception 'This quotation was cancelled';
  end if;

  select name into v_supplier from public.suppliers where id = q.supplier_id;
  v_no := public.next_doc_no('purchase_order', current_date);

  insert into public.purchase_orders (po_no, supplier_id, purchase_quotation_id, supplier_quote_id,
    requisition_id, stock_location_id, expected_date, note, status)
  values (v_no, q.supplier_id, pq.id, q.id, pq.requisition_id,
    coalesce(pq.stock_location_id,
      (select id from public.stock_locations where is_default and archived_at is null limit 1)),
    case when q.delivery_days is not null then current_date + q.delivery_days else pq.needed_by end,
    nullif(btrim(coalesce(p_note, '')), ''), 'draft')
  returning id into v_po;

  for rec in
    select pl.id, pl.cost_item_id, pl.quantity, sp.unit_price, sp.available, ci.name as item_name
    from public.purchase_quotation_lines pl
    join public.cost_items ci on ci.id = pl.cost_item_id
    left join public.supplier_quote_prices sp
      on sp.supplier_quote_id = q.id and sp.purchase_quotation_line_id = pl.id
    where pl.purchase_quotation_id = pq.id
    order by pl.line_no
  loop
    if rec.available is not true or coalesce(rec.unit_price, 0) <= 0 then
      v_skipped := v_skipped + 1;
      continue;
    end if;
    v_n := v_n + 1;
    insert into public.purchase_order_lines (purchase_order_id, line_no, cost_item_id,
      quantity_ordered, unit_price, amount)
    values (v_po, v_n, rec.cost_item_id, rec.quantity, rec.unit_price,
      round(rec.quantity * rec.unit_price, 2));
    v_total := v_total + round(rec.quantity * rec.unit_price, 2);
  end loop;

  if v_n = 0 then
    delete from public.purchase_orders where id = v_po;
    raise exception '% did not price any of these items, so there is nothing to order from them', v_supplier;
  end if;

  update public.purchase_orders set total = v_total, updated_at = now() where id = v_po;
  update public.supplier_quotes set awarded = true where id = q.id;
  update public.purchase_quotations set status = 'awarded', updated_at = now() where id = pq.id;

  return jsonb_build_object('purchase_order_id', v_po, 'po_no', v_no, 'supplier', v_supplier,
    'lines', v_n, 'total', v_total, 'not_available', v_skipped,
    'message', 'Purchase order ' || v_no || ' raised for ' || v_supplier
      || case when v_skipped > 0 then '. ' || v_skipped
           || case when v_skipped = 1 then ' item they could not supply was' else ' items they could not supply were' end
           || ' left off - buy those separately.'
         else '. Send it for approval when you are ready.' end);
end $$;

revoke all on function public.award_supplier_quote(uuid, text) from public;
grant execute on function public.award_supplier_quote(uuid, text) to authenticated;

-- --------------------------------------------------------------------- the order's own workflow
create or replace function public.submit_purchase_order(p_purchase_order_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare po public.purchase_orders; v_supplier text; v_lines int;
begin
  select * into po from public.purchase_orders where id = p_purchase_order_id for update;
  if po.id is null then raise exception 'That purchase order no longer exists'; end if;
  if po.status not in ('draft','rejected') then
    raise exception 'This purchase order is already %', po.status;
  end if;

  select count(*) into v_lines from public.purchase_order_lines where purchase_order_id = po.id;
  if v_lines = 0 then raise exception 'Add at least one item before sending this for approval'; end if;

  select name into v_supplier from public.suppliers where id = po.supplier_id;

  update public.purchase_orders
  set status = 'pending_approval', submitted_at = now(), status_reason = null, updated_at = now()
  where id = po.id;

  perform public.request_approval('purchase_order', po.id, po.po_no,
    v_lines || case when v_lines = 1 then ' item' else ' items' end || ' from ' || v_supplier
      || case when po.expected_date is not null
              then ', expected ' || public.date_text(po.expected_date) else '' end,
    po.total, '/purchasing/orders/' || po.id);

  return po.po_no;
end $$;

revoke all on function public.submit_purchase_order(uuid) from public;
grant execute on function public.submit_purchase_order(uuid) to authenticated;

create or replace function public.approve_purchase_order(p_purchase_order_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare po public.purchase_orders; v_supplier text;
begin
  select * into po from public.purchase_orders where id = p_purchase_order_id for update;
  if po.id is null then raise exception 'That purchase order no longer exists'; end if;
  if po.status <> 'pending_approval' then
    raise exception 'This purchase order is %, so there is nothing to approve', po.status;
  end if;

  update public.purchase_orders
  set status = 'approved', approved_by = public.current_profile_id(), approved_at = now(), updated_at = now()
  where id = po.id;

  select name into v_supplier from public.suppliers where id = po.supplier_id;

  perform public.notify_role('store_keeper',
    po.po_no || ' is approved - order it',
    'Buy from ' || v_supplier || ' (GH' || chr(8373) || ' ' || public.money_text(po.total) || ')'
      || case when po.expected_date is not null
              then ', expected ' || public.date_text(po.expected_date) else '' end,
    '/purchasing/orders/' || po.id, 'info');
end $$;

create or replace function public.reject_purchase_order(p_purchase_order_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.purchase_orders
  set status = 'rejected', status_reason = p_reason, updated_at = now()
  where id = p_purchase_order_id and status = 'pending_approval';
  if not found then raise exception 'That purchase order is not waiting for approval'; end if;
end $$;

create or replace function public.cancel_purchase_order(p_purchase_order_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare po public.purchase_orders;
begin
  perform public.require_role(array['store_keeper','ops_officer','manager','accountant']);
  select * into po from public.purchase_orders where id = p_purchase_order_id for update;
  if po.id is null then raise exception 'That purchase order no longer exists'; end if;
  if po.status in ('received','cancelled') then
    raise exception 'This purchase order is already %', po.status;
  end if;
  if po.status = 'part_received' then
    raise exception 'Some of this order has already arrived, so it cannot be cancelled. Receive the rest or leave it part received.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'Give a reason for cancelling'; end if;

  update public.approval_requests set status = 'cancelled', decided_at = now()
  where doc_type = 'purchase_order' and doc_id = po.id and status = 'pending';

  update public.purchase_orders
  set status = 'cancelled', status_reason = btrim(p_reason), updated_at = now() where id = po.id;

  -- the quotation goes back to being open so another supplier can be awarded
  update public.supplier_quotes set awarded = false where id = po.supplier_quote_id;
  update public.purchase_quotations set status = 'quoting', updated_at = now()
  where id = po.purchase_quotation_id and status = 'awarded';
end $$;

revoke all on function public.cancel_purchase_order(uuid, text) from public;
grant execute on function public.cancel_purchase_order(uuid, text) to authenticated;

-- ------------------------------------------------------------------------------ receive goods
/* The delivery arrives. This is the only place purchased stock enters the store. Short deliveries
   are normal, so the order stays open until everything has come or somebody closes it.

   p_lines is [{ "po_line_id": uuid, "quantity": numeric, "unit_cost": numeric, "note": text }, ...].
   unit_cost defaults to what was ordered; it is there because suppliers sometimes deliver at a
   different price and the store records what actually happened. */
create or replace function public.receive_goods(
  p_purchase_order_id uuid, p_lines jsonb,
  p_supplier_waybill_no text default null, p_delivered_by text default null,
  p_receipt_date date default null, p_note text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  po public.purchase_orders;
  v_grn uuid;
  v_no text;
  v_line jsonb;
  v_line_id uuid;
  v_qty numeric;
  v_cost numeric;
  l public.purchase_order_lines;
  ci public.cost_items;
  v_allowed numeric;
  v_total numeric := 0;
  v_count int := 0;
  v_outstanding numeric;
  v_lines jsonb := '[]'::jsonb;
  v_journal uuid;
  v_supplier text;
  v_date date := coalesce(p_receipt_date, current_date);
begin
  perform public.require_role(array['store_keeper','ops_officer','manager']);

  select * into po from public.purchase_orders where id = p_purchase_order_id for update;
  if po.id is null then raise exception 'That purchase order no longer exists'; end if;
  if po.status not in ('approved','part_received') then
    raise exception 'Only an approved purchase order can be received against. This one is %.', po.status;
  end if;
  if v_date > current_date then
    raise exception 'A delivery cannot be dated in the future';
  end if;

  v_no := public.next_doc_no('goods_receipt', v_date);
  select name into v_supplier from public.suppliers where id = po.supplier_id;

  insert into public.goods_receipts (grn_no, purchase_order_id, supplier_id, stock_location_id,
    receipt_date, supplier_waybill_no, delivered_by, note)
  values (v_no, po.id, po.supplier_id, po.stock_location_id, v_date,
    nullif(btrim(coalesce(p_supplier_waybill_no, '')), ''),
    nullif(btrim(coalesce(p_delivered_by, '')), ''),
    nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_grn;

  for v_line in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    v_line_id := nullif(v_line ->> 'po_line_id', '')::uuid;
    v_qty := nullif(v_line ->> 'quantity', '')::numeric;
    if v_line_id is null or coalesce(v_qty, 0) <= 0 then continue; end if;

    select * into l from public.purchase_order_lines
    where id = v_line_id and purchase_order_id = po.id for update;
    if l.id is null then
      raise exception 'One of those lines is not part of this purchase order';
    end if;
    select * into ci from public.cost_items where id = l.cost_item_id;

    v_allowed := l.quantity_ordered - l.quantity_received;
    if v_qty > v_allowed then
      raise exception 'Only % % of % is still outstanding on this order', v_allowed, ci.unit_of_measure, ci.name;
    end if;

    v_cost := coalesce(nullif(v_line ->> 'unit_cost', '')::numeric, l.unit_price);

    insert into public.goods_receipt_lines (goods_receipt_id, purchase_order_line_id, cost_item_id,
      quantity, unit_cost, amount, note)
    values (v_grn, l.id, l.cost_item_id, v_qty, v_cost, round(v_qty * v_cost, 2),
      nullif(btrim(coalesce(v_line ->> 'note', '')), ''));

    insert into public.stock_movements (cost_item_id, location_id, movement_date, movement_type,
      quantity, unit_cost, reference_type, reference_id, note)
    values (l.cost_item_id, po.stock_location_id, v_date, 'receipt', v_qty, v_cost,
      'goods_receipt', v_grn, 'GRN ' || v_no || ' on ' || po.po_no);

    update public.purchase_order_lines set quantity_received = quantity_received + v_qty where id = l.id;

    v_lines := v_lines || jsonb_build_object(
      'account_id', public.rule_debit('goods_received'), 'debit', round(v_qty * v_cost, 2),
      'description', ci.name, 'supplier_id', po.supplier_id);

    v_total := v_total + round(v_qty * v_cost, 2);
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then raise exception 'Nothing was entered as received'; end if;

  v_lines := v_lines || jsonb_build_object(
    'account_id', public.rule_credit('goods_received'), 'credit', v_total,
    'description', 'Received on ' || v_no, 'supplier_id', po.supplier_id);

  update public.goods_receipts set total_cost = v_total where id = v_grn;

  /* The value goes on the books now, against the clearing account, rather than waiting for the
     supplier's invoice. Without this the store would be holding goods the ledger says are worth
     nothing, and issuing them would drive inventory negative until the bill turned up. */
  if v_total > 0 then
    v_journal := public._post_journal(v_date,
      'Goods received ' || v_no || ' from ' || coalesce(v_supplier, 'a supplier'),
      'goods_receipt', v_grn, 'goods_received', v_lines);
    update public.goods_receipts set journal_entry_id = v_journal where id = v_grn;
  end if;

  select coalesce(sum(quantity_ordered - quantity_received), 0) into v_outstanding
  from public.purchase_order_lines where purchase_order_id = po.id;

  update public.purchase_orders
  set status = case when v_outstanding <= 0 then 'received' else 'part_received' end, updated_at = now()
  where id = po.id;

  -- the accounts office needs to know a bill is coming
  perform public.notify_role('accountant',
    'Goods received on ' || po.po_no,
    v_count || case when v_count = 1 then ' item' else ' items' end
      || ' worth GH' || chr(8373) || ' ' || public.money_text(v_total)
      || ' came in on ' || v_no || '. Raise the supplier bill when it arrives.',
    '/purchasing/receipts/' || v_grn, 'info');

  -- anybody still waiting on a requisition behind this order can now be served
  if po.requisition_id is not null then
    perform public.notify_role('store_keeper',
      'Stock arrived for a waiting requisition',
      'GRN ' || v_no || ' has come in. Issue the outstanding items.',
      '/store/issue/' || po.requisition_id, 'info');
  end if;

  return jsonb_build_object('goods_receipt_id', v_grn, 'grn_no', v_no, 'lines', v_count,
    'total_cost', v_total, 'outstanding', v_outstanding,
    'status', case when v_outstanding <= 0 then 'received' else 'part_received' end);
end $$;

revoke all on function public.receive_goods(uuid, jsonb, text, text, date, text) from public;
grant execute on function public.receive_goods(uuid, jsonb, text, text, date, text) to authenticated;

-- --------------------------------------------------------------------------- bill the delivery
/* Turns a receipt into a draft supplier bill so the accountant does not retype it. The lines carry
   no stock location on purpose - see the note at the top of this file. */
create or replace function public.bill_from_goods_receipt(p_goods_receipt_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  g public.goods_receipts;
  po public.purchase_orders;
  v_bill uuid;
  v_no text;
  v_terms int;
  rec record;
  v_total numeric := 0;
  v_account uuid;
begin
  perform public.require_role(array['accountant','manager']);

  select * into g from public.goods_receipts where id = p_goods_receipt_id for update;
  if g.id is null then raise exception 'That goods receive note no longer exists'; end if;
  if g.bill_id is not null then
    raise exception 'A bill has already been raised for this delivery';
  end if;

  select * into po from public.purchase_orders where id = g.purchase_order_id;
  select payment_terms_days into v_terms from public.suppliers where id = g.supplier_id;
  /* The inventory was already debited when the goods arrived, so the bill clears the accrual
     instead: approve_bill posts Dr Goods received not invoiced / Cr Accounts payable. */
  v_account := public.rule_credit('goods_received');
  v_no := public.next_doc_no('bill', g.receipt_date);

  insert into public.bills (bill_no, supplier_id, supplier_ref, bill_date, due_date, status, notes)
  values (v_no, g.supplier_id, g.supplier_waybill_no, g.receipt_date,
    g.receipt_date + coalesce(v_terms, 30), 'draft',
    'Goods received on ' || g.grn_no || ' against ' || coalesce(po.po_no, 'a purchase order'))
  returning id into v_bill;

  for rec in
    select grl.cost_item_id, grl.quantity, grl.unit_cost, grl.amount, ci.name
    from public.goods_receipt_lines grl
    join public.cost_items ci on ci.id = grl.cost_item_id
    where grl.goods_receipt_id = g.id
  loop
    insert into public.bill_lines (bill_id, account_id, description, cost_item_id,
      quantity, unit_cost, amount, stock_location_id)
    values (v_bill, v_account, rec.name, rec.cost_item_id,
      rec.quantity, rec.unit_cost, rec.amount, null);
    v_total := v_total + rec.amount;
  end loop;

  update public.bills set total = v_total, balance = v_total where id = v_bill;
  update public.goods_receipts set bill_id = v_bill where id = g.id;

  return jsonb_build_object('bill_id', v_bill, 'bill_no', v_no, 'total', v_total,
    'message', 'Draft bill ' || v_no || ' raised for GH' || chr(8373) || ' '
      || public.money_text(v_total) || '. Check it and send it for approval.');
end $$;

revoke all on function public.bill_from_goods_receipt(uuid) from public;
grant execute on function public.bill_from_goods_receipt(uuid) to authenticated;

-- ------------------------------------------------------------------- approval dispatch, by table
/* decide_approval used a CASE over document types, which meant editing that function every time a
   new kind of document needed approving. The handlers live in a table instead: a document type
   registers the functions that carry out its own approve and reject, and decide_approval calls
   whatever is registered. Only a Super Admin can change the table, and the names go through %I, so
   nothing here can be used to call something else. */
create table if not exists public.approval_handlers (
  doc_type text primary key,
  approve_fn text not null,
  reject_fn text not null,
  note text
);

insert into public.approval_handlers (doc_type, approve_fn, reject_fn, note) values
  ('estimate',         'approve_estimate',         'reject_estimate',         'Accepting an estimate turns it into a quotation'),
  ('job_order',        'approve_job_order',        'reject_job_order',        'Approving a job order releases it to operations'),
  ('contract',         'approve_contract',         'reject_contract',         'Approving a contract starts its billing schedule'),
  ('supplier_bill',    'approve_bill',             'reject_bill',             'Approving a bill posts it to the ledger'),
  ('item_requisition', 'approve_item_requisition', 'reject_item_requisition', 'Approving a requisition tells the store keeper to issue it'),
  ('purchase_order',   'approve_purchase_order',   'reject_purchase_order',   'Approving a purchase order releases it to the supplier')
on conflict (doc_type) do update
  set approve_fn = excluded.approve_fn, reject_fn = excluded.reject_fn, note = excluded.note;

create or replace function public.decide_approval(p_request_id uuid, p_approve boolean, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.approval_requests; v_me uuid; h public.approval_handlers;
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

  select * into h from public.approval_handlers where doc_type = r.doc_type;

  if h.doc_type is not null then
    if p_approve then
      execute format('select public.%I($1)', h.approve_fn) using r.doc_id;
    else
      execute format('select public.%I($1, $2)', h.reject_fn) using r.doc_id, p_reason;
    end if;
  end if;
  -- a document type with no handler is one whose approval is the record itself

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

-- -------------------------------------------------------------------------------------- queues
create or replace function public.purchasing_queue()
returns table (
  kind text, id uuid, doc_no text, supplier_name text, status text,
  needed_by date, total numeric, lines int, updated_at timestamptz
)
language sql stable security definer set search_path = public as $$
  select 'quotation', q.id, q.pq_no, null::text, q.status, q.needed_by, null::numeric,
         (select count(*)::int from public.purchase_quotation_lines l where l.purchase_quotation_id = q.id),
         q.updated_at
  from public.purchase_quotations q
  where q.status in ('draft','quoting')
  union all
  select 'order', po.id, po.po_no, s.name, po.status, po.expected_date, po.total,
         (select count(*)::int from public.purchase_order_lines l where l.purchase_order_id = po.id),
         po.updated_at
  from public.purchase_orders po
  join public.suppliers s on s.id = po.supplier_id
  where po.status in ('draft','pending_approval','approved','part_received')
  order by 7 nulls last, 9 desc
$$;

revoke all on function public.purchasing_queue() from public;
grant execute on function public.purchasing_queue() to authenticated;

-- -------------------------------------------------------------------------------------------- RLS
do $$
declare
  me text := '(select public.current_profile_id())';
  BUY_VIEW text := public._r('manager,ops_officer,accountant,executive,store_keeper');
  BUY_WRITE text := public._r('manager,ops_officer,accountant,store_keeper');
  SUPER text := public._r('super_admin');
begin
  perform public._apply_rls('purchase_quotations', BUY_VIEW, BUY_WRITE, BUY_WRITE, BUY_WRITE);
  perform public._apply_rls('purchase_quotation_lines',
    'exists (select 1 from public.purchase_quotations q where q.id = purchase_quotation_id)',
    'exists (select 1 from public.purchase_quotations q where q.id = purchase_quotation_id)',
    'exists (select 1 from public.purchase_quotations q where q.id = purchase_quotation_id)',
    'exists (select 1 from public.purchase_quotations q where q.id = purchase_quotation_id)');
  perform public._apply_rls('supplier_quotes',
    'exists (select 1 from public.purchase_quotations q where q.id = purchase_quotation_id)',
    BUY_WRITE, BUY_WRITE, BUY_WRITE);
  perform public._apply_rls('supplier_quote_prices',
    'exists (select 1 from public.supplier_quotes sq where sq.id = supplier_quote_id)',
    BUY_WRITE, BUY_WRITE, BUY_WRITE);
  perform public._apply_rls('purchase_orders', BUY_VIEW, BUY_WRITE, BUY_WRITE, null);
  perform public._apply_rls('purchase_order_lines',
    'exists (select 1 from public.purchase_orders po where po.id = purchase_order_id)',
    BUY_WRITE, BUY_WRITE, BUY_WRITE);
  perform public._apply_rls('goods_receipts', BUY_VIEW, null, null, null);
  perform public._apply_rls('goods_receipt_lines',
    'exists (select 1 from public.goods_receipts g where g.id = goods_receipt_id)', null, null, null);
  perform public._apply_rls('approval_handlers', '(select auth.uid()) is not null', SUPER, SUPER, SUPER);
end $$;

grant select, insert, update, delete on public.purchase_quotations to authenticated;
grant select, insert, update, delete on public.purchase_quotation_lines to authenticated;
grant select, insert, update, delete on public.supplier_quotes to authenticated;
grant select, insert, update, delete on public.supplier_quote_prices to authenticated;
grant select, insert, update on public.purchase_orders to authenticated;
grant select, insert, update, delete on public.purchase_order_lines to authenticated;
grant select on public.goods_receipts to authenticated;
grant select on public.goods_receipt_lines to authenticated;
grant select on public.approval_handlers to authenticated;
