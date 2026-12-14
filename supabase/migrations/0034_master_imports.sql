-- 0034: import master data from a spreadsheet, the way customers already could.
--
-- Each function takes the rows as jsonb and returns one result per row, so a bad row reports its
-- own reason and the rest still land. They are security invoker, so the caller's own row-level
-- security and roles decide what may be written - an import is not a way round permissions.
--
-- Text comes in from a spreadsheet, so every value is trimmed, blanks become null rather than
-- empty strings, and anything with a fixed set of values is lower-cased before the table's check
-- constraint sees it. That turns "Driver " in a cell into a row that loads rather than one that
-- fails on a constraint the person cannot see.

-- Blank cells arrive as empty strings; a column that is nullable wants null, not ''.
create or replace function public.import_text(r jsonb, k text) returns text
language sql immutable as $$ select nullif(btrim(coalesce(r ->> k, '')), '') $$;

create or replace function public.import_code(r jsonb, k text) returns text
language sql immutable as $$ select lower(nullif(btrim(coalesce(r ->> k, '')), '')) $$;

create or replace function public.import_num(r jsonb, k text, fallback numeric default null) returns numeric
language sql immutable as $$
  -- a spreadsheet writes "1,200.50" and "GH¢ 400"; keep the digits and the decimal point
  select coalesce(nullif(regexp_replace(coalesce(r ->> k, ''), '[^0-9.\-]', '', 'g'), '')::numeric, fallback)
$$;

create or replace function public.import_bool(r jsonb, k text, fallback boolean) returns boolean
language sql immutable as $$
  select case
    when nullif(btrim(coalesce(r ->> k, '')), '') is null then fallback
    when lower(btrim(r ->> k)) in ('no', 'false', '0', 'n') then false
    else true
  end
$$;

create or replace function public.import_date(r jsonb, k text) returns date
language sql immutable as $$
  select case when nullif(btrim(coalesce(r ->> k, '')), '') is null then null
              else btrim(r ->> k)::date end
$$;


/* Postgres explains a failure to a developer: "duplicate key value violates unique constraint
   trucks_registration_no_key". The person importing a spreadsheet needs to know which cell to
   fix, so the usual failures are turned into a sentence naming the column. Anything unexpected
   falls through with its original text rather than being swallowed. */
create or replace function public.import_message(p_state text, p_message text, p_constraint text, p_table text)
returns text
language plpgsql immutable as $$
declare v_col text;
begin
  -- trucks_registration_no_key -> registration no ; employees_driver_licence_chk -> driver licence
  v_col := replace(replace(replace(coalesce(p_constraint, ''), p_table || '_', ''), '_key', ''), '_chk', '');
  v_col := replace(replace(v_col, '_check', ''), '_', ' ');

  /* A few named constraints carry a rule no column name can express; those get the rule. */
  if p_constraint = 'employees_driver_licence_chk' then
    return 'A driver needs a licence no and a licence expiry; one of them is missing';
  elsif p_constraint = 'services_truck_type_chk' then
    return 'A service that requires a truck must also say which required truck type';
  elsif p_constraint like 'trucks_%road%' then
    return 'An off-road truck needs an off road reason and an expected return date';
  end if;

  return case p_state
    when '23505' then 'A record with this ' || coalesce(nullif(v_col, ''), 'value') || ' already exists'
    when '23502' then initcap(replace(coalesce(nullif(regexp_replace(p_message, '.*column "([^"]+)".*', '\1'), p_message), 'a required value'), '_', ' '))
                      || ' is required and the cell is empty'
    when '23514' then 'The ' || coalesce(nullif(v_col, ''), 'value')
                      || ' is not one of the values this column accepts'
    when '23503' then 'The ' || coalesce(nullif(v_col, ''), 'value') || ' refers to something that does not exist'
    when '22P02' then 'A number or date in this row could not be read: ' || p_message
    else p_message
  end;
end $$;

grant execute on function public.import_message(text, text, text, text) to authenticated;

-- ---------------------------------------------------------------------------------- trucks
create or replace function public.import_trucks(p_rows jsonb) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare r jsonb; v_out jsonb := '[]'::jsonb; v_id uuid; i int := 0; v_state text; v_con text; v_driver uuid;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    i := i + 1;
    begin
      /* A driver may be named rather than given as an id, which is what a spreadsheet from the
         yard will have. An unknown name is left unassigned rather than failing the row. */
      v_driver := null;
      if public.import_text(r, 'assigned_driver') is not null then
        select e.id into v_driver from public.employees e
        where lower(e.full_name) = lower(public.import_text(r, 'assigned_driver'))
          and e.archived_at is null
        limit 1;
      end if;

      insert into public.trucks (registration_no, fleet_code, truck_type, make, model, year,
        capacity_litres, capacity_cabins, chassis_no, fuel_type, odometer_km, assigned_driver_id)
      values (
        upper(public.import_text(r, 'registration_no')),
        upper(public.import_text(r, 'fleet_code')),
        coalesce(replace(public.import_code(r, 'truck_type'), ' ', '_'), 'other'),
        public.import_text(r, 'make'), public.import_text(r, 'model'),
        public.import_num(r, 'year')::int,
        public.import_num(r, 'capacity_litres'), public.import_num(r, 'capacity_cabins')::int,
        public.import_text(r, 'chassis_no'),
        coalesce(public.import_code(r, 'fuel_type'), 'diesel'),
        coalesce(public.import_num(r, 'odometer_km'), 0),
        v_driver)
      returning id into v_id;
      v_out := v_out || jsonb_build_object('row', i, 'ok', true, 'id', v_id);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_con = constraint_name;
      v_out := v_out || jsonb_build_object('row', i, 'ok', false,
        'error', public.import_message(v_state, sqlerrm, v_con, 'trucks'));
    end;
  end loop;
  return v_out;
end $$;

-- ------------------------------------------------------------------- employees: crew and drivers
create or replace function public.import_employees(p_rows jsonb) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare r jsonb; v_out jsonb := '[]'::jsonb; v_id uuid; i int := 0; v_state text; v_con text;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    i := i + 1;
    begin
      insert into public.employees (employee_code, full_name, role_type, phone, ghana_card_no,
        daily_rate, status, licence_no, licence_class, licence_expiry, hired_on, notes)
      values (
        upper(public.import_text(r, 'employee_code')),
        public.import_text(r, 'full_name'),
        coalesce(public.import_code(r, 'role_type'), 'cleaner'),
        public.normalize_phone(public.import_text(r, 'phone')),
        upper(public.import_text(r, 'ghana_card_no')),
        coalesce(public.import_num(r, 'daily_rate'), 0),
        coalesce(public.import_code(r, 'status'), 'active'),
        public.import_text(r, 'licence_no'),
        upper(public.import_text(r, 'licence_class')),
        public.import_date(r, 'licence_expiry'),
        public.import_date(r, 'hired_on'),
        public.import_text(r, 'notes'))
      returning id into v_id;
      v_out := v_out || jsonb_build_object('row', i, 'ok', true, 'id', v_id);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_con = constraint_name;
      v_out := v_out || jsonb_build_object('row', i, 'ok', false,
        'error', public.import_message(v_state, sqlerrm, v_con, 'employees'));
    end;
  end loop;
  return v_out;
end $$;

-- -------------------------------------------------------------------------------- services
create or replace function public.import_services(p_rows jsonb) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare r jsonb; v_out jsonb := '[]'::jsonb; v_id uuid; i int := 0; v_state text; v_con text;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    i := i + 1;
    begin
      insert into public.services (code, name, description, unit_of_measure, default_price,
        taxable, requires_truck, required_truck_type, active)
      values (
        upper(public.import_text(r, 'code')),
        public.import_text(r, 'name'),
        public.import_text(r, 'description'),
        coalesce(replace(public.import_code(r, 'unit_of_measure'), ' ', '_'), 'per_visit'),
        coalesce(public.import_num(r, 'default_price'), 0),
        public.import_bool(r, 'taxable', true),
        public.import_bool(r, 'requires_truck', false),
        replace(public.import_code(r, 'required_truck_type'), ' ', '_'),
        public.import_bool(r, 'active', true))
      returning id into v_id;
      v_out := v_out || jsonb_build_object('row', i, 'ok', true, 'id', v_id);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_con = constraint_name;
      v_out := v_out || jsonb_build_object('row', i, 'ok', false,
        'error', public.import_message(v_state, sqlerrm, v_con, 'services'));
    end;
  end loop;
  return v_out;
end $$;

-- ------------------------------------------------------------------------------ cost items
create or replace function public.import_cost_items(p_rows jsonb) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare r jsonb; v_out jsonb := '[]'::jsonb; v_id uuid; i int := 0; v_state text; v_con text;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    i := i + 1;
    begin
      insert into public.cost_items (code, name, category, unit_of_measure, unit_cost, rate_basis,
        cost_per_trip, cost_per_km, cost_per_day, truck_type, preferred_supplier,
        track_stock, reorder_level, active)
      values (
        upper(public.import_text(r, 'code')),
        public.import_text(r, 'name'),
        coalesce(public.import_code(r, 'category'), 'consumable'),
        coalesce(public.import_text(r, 'unit_of_measure'), 'each'),
        coalesce(public.import_num(r, 'unit_cost'), 0),
        coalesce(public.import_code(r, 'rate_basis'), 'day'),
        coalesce(public.import_num(r, 'cost_per_trip'), 0),
        coalesce(public.import_num(r, 'cost_per_km'), 0),
        coalesce(public.import_num(r, 'cost_per_day'), 0),
        replace(public.import_code(r, 'truck_type'), ' ', '_'),
        public.import_text(r, 'preferred_supplier'),
        public.import_bool(r, 'track_stock', false),
        coalesce(public.import_num(r, 'reorder_level'), 0),
        public.import_bool(r, 'active', true))
      returning id into v_id;
      v_out := v_out || jsonb_build_object('row', i, 'ok', true, 'id', v_id);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_con = constraint_name;
      v_out := v_out || jsonb_build_object('row', i, 'ok', false,
        'error', public.import_message(v_state, sqlerrm, v_con, 'cost_items'));
    end;
  end loop;
  return v_out;
end $$;

-- ------------------------------------------------------------------------------- suppliers
create or replace function public.import_suppliers(p_rows jsonb) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare r jsonb; v_out jsonb := '[]'::jsonb; v_id uuid; i int := 0; v_state text; v_con text;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    i := i + 1;
    begin
      insert into public.suppliers (supplier_code, name, phone, email, tin, address,
        payment_terms_days, notes)
      values (
        upper(public.import_text(r, 'supplier_code')),
        public.import_text(r, 'name'),
        public.normalize_phone(public.import_text(r, 'phone')),
        lower(public.import_text(r, 'email')),
        public.import_text(r, 'tin'),
        public.import_text(r, 'address'),
        coalesce(public.import_num(r, 'payment_terms_days')::int, 30),
        public.import_text(r, 'notes'))
      returning id into v_id;
      v_out := v_out || jsonb_build_object('row', i, 'ok', true, 'id', v_id);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_con = constraint_name;
      v_out := v_out || jsonb_build_object('row', i, 'ok', false,
        'error', public.import_message(v_state, sqlerrm, v_con, 'suppliers'));
    end;
  end loop;
  return v_out;
end $$;

grant execute on function public.import_trucks(jsonb) to authenticated;
grant execute on function public.import_employees(jsonb) to authenticated;
grant execute on function public.import_services(jsonb) to authenticated;
grant execute on function public.import_cost_items(jsonb) to authenticated;
grant execute on function public.import_suppliers(jsonb) to authenticated;
grant execute on function public.import_text(jsonb, text) to authenticated;
grant execute on function public.import_code(jsonb, text) to authenticated;
grant execute on function public.import_num(jsonb, text, numeric) to authenticated;
grant execute on function public.import_bool(jsonb, text, boolean) to authenticated;
grant execute on function public.import_date(jsonb, text) to authenticated;
