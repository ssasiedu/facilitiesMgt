-- supabase/tests/acceptance.sql
-- Database acceptance tests (README section 8). Run on a fresh project AFTER migrations + seed.sql:
--   psql "$DATABASE_URL" -f supabase/tests/acceptance.sql      (or paste into the SQL editor)
-- Everything runs inside one transaction and is ROLLED BACK at the end, so no data is left behind.
-- Each check raises an error on failure and prints "PASS ..." notices on success.

begin;

-- ---------- helpers: act as a signed-in user (simulates the JWT PostgREST would set) ----------
create or replace function pg_temp.login(p_email text) returns void language plpgsql as $$
declare v_uid uuid;
begin
  execute 'reset role';
  select id into v_uid from auth.users where email = p_email;
  perform set_config('request.jwt.claim.sub', v_uid::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
  execute 'set local role authenticated';
end $$;
create or replace function pg_temp.logout() returns void language plpgsql as $$
begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claims', '', true);
end $$;
grant execute on function pg_temp.login(text), pg_temp.logout() to authenticated;
create table pg_temp.t (k text primary key, v uuid);
grant all on pg_temp.t to authenticated;

-- ---------- setup (as the database owner) ----------
do $$
declare r record; v_pid uuid; v_uid uuid;
begin
  for r in select * from (values
    ('t.manager1@test.local', 'Test Manager One', '0244000001', array['manager']),
    ('t.manager2@test.local', 'Test Manager Two', '0244000002', array['manager']),
    ('t.ops1@test.local', 'Test Ops Officer', '0244000003', array['ops_officer']),
    ('t.acc1@test.local', 'Test Accountant', '0244000004', array['accountant']),
    ('t.zonal1@test.local', 'Test Zonal One', '0244000005', array['zonal_officer']),
    ('t.zonal2@test.local', 'Test Zonal Two', '0244000006', array['zonal_officer']),
    ('t.driver1@test.local', 'Test Driver One', '0244000007', array['driver']),
    ('t.fleet1@test.local', 'Test Fleet Manager', '0244000008', array['fleet_manager']),
    ('t.sales1@test.local', 'Test Sales Exec', '0244000009', array['sales_exec']),
    ('t.store1@test.local', 'Test Store Keeper', '0244000010', array['store_keeper'])) as x(email, name, phone, roles) loop
    insert into auth.users (id, email) values (gen_random_uuid(), r.email) returning id into v_uid;
    select id into v_pid from public.profiles where user_id = v_uid;
    update public.profiles set full_name = r.name, phone = r.phone where id = v_pid;
    insert into public.user_roles (profile_id, role_code) select v_pid, unnest(r.roles);
  end loop;
  insert into public.zones (name) values ('Test Zone A') on conflict do nothing;
  insert into public.user_zones (profile_id, zone_id) select p.id, z.id from public.profiles p, public.zones z where p.email like 't.zonal%' and z.name = 'Test Zone A';
  insert into public.customers (customer_type, first_name, last_name, phone, email, payment_terms_days, zone_id)
    values ('individual', 'Ama', 'Tester', '0244123456', 'ama@test.local', 14, (select id from public.zones where name = 'Test Zone A')) returning id into v_pid;
  insert into pg_temp.t values ('cust', v_pid);
  insert into public.customers (customer_type, first_name, last_name, phone) values ('individual', 'Yaw', 'Other', '0207000111') returning id into v_pid;
  insert into pg_temp.t values ('cust2', v_pid);
  insert into public.customers (customer_type, company_name, company_phone, company_email, payment_terms_days) values ('company', 'Company A Ltd', '0302000001', 'ap@companya.test', 30) returning id into v_pid;
  insert into pg_temp.t values ('companyA', v_pid);
  insert into public.customer_contacts (customer_id, name, phone, email, receives_invoices, is_primary) values (v_pid, 'Kofi Billing', '0244999888', 'billing@companya.test', true, true);
  insert into public.customers (customer_type, company_name, company_phone, payment_terms_days) values ('company', 'Company B Ltd', '0302000002', 30) returning id into v_pid;
  insert into pg_temp.t values ('companyB', v_pid);
  insert into public.employees (full_name, role_type, phone, licence_no, licence_class, licence_expiry, daily_rate, profile_id)
    values ('Test Driver One', 'driver', '0244000007', 'DL-1', 'C', current_date + 365, 180, (select id from public.profiles where email = 't.driver1@test.local')) returning id into v_pid;
  insert into pg_temp.t values ('driver1', v_pid);
  insert into public.trucks (registration_no, fleet_code, truck_type, capacity_litres, assigned_driver_id) values ('TEST-1001-26', 'TST-CES-1', 'cesspit_emptier', 10000, v_pid) returning id into v_pid;
  insert into pg_temp.t values ('truck1', v_pid);
  insert into public.trucks (registration_no, fleet_code, truck_type, capacity_litres) values ('TEST-1002-26', 'TST-CES-2', 'cesspit_emptier', 10000) returning id into v_pid;
  insert into pg_temp.t values ('truck2', v_pid);
  insert into public.trucks (registration_no, fleet_code, truck_type, capacity_litres) values ('TEST-1003-26', 'TST-WAT-1', 'water_tanker', 9000) returning id into v_pid;
  insert into pg_temp.t values ('truck3', v_pid);
  raise notice 'PASS setup';
end $$;

-- ---------- 4. Job order flow with a GH₵ 1,000 job ----------
select pg_temp.login('t.ops1@test.local');
do $$
declare v_job uuid; v_res jsonb;
begin
  insert into public.job_orders (customer_id, execution_date, site_address, channel, officer_id)
  values ((select v from pg_temp.t where k = 'cust'), current_date, 'Test site, East Legon', 'call_in', public.current_profile_id()) returning id into v_job;
  insert into public.job_order_lines (job_order_id, service_id, quantity, unit_price) values (v_job, (select id from public.services where code = 'CES'), 1, 1000);
  insert into public.job_order_assignments (job_order_id, kind, truck_id) values (v_job, 'truck', (select v from pg_temp.t where k = 'truck1'));
  assert (select agreed_amount from public.job_orders where id = v_job) = 1000, 'agreed amount should be 1000';
  assert (select count(*) from public.job_order_assignments where job_order_id = v_job and kind = 'driver') = 1, 'driver should be filled from the truck';
  v_res := public.submit_job_order(v_job);
  assert (select status from public.job_orders where id = v_job) = 'pending_approval', 'job should be pending approval';
  insert into pg_temp.t values ('job1', v_job);
  -- console bypass attempt: status cannot be changed directly
  begin
    update public.job_orders set status = 'approved' where id = v_job;
    raise exception 'direct status change should fail';
  exception when others then
    if sqlerrm = 'direct status change should fail' then raise; end if;
  end;
  begin
    perform public.approve_job_order(v_job);
    raise exception 'ops officer must not approve';
  exception when insufficient_privilege then null; end;
  raise notice 'PASS submit + guards (ops cannot approve, cannot change status directly)';
end $$;

select pg_temp.login('t.manager1@test.local');
do $$
declare v_job uuid := (select v from pg_temp.t where k = 'job1'); v_inv uuid; v_own uuid;
begin
  perform public.approve_job_order(v_job);
  select invoice_id into v_inv from public.job_orders where id = v_job;
  assert (select status from public.invoices where id = v_inv) = 'issued', 'invoice should be Issued – not yet due';
  assert (select total from public.invoices where id = v_inv) = 1000, 'invoice total 1000';
  assert exists (select 1 from public.journal_entries e where e.source_id = v_inv and e.event_code = 'job_approved'
    and exists (select 1 from public.journal_lines l join public.accounts a on a.id = l.account_id where l.entry_id = e.id and a.code = '1100' and l.debit = 1000)
    and exists (select 1 from public.journal_lines l join public.accounts a on a.id = l.account_id where l.entry_id = e.id and a.code = '2100' and l.credit = 1000)),
    'journal Dr AR 1000 / Cr Deferred Revenue 1000';
  assert (select count(*) from public.notifications where related_id = v_job and event_code like 'job_approved%' and channel = 'sms') = 3, '3 SMS queued (customer, driver, officer)';
  insert into pg_temp.t values ('inv1', v_inv);
  -- segregation of duties: manager cannot approve a job they raised
  insert into public.job_orders (customer_id, execution_date) values ((select v from pg_temp.t where k = 'cust2'), current_date + 30) returning id into v_own;
  insert into public.job_order_lines (job_order_id, service_id, quantity, unit_price) values (v_own, (select id from public.services where code = 'JAN'), 1, 300);
  perform public.submit_job_order(v_own);
  begin
    perform public.approve_job_order(v_own);
    raise exception 'raiser must not approve';
  exception when insufficient_privilege then null; end;
  raise notice 'PASS approve: invoice issued, Dr AR/Cr Deferred 1000, 3 SMS queued; raiser cannot approve own job';
end $$;

-- start is disabled before the execution date
select pg_temp.login('t.ops1@test.local');
do $$
declare v_job uuid;
begin
  insert into public.job_orders (customer_id, execution_date) values ((select v from pg_temp.t where k = 'cust2'), current_date + 2) returning id into v_job;
  insert into public.job_order_lines (job_order_id, service_id, quantity, unit_price) values (v_job, (select id from public.services where code = 'CES'), 1, 500);
  insert into public.job_order_assignments (job_order_id, kind, truck_id) values (v_job, 'truck', (select v from pg_temp.t where k = 'truck2'));
  perform public.submit_job_order(v_job);
  insert into pg_temp.t values ('job_future', v_job);
end $$;
select pg_temp.login('t.manager1@test.local');
select public.approve_job_order((select v from pg_temp.t where k = 'job_future'));
select pg_temp.login('t.ops1@test.local');
do $$
begin
  begin
    perform public.start_job_order((select v from pg_temp.t where k = 'job_future'));
    raise exception 'start before execution date must fail';
  exception when others then
    if sqlerrm like 'start before%' then raise; end if;
    assert sqlerrm like 'This job can only be started from%', sqlerrm;
  end;
  raise notice 'PASS Start disabled before the execution date';
end $$;

-- on the execution date: service-today SMS, then start and complete
select pg_temp.logout();
select public.job_service_today();
do $$
declare v_job uuid := (select v from pg_temp.t where k = 'job1');
begin
  assert (select count(*) from public.notifications where related_id = v_job and event_code like 'service_today%' and channel = 'sms') = 2, 'service today SMS to customer and driver';
  raise notice 'PASS service-today SMS queued';
end $$;

select pg_temp.login('t.ops1@test.local');
do $$
declare v_job uuid := (select v from pg_temp.t where k = 'job1'); v_inv uuid := (select v from pg_temp.t where k = 'inv1');
begin
  perform public.start_job_order(v_job, 5.6037, -0.1870);
  assert (select status from public.trucks where id = (select v from pg_temp.t where k = 'truck1')) = 'on_job', 'truck should be On Job';
  perform public.complete_job_order(v_job, 'Ama Tester', null, 'All good',
    jsonb_build_array(jsonb_build_object('category', 'labour', 'description', 'Loader', 'quantity', 2, 'unit_cost', 100),
                      jsonb_build_object('category', 'fuel', 'description', 'Diesel', 'quantity', 20, 'unit_cost', 15.5)));
  perform pg_temp.logout();  -- the Ops Officer cannot read journals; check the results as the owner
  assert (select status from public.job_orders where id = v_job) = 'completed', 'job completed';
  assert (select due_date from public.invoices where id = v_inv) = current_date + 14, 'due date = completion + payment terms';
  assert (select status from public.invoices where id = v_inv) = 'due', 'invoice now Due';
  assert exists (select 1 from public.journal_entries e where e.source_id = v_job and e.event_code = 'job_completed'
    and exists (select 1 from public.journal_lines l join public.accounts a on a.id = l.account_id where l.entry_id = e.id and a.code = '2100' and l.debit = 1000)
    and exists (select 1 from public.journal_lines l join public.accounts a on a.id = l.account_id where l.entry_id = e.id and a.code = '4050' and l.credit = 1000)),
    'journal Dr Deferred 1000 / Cr Service (cesspit) revenue 1000';
  assert exists (select 1 from public.notifications where related_id = v_job and event_code = 'job_completed' and channel = 'sms' and body like '%is now due%'), 'completion SMS queued';
  assert (select status from public.trucks where id = (select v from pg_temp.t where k = 'truck1')) = 'on_road', 'truck back On-Road';
  raise notice 'PASS complete: revenue recognised, due date set, completion SMS queued';
end $$;

select pg_temp.login('t.acc1@test.local');
do $$
declare v_res jsonb; v_inv uuid := (select v from pg_temp.t where k = 'inv1'); v_cust uuid := (select v from pg_temp.t where k = 'cust'); r record; v_dr numeric; v_cr numeric;
begin
  v_res := public.record_payment(v_cust, 600, 'mtn_momo', current_date, 'MOMO-TX-1', null, null);
  assert v_res ->> 'receipt_no' like 'RCP-%', 'receipt created';
  assert exists (select 1 from public.notifications where related_id = (v_res->>'receipt_id')::uuid and channel = 'sms' and body like '%/p/survey/%'), 'SMS with survey link';
  assert exists (select 1 from public.notifications where related_id = (v_res->>'receipt_id')::uuid and channel = 'email' and body like '%/p/survey/%'), 'email with survey link';
  assert (select status from public.invoices where id = v_inv) = 'partially_paid', 'invoice partially paid';
  assert (select balance from public.invoices where id = v_inv) = 400, 'balance 400';
  select sum(debit) filter (where doc_type = 'invoice'), sum(credit) filter (where doc_type = 'payment') into v_dr, v_cr from public.rpt_customer_statement(v_cust, current_date - 30, current_date);
  assert v_dr = 1000 and v_cr = 600, 'statement debit 1000 credit 600';
  assert (select balance from public.rpt_customer_statement(v_cust, current_date - 30, current_date) order by txn_date desc, balance limit 1) = 400, 'statement balance 400';
  assert (select sum(debit) = sum(credit) from public.rpt_trial_balance(current_date)), 'trial balance balances';
  insert into pg_temp.t values ('pay1_invitation', (v_res->>'survey_invitation_id')::uuid);
  -- second payment
  v_res := public.record_payment(v_cust, 400, 'cash', current_date, null, null, jsonb_build_array(jsonb_build_object('invoice_id', v_inv, 'amount', 400)));
  assert (select status from public.invoices where id = v_inv) = 'paid', 'invoice paid';
  assert (select status from public.job_orders where id = (select v from pg_temp.t where k = 'job1')) = 'closed', 'job closed';
  -- posted payment cannot be edited
  update public.payments set amount = 1 where id = (v_res->>'payment_id')::uuid;   -- RLS: no update policy, nothing changes
  assert (select amount from public.payments where id = (v_res->>'payment_id')::uuid) = 400, 'posted payment must not change';
  raise notice 'PASS payments: receipt, survey link, partial 400, statement, trial balance, paid -> job closed';
end $$;

-- ---------- 3. Truck rules ----------
select pg_temp.logout();
do $$
begin
  begin
    insert into public.truck_bookings (truck_id, job_order_id, period)
    values ((select v from pg_temp.t where k = 'truck2'), (select v from pg_temp.t where k = 'job_future'),
            public.span_of(current_date + 1, current_date + 3, null, null));
    raise exception 'overlap must fail';
  exception when exclusion_violation then null; end;
  raise notice 'PASS overlapping truck booking refused by the database';
end $$;

-- ---------- 3b. The same truck, twice in one day, at different times ----------
do $$
declare v_truck uuid; v_job uuid; v_day date := current_date + 45; n int;
begin
  select v into v_truck from pg_temp.t where k = 'truck1';
  select v into v_job from pg_temp.t where k = 'job_future';

  insert into public.truck_bookings (truck_id, job_order_id, period)
  values (v_truck, v_job, public.span_of(v_day, v_day, time '11:00', time '14:00'));

  -- the afternoon is still free, which is the whole point
  insert into public.truck_bookings (truck_id, job_order_id, period)
  values (v_truck, v_job, public.span_of(v_day, v_day, time '15:00', time '16:00'));

  -- and so is the hour between them, because the range is half open
  insert into public.truck_bookings (truck_id, job_order_id, period)
  values (v_truck, v_job, public.span_of(v_day, v_day, time '14:00', time '15:00'));

  begin
    insert into public.truck_bookings (truck_id, job_order_id, period)
    values (v_truck, v_job, public.span_of(v_day, v_day, time '13:00', time '13:30'));
    raise exception 'a genuine overlap must still fail';
  exception when exclusion_violation then null; end;

  begin
    insert into public.truck_bookings (truck_id, job_order_id, period)
    values (v_truck, v_job, public.span_of(v_day, v_day, null, null));
    raise exception 'a whole-day booking over existing jobs must fail';
  exception when exclusion_violation then null; end;

  select count(*) into n from public.get_truck_availability(v_day, v_day, null, null, time '16:00', time '17:30')
  where truck_id = v_truck and available;
  assert n = 1, 'the picker must offer the truck in the free slot after 16:00';

  select count(*) into n from public.get_truck_availability(v_day, v_day, null, null, time '12:00', time '13:00')
  where truck_id = v_truck and available;
  assert n = 0, 'the picker must not offer the truck during a booked slot';

  select count(*) into n from public.get_truck_availability(v_day, v_day, null, null)
  where truck_id = v_truck and available;
  assert n = 0, 'with no times the whole day is wanted, and the day is taken';

  delete from public.truck_bookings where truck_id = v_truck and lower(period)::date = v_day;
  raise notice 'PASS one truck takes several jobs a day; real overlaps still refused';
end $$;

select pg_temp.login('t.fleet1@test.local');
do $$
declare v_res jsonb;
begin
  v_res := public.set_truck_status((select v from pg_temp.t where k = 'truck2'), 'off_road', 'breakdown', current_date + 10, 'Gearbox failure');
  assert (v_res->>'flagged')::int = 1, 'one future job flagged';
  assert (select needs_reassignment from public.job_orders where id = (select v from pg_temp.t where k = 'job_future')), 'future job flagged';
  raise notice 'PASS Off-Road flags future jobs';
end $$;
select pg_temp.logout();
do $$
begin
  assert exists (select 1 from public.in_app_notifications n join public.profiles p on p.id = n.profile_id where p.email = 't.ops1@test.local' and n.title like 'Reassign truck%'), 'officer notified in-app';
  assert exists (select 1 from public.notifications where event_code = 'truck_off_road' and related_id = (select v from pg_temp.t where k = 'job_future')), 'officer SMS queued';
  assert not (select available from public.get_truck_availability(current_date, current_date + 5, 'cesspit_emptier') where truck_id = (select v from pg_temp.t where k = 'truck2')), 'Off-Road truck not available in picker';
  raise notice 'PASS officer notified; Off-Road truck disabled in picker';
end $$;
select pg_temp.login('t.ops1@test.local');
do $$
declare v_job uuid;
begin
  insert into public.job_orders (customer_id, execution_date) values ((select v from pg_temp.t where k = 'cust2'), current_date + 4) returning id into v_job;
  insert into public.job_order_lines (job_order_id, service_id, quantity, unit_price) values (v_job, (select id from public.services where code = 'CES'), 1, 900);
  insert into public.job_order_assignments (job_order_id, kind, truck_id) values (v_job, 'truck', (select v from pg_temp.t where k = 'truck2'));
  begin
    perform public.submit_job_order(v_job);
    raise exception 'off-road truck submit must fail';
  exception when others then
    if sqlerrm = 'off-road truck submit must fail' then raise; end if;
    assert sqlerrm like '%Off-Road%', sqlerrm;
  end;
  -- wrong truck type
  delete from public.job_order_assignments where job_order_id = v_job;
  insert into public.job_order_assignments (job_order_id, kind, truck_id) values (v_job, 'truck', (select v from pg_temp.t where k = 'truck3'));
  begin
    perform public.submit_job_order(v_job);
    raise exception 'wrong truck type must fail';
  exception when others then
    if sqlerrm = 'wrong truck type must fail' then raise; end if;
    assert sqlerrm like '%needs cesspit emptier%', sqlerrm;
  end;
  raise notice 'PASS Off-Road truck and wrong truck type cannot be used';
end $$;

-- ---------- 2. Roles ----------
select pg_temp.logout();
insert into public.tasks (officer_id, task_type_id, title, planned_date)
select p.id, (select id from public.task_types where code = 'mmda_visit'), 'Visit for ' || p.full_name, current_date from public.profiles p where p.email in ('t.zonal1@test.local', 't.zonal2@test.local');
select pg_temp.login('t.zonal1@test.local');
do $$
begin
  assert (select count(*) from public.invoices) = 0, 'zonal officer must not read invoices';
  assert (select count(*) from public.payments) = 0, 'zonal officer must not read payments';
  assert (select count(*) from public.journal_entries) = 0, 'zonal officer must not read journals';
  assert (select count(*) from public.tasks) = 1, 'zonal officer sees only own tasks';
  assert not exists (select 1 from public.tasks t join public.profiles p on p.id = t.officer_id where p.email = 't.zonal2@test.local'), 'cannot read other officer tasks';
  update public.tasks set title = 'hacked' where officer_id <> public.current_profile_id();
  assert not exists (select 1 from public.tasks where title = 'hacked'), 'cannot update other officer tasks';
  begin
    perform public.rpt_trial_balance(current_date);
    raise exception 'zonal must not run finance reports';
  exception when insufficient_privilege then null; end;
  raise notice 'PASS Zonal officer: no finance access, only own tasks';
end $$;
select pg_temp.login('t.driver1@test.local');
do $$
begin
  assert (select count(*) from public.job_orders) = (select count(*) from public.job_orders j where public.is_assigned_to_job(j.id)), 'driver sees only assigned jobs';
  assert (select count(*) from public.job_orders) >= 1, 'driver sees own job';
  assert (select count(*) from public.get_my_jobs(current_date - 1, current_date + 7)) >= 1, 'driver mobile view lists own jobs';
  assert (select count(*) from public.customers) = 0, 'driver cannot read customers';
  raise notice 'PASS Driver sees only own jobs';
end $$;

-- ---------- 5. Recurring contract: Company A pays GH₵ 100 a month for 12 months ----------
select pg_temp.login('t.ops1@test.local');
do $$
declare v_k uuid; v_k2 uuid; v_start date := date_trunc('month', current_date)::date;
begin
  insert into public.contracts (customer_id, contract_type, title, start_date, end_date, billing_frequency, amount_per_period, billing_day, payment_terms_days, taxable, service_id)
  values ((select v from pg_temp.t where k = 'companyA'), 'recurring', 'Office cleaning', v_start, (v_start + interval '12 months' - interval '1 day')::date, 'monthly', 100, 1, 30, true,
          (select id from public.services where code = 'JAN')) returning id into v_k;
  perform public.submit_contract(v_k);
  insert into public.contracts (customer_id, contract_type, title, start_date, end_date, billing_frequency, amount_per_period, billing_day, payment_terms_days, service_id)
  values ((select v from pg_temp.t where k = 'companyB'), 'recurring', 'Office cleaning B', v_start, (v_start + interval '12 months' - interval '1 day')::date, 'monthly', 100, 1, 30,
          (select id from public.services where code = 'JAN')) returning id into v_k2;
  perform public.submit_contract(v_k2);
  insert into pg_temp.t values ('contractA', v_k), ('contractB', v_k2);
end $$;
select pg_temp.login('t.manager1@test.local');
select public.approve_contract((select v from pg_temp.t where k = 'contractA'));
select public.approve_contract((select v from pg_temp.t where k = 'contractB'));
select pg_temp.logout();
do $$
declare n1 int; n2 int; v_k uuid := (select v from pg_temp.t where k = 'contractA');
begin
  n1 := public.generate_recurring_invoices(current_date);
  n2 := public.generate_recurring_invoices(current_date);
  assert (select count(*) from public.invoices where contract_id = v_k) = 1, 'exactly one invoice for contract A';
  assert n2 = 0, 'second run creates nothing';
  assert (select total from public.invoices where contract_id = v_k) = 100, 'invoice 100';
  assert exists (select 1 from public.journal_entries e join public.invoices i on i.id = e.source_id where i.contract_id = v_k and e.event_code = 'contract_invoice'
     and exists (select 1 from public.journal_lines l join public.accounts a on a.id = l.account_id where l.entry_id = e.id and a.code = '4100' and l.credit = 100)), 'Dr AR / Cr Contract revenue 100';
  assert (select count(*) from public.notifications n join public.invoices i on i.id = n.related_id where i.contract_id = v_k and n.event_code = 'recurring_invoice' and n.channel = 'sms') = 1, 'SMS queued';
  assert (select count(*) from public.notifications n join public.invoices i on i.id = n.related_id where i.contract_id = v_k and n.event_code = 'recurring_invoice' and n.channel = 'email') = 1, 'email queued';
  raise notice 'PASS recurring billing idempotent; email and SMS queued';
end $$;
select pg_temp.login('t.ops1@test.local');
insert into public.contract_supplies (contract_id, cost_item_id, quantity) values ((select v from pg_temp.t where k = 'contractA'), (select id from public.cost_items where code = 'CON-DIS'), 0.5);
insert into public.contract_labour (contract_id, role_description, actual_wage_amount) values ((select v from pg_temp.t where k = 'contractA'), 'Cleaners', 30);
insert into public.contract_supplies (contract_id, cost_item_id, quantity) values ((select v from pg_temp.t where k = 'contractB'), (select id from public.cost_items where code = 'CON-DIS'), 1);
do $$
begin
  begin
    insert into public.contract_supplies (contract_id, cost_item_id, quantity, unit_cost) values ((select v from pg_temp.t where k = 'contractA'), (select id from public.cost_items where code = 'CON-DIS'), 1, 1);
    raise exception 'unit cost override must fail for ops';
  exception when insufficient_privilege then null; end;
end $$;
select pg_temp.login('t.manager1@test.local');
do $$
declare r record;
begin
  select * into r from public.v_contract_monthly_profitability where contract_id = (select v from pg_temp.t where k = 'contractA') and month = date_trunc('month', current_date)::date;
  assert r.revenue = 100 and r.direct_cost = 90 and r.gross_profit = 10 and r.margin_pct = 10, format('expected GP 10 / 10%%, got %s / %s', r.gross_profit, r.margin_pct);
  select * into r from public.v_contract_monthly_profitability where contract_id = (select v from pg_temp.t where k = 'contractB') and month = date_trunc('month', current_date)::date;
  assert r.is_loss and r.gross_profit = -20, 'contract B month flagged as a loss';
  assert exists (select 1 from public.in_app_notifications n where n.profile_id = public.current_profile_id() and n.title like 'Loss-making month:%'), 'manager alerted';
  raise notice 'PASS contract profitability: GP 10 at 10%%; GH₵120 supplies -> loss + manager alert';
end $$;

-- ---------- 6. Estimator ----------
select pg_temp.login('t.ops1@test.local');
do $$
declare v_e uuid; e public.estimates; v_job uuid;
begin
  insert into public.estimates (customer_id, service_id, title, site, target_margin_pct, overhead_pct, contingency_pct, proposed_price)
  values ((select v from pg_temp.t where k = 'cust2'), (select id from public.services where code = 'CES'), 'Cesspit emptying', 'Test site', 25, 10, 5, 100) returning id into v_e;
  perform public.apply_estimate_template(v_e, (select default_template_id from public.services where code = 'CES'));
  update public.estimates set target_margin_pct = 25, overhead_pct = 10, contingency_pct = 5, proposed_price = 100 where id = v_e;
  select * into e from public.estimates where id = v_e;
  assert e.total_cost > 100 and e.price_warning = 'below_cost', 'red warning when price below cost';
  assert e.recommended_price = round(e.total_cost / (1 - 0.25), 2), 'recommended = total cost / (1 - margin)';
  assert e.total_cost = e.direct_cost + round(e.direct_cost * 0.10, 2) + round(e.direct_cost * 0.05, 2), 'total cost = direct + overhead + contingency';
  update public.estimates set proposed_price = e.recommended_price where id = v_e;
  assert public.submit_estimate(v_e) = 'approved', 'estimate at target margin approves itself';
  v_job := public.convert_estimate_to_job(v_e, current_date);
  assert (select estimate_id from public.job_orders where id = v_job) = v_e and (select converted_job_id from public.estimates where id = v_e) = v_job, 'link kept both ways';
  insert into pg_temp.t values ('est', v_e), ('estjob', v_job);
  raise notice 'PASS estimator: warning, recommended price, conversion keeps link';
end $$;
select pg_temp.logout();
do $$
declare v_job uuid := (select v from pg_temp.t where k = 'estjob');
begin
  insert into public.job_order_actual_costs (job_order_id, category, description, quantity, unit_cost) values (v_job, 'labour', 'Loaders', 2, 100);
  assert (select sum(actual) from public.v_estimate_vs_actual where estimate_id = (select v from pg_temp.t where k = 'est')) = 200, 'variance view shows actual cost';
  raise notice 'PASS estimate vs actual variance';
end $$;

-- ---------- 7. Survey ----------
select pg_temp.logout();
do $$
declare v_token text; v_res jsonb; v_inv uuid := (select v from pg_temp.t where k = 'pay1_invitation'); q record; v_ans jsonb := '[]'::jsonb;
begin
  select token into v_token from public.survey_invitations where id = v_inv;
  assert (public.get_public_survey(v_token) ->> 'state') = 'open', 'link opens';
  for q in select sq.* from public.survey_questions sq join public.survey_invitations si on si.survey_id = sq.survey_id where si.id = v_inv loop
    v_ans := v_ans || jsonb_build_object('question_id', q.id, 'rating', case q.question_type when 'star' then 2 when 'nps' then 5 end,
      'text_value', case when q.question_type = 'text' then 'Team arrived late' end);
  end loop;
  v_res := public.submit_survey_response(v_token, v_ans);
  assert (v_res->>'low')::boolean, 'low score detected';
  assert exists (select 1 from public.followup_tasks where source_type = 'survey_response' and status = 'open'), 'manager follow-up created';
  begin
    perform public.submit_survey_response(v_token, v_ans);
    raise exception 'second response must fail';
  exception when others then if sqlerrm = 'second response must fail' then raise; end if; end;
  raise notice 'PASS survey: opens without login, one response only, low score -> follow-up';
end $$;

-- ---------- 9b. Every report runs ----------
-- A report that only fails when it is opened is a report nobody tests. Each one is executed here
-- so a planner error such as an ambiguous column cannot reach the Reports page unnoticed.
do $$
declare n bigint;
begin
  select count(*) into n from public.rpt_profit_and_loss(current_date - 365, current_date);
  select count(*) into n from public.rpt_balance_sheet(current_date);
  select count(*) into n from public.rpt_trial_balance(current_date);
  select count(*) into n from public.rpt_general_ledger((select id from public.accounts order by code limit 1), current_date - 365, current_date);
  select count(*) into n from public.rpt_cash_flow(current_date - 365, current_date);
  select count(*) into n from public.rpt_ar_aging(current_date);
  select count(*) into n from public.rpt_ap_aging(current_date);
  select count(*) into n from public.rpt_tax_summary(current_date - 365, current_date);
  select count(*) into n from public.rpt_expenses_by_category(current_date - 365, current_date);
  raise notice 'PASS all nine financial reports execute';
end $$;

-- ---------- 10. Security: every table has RLS ----------
do $$
begin
  assert not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity), 'a table without RLS';
  assert (select sum(debit) = sum(credit) from public.rpt_trial_balance(current_date)), 'trial balance balances at the end';
  raise notice 'PASS every public table has RLS enabled; trial balance balances';
end $$;

-- ---------- 11. Configurable lists, and Open -> Due -> Overdue ----------
do $$
declare v_cust uuid; v_inv_open uuid; v_inv_due uuid; v_inv_late uuid; n int;
begin
  -- one default per list, so a form never has to choose between two
  begin
    insert into public.list_options (category, value, label, numeric_value, is_default)
    values ('payment_terms', 'net_120', '120 days', 120, true);
    assert false, 'a second default payment term was allowed';
  exception when unique_violation then null;
  end;

  -- an option is archived, never deleted, so records already using it still read correctly
  update public.list_options set archived_at = now() where category = 'customer_sector' and value = 'other';
  assert not exists (select 1 from public.list_options
    where category = 'customer_sector' and value = 'other' and archived_at is null), 'archived option still offered';
  update public.list_options set archived_at = null where category = 'customer_sector' and value = 'other';

  select id into v_cust from public.customers limit 1;

  insert into public.invoices (customer_id, issue_date, due_date, status, subtotal, taxable_amount, tax_total, total, balance)
  values (v_cust, current_date, current_date + 10, 'issued', 100, 100, 0, 100, 100) returning id into v_inv_open;
  insert into public.invoices (customer_id, issue_date, due_date, status, subtotal, taxable_amount, tax_total, total, balance)
  values (v_cust, current_date - 7, current_date, 'issued', 100, 100, 0, 100, 100) returning id into v_inv_due;
  insert into public.invoices (customer_id, issue_date, due_date, status, subtotal, taxable_amount, tax_total, total, balance)
  values (v_cust, current_date - 30, current_date - 3, 'issued', 100, 100, 0, 100, 100) returning id into v_inv_late;

  n := public.job_mark_overdue();

  assert (select status from public.invoices where id = v_inv_open) = 'issued', 'an invoice not yet due left Open';
  assert (select status from public.invoices where id = v_inv_due) = 'due', 'an invoice due today reads Due';
  assert (select status from public.invoices where id = v_inv_late) = 'overdue', 'an invoice past its date reads Overdue';

  raise notice 'PASS lists keep one default and archive rather than delete; invoices run Open -> Due -> Overdue';
end $$;

-- ---------- 12. A quotation reads like an invoice: lines, and tax broken down ----------
do $$
declare v_est uuid; v_quote uuid; v_lines int; v_tax numeric; v_net numeric; v_total numeric; v_terms text;
begin
  -- real rates, so the breakdown has something to break down
  update public.tax_rates set active = true, rate = 2.5 where name = 'NHIL';
  update public.tax_rates set active = true, rate = 15  where name = 'VAT';

  select id into v_est from public.estimates where is_recurring and contract_months = 12 limit 1;
  update public.estimates set status = 'approved' where id = v_est;

  perform pg_temp.login('t.manager1@test.local');

  v_quote := public.create_quotation(v_est, 30, null);

  select count(*) into v_lines from public.quotation_lines where quotation_id = v_quote;
  assert v_lines >= 1, 'a quotation was created with no lines';

  -- the lines must add up to the price that was approved, to the pesewa
  select amount, tax_amount, total, payment_terms into v_net, v_tax, v_total
  from public.quotations where id = v_quote;
  assert v_net = (select round(proposed_price, 2) from public.estimates where id = v_est),
    format('quotation lines total %s, estimate approved %s', v_net, (select proposed_price from public.estimates where id = v_est));

  -- each active rate gets its own row, which is what the customer sees broken out
  assert (select count(*) from public.quotation_taxes where quotation_id = v_quote) = 2, 'tax was not broken down per rate';
  assert v_tax = (select coalesce(sum(amount), 0) from public.quotation_taxes where quotation_id = v_quote), 'tax total does not match its rows';
  assert v_total = v_net + v_tax, 'quotation total is not net plus tax';

  select payment_terms into v_terms from public.quotations where id = v_quote;
  assert v_terms = '70% before work begins and 30% after completion', format('payment terms defaulted to %s', v_terms);

  -- editing a line moves the totals and the tax with it
  update public.quotation_lines set unit_price = unit_price + 100 where quotation_id = v_quote and sort_order = 10;
  assert (select total from public.quotations where id = v_quote) > v_total, 'editing a line did not move the total';

  -- an accepted quotation is what the customer agreed to, so its lines stop moving
  update public.quotations set status = 'accepted' where id = v_quote;
  begin
    update public.quotation_lines set unit_price = 1 where quotation_id = v_quote and sort_order = 10;
    assert false, 'an accepted quotation let its lines be changed';
  exception when others then
    assert sqlerrm like '%cannot be changed%', format('wrong refusal: %s', sqlerrm);
  end;

  /* And a declined one. 'declined' is the status the table allows - 'rejected' belongs to
     estimates - so a guard written against the wrong word would silently protect nothing. */
  update public.quotations set status = 'declined' where id = v_quote;
  begin
    update public.quotation_lines set unit_price = 2 where quotation_id = v_quote and sort_order = 10;
    assert false, 'a declined quotation let its lines be changed';
  exception when others then
    assert sqlerrm like '%cannot be changed%', format('wrong refusal for declined: %s', sqlerrm);
  end;

  -- every status the guard names must be one the table actually allows
  assert (select count(*) from unnest(array['accepted','declined','expired']) st
          where pg_get_constraintdef((select oid from pg_constraint where conname = 'quotations_status_check')) like '%' || st || '%') = 3,
    'the guard names a quotation status the table does not allow';

  perform pg_temp.logout();
  raise notice 'PASS quotation carries sellable lines, per-rate tax breakdown and payment terms; accepted ones are frozen';
end $$;

-- ---------- 13. A message and a balance sent from the customer page ----------
do $$
declare v_cust uuid; v_id uuid; v_body text; v_bal numeric; v_phone text;
begin
  perform pg_temp.login('t.manager1@test.local');

  -- a customer who owes something, so the balance wording has figures in it
  select customer_id into v_cust from public.invoices where balance > 0 limit 1;
  select coalesce(sum(balance), 0) into v_bal from public.invoices
  where customer_id = v_cust and status in ('issued','due','partially_paid','overdue');
  assert v_bal > 0, 'no customer with a balance to test against';

  v_id := public.send_customer_message(v_cust, 'sms', '  Your truck arrives tomorrow at 7am.  ');
  select body, recipient_phone into v_body, v_phone from public.notifications where id = v_id;
  assert v_body = 'Your truck arrives tomorrow at 7am.', format('message body was %L', v_body);
  assert v_phone is not null, 'the phone number was not normalised onto the notification';
  assert (select channel from public.notifications where id = v_id) = 'sms', 'wrong channel';
  assert (select customer_id from public.notifications where id = v_id) = v_cust, 'not logged against the customer';

  -- an empty message is refused rather than queued as a blank SMS
  begin
    perform public.send_customer_message(v_cust, 'sms', '   ');
    assert false, 'an empty message was accepted';
  exception when others then
    assert sqlerrm like '%Write the message%', format('wrong refusal: %s', sqlerrm);
  end;

  -- the balance message carries the figure the ledger holds, not one passed in
  v_id := public.send_customer_balance(v_cust, 'sms', 'Kindly settle this week.');
  select body into v_body from public.notifications where id = v_id;
  assert v_body like '%' || public.money_text(v_bal) || '%', format('balance %s missing from %L', v_bal, v_body);
  assert v_body like '%Kindly settle this week.', 'the added note was dropped';
  assert (select event_code from public.notifications where id = v_id) = 'balance_notice', 'wrong event code';

  -- a settled customer is told so rather than being sent a demand for nothing
  select c.id into v_cust from public.customers c
  where coalesce(c.phone, c.company_phone) is not null
    and not exists (select 1 from public.invoices i
      where i.customer_id = c.id and i.status in ('issued','due','partially_paid','overdue') and i.balance > 0)
  limit 1;
  if v_cust is not null then
    v_id := public.send_customer_balance(v_cust, 'sms');
    select body into v_body from public.notifications where id = v_id;
    assert v_body like '%fully settled%', format('settled customer got %L', v_body);
  end if;

  perform pg_temp.logout();
  raise notice 'PASS a drafted message and a balance notice queue against the customer with the ledger''s own figure';
end $$;

-- ---------- 14. Tax detail names the customer and the invoice; revenue stands alone ----------
do $$
declare v_cust uuid; v_inv uuid; n int; v_tax numeric; v_detail numeric; v_name text; v_no text;
begin
  update public.tax_rates set active = true, rate = 15 where name = 'VAT';
  update public.tax_rates set active = true, rate = 2.5 where name = 'NHIL';

  select id into v_cust from public.customers where tin is not null limit 1;
  if v_cust is null then select id into v_cust from public.customers limit 1; end if;

  -- lines may only be added while the invoice is a draft, so it is issued afterwards
  insert into public.invoices (customer_id, issue_date, due_date, status)
  values (v_cust, current_date, current_date + 30, 'draft') returning id into v_inv;
  insert into public.invoice_lines (invoice_id, description, quantity, unit_price, taxable, sort_order)
  values (v_inv, 'Janitorial services, November', 1, 1000, true, 1);
  update public.invoices set status = 'issued', invoice_no = public.next_doc_no('invoice') where id = v_inv;

  select tax_total into v_tax from public.invoices where id = v_inv;
  assert v_tax > 0, 'the invoice carried no tax to report on';

  perform pg_temp.login('t.manager1@test.local');

  -- every tax row on that invoice appears, carrying the customer and the invoice number
  select count(*), sum(d.tax_amount) into n, v_detail
  from public.rpt_tax_detail(current_date, current_date) d
  where d.doc_no = (select invoice_no from public.invoices where id = v_inv);
  assert n = 2, format('expected a line per active rate, got %s', n);
  assert v_detail = v_tax, format('detail tax %s does not match the invoice %s', v_detail, v_tax);

  select d.customer_name, d.doc_no into v_name, v_no
  from public.rpt_tax_detail(current_date, current_date) d
  where d.doc_no = (select invoice_no from public.invoices where id = v_inv) limit 1;
  assert v_name is not null and v_name <> '', 'the tax detail named no customer';
  assert v_no is not null and v_no <> '', 'the tax detail carried no invoice number';

  -- the detail proves the summary: both come to the same net for the period
  assert (select coalesce(sum(tax_amount), 0) from public.rpt_tax_detail(current_date, current_date)) > 0,
    'tax detail is empty for a period with tax charged';

  -- revenue reads on its own, and the service breakdown apportions the tax it carries
  assert exists (select 1 from public.rpt_revenue(current_date - 365, current_date, 'month')), 'the revenue report is empty';
  assert exists (
    select 1 from public.rpt_revenue_by_service(current_date, current_date) r
    where r.net > 0 and r.gross > r.net), 'revenue by service did not apportion any tax';

  perform pg_temp.logout();
  raise notice 'PASS tax detail carries customer and invoice number and ties to the invoice; revenue reports stand alone';
end $$;

-- ---------- 15. The by-invoice statement carries each invoice's own balance ----------
do $$
declare
  v_cust uuid; v_inv uuid; v_no text; v_pay1 jsonb; v_pay2 jsonb;
  v_after numeric; v_bal numeric; n int;
begin
  select id into v_cust from public.customers limit 1;

  insert into public.invoices (customer_id, issue_date, due_date, status)
  values (v_cust, current_date - 20, current_date + 10, 'draft') returning id into v_inv;
  insert into public.invoice_lines (invoice_id, description, quantity, unit_price, taxable, sort_order)
  values (v_inv, 'Cesspit emptying, three trips', 3, 500, false, 1);
  update public.invoices set status = 'issued', invoice_no = public.next_doc_no('invoice') where id = v_inv;
  select invoice_no, balance into v_no, v_bal from public.invoices where id = v_inv;
  assert v_bal = 1500, format('invoice should owe 1500, owes %s', v_bal);

  -- recording a payment is the accountant's job
  perform pg_temp.login('t.acc1@test.local');

  -- two part payments against the one invoice
  v_pay1 := public.record_payment(v_cust, 400, 'mtn_momo', current_date - 15, 'First part', null,
    jsonb_build_array(jsonb_build_object('invoice_id', v_inv, 'amount', 400)));
  v_pay2 := public.record_payment(v_cust, 350, 'cash', current_date - 10, 'Second part', null,
    jsonb_build_array(jsonb_build_object('invoice_id', v_inv, 'amount', 350)));

  perform pg_temp.logout();
  perform pg_temp.login('t.manager1@test.local');

  -- the running balance must step down 1500 -> 1100 -> 750, never the account total
  select count(*) into n from public.rpt_customer_statement_by_invoice(v_cust, current_date - 30, current_date)
  where invoice_no = v_no;
  assert n = 3, format('expected the invoice and its two payments, got %s rows', n);

  select balance_after into v_after from public.rpt_customer_statement_by_invoice(v_cust, current_date - 30, current_date)
  where invoice_no = v_no and line_no = 1;
  assert v_after = 1100, format('after the first part payment the invoice should owe 1100, shows %s', v_after);

  select balance_after into v_after from public.rpt_customer_statement_by_invoice(v_cust, current_date - 30, current_date)
  where invoice_no = v_no and line_no = 2;
  assert v_after = 750, format('after the second part payment the invoice should owe 750, shows %s', v_after);

  -- the last line must agree with the invoice's own balance, or the statement is lying
  select i.balance into v_bal from public.invoices i where i.id = v_inv;
  assert v_after = v_bal, format('statement says %s left, the invoice says %s', v_after, v_bal);

  -- an invoice raised before the window still shows while anything is owed on it
  assert exists (
    select 1 from public.rpt_customer_statement_by_invoice(v_cust, current_date - 1, current_date)
    where invoice_no = v_no), 'an unpaid older invoice dropped out of the period';

  perform pg_temp.logout();
  raise notice 'PASS the by-invoice statement steps each invoice down its own balance and ties to the invoice';
end $$;

-- ---------- 16. Asking a customer to pay ----------
do $$
declare
  v_cust uuid; v_inv uuid; v_no text; v_bal numeric; v_open jsonb; v_ref text; v_other uuid; n int;
begin
  update public.company_settings set online_payments_enabled = true, payment_provider = 'hubtel',
    payment_request_mode = 'link' where id = 1;

  -- one invoice, chosen deterministically, and the customer taken from it
  select i.id, i.invoice_no, i.balance, i.customer_id into v_inv, v_no, v_bal, v_cust
  from public.invoices i
  where i.balance > 0 and i.invoice_no is not null and i.status not in ('draft','void')
  order by i.invoice_no limit 1;
  assert v_inv is not null, 'no issued invoice with a balance to request against';

  perform pg_temp.login('t.acc1@test.local');

  -- a request against an invoice
  v_open := public.open_payment_request(v_cust, 100, '0244123456', v_inv);
  v_ref := v_open->>'reference';
  assert length(v_ref) <= 32, format('reference %s is longer than Hubtel accepts', v_ref);
  assert v_open->>'phone' = public.normalize_phone('0244123456'),
    format('phone was not normalised the same way the rest of the system does it: %s', v_open->>'phone');
  assert (v_open->>'amount')::numeric = 100, 'amount came back wrong';
  assert v_open->>'invoice_no' = v_no, 'the invoice number did not come back';
  assert (select status from public.payment_sessions where reference = v_ref) = 'pending', 'session not pending';
  assert (select customer_id from public.payment_sessions where reference = v_ref) = v_cust, 'session has no customer';

  -- more than the invoice owes is refused, so a session can never be opened for money not due
  begin
    perform public.open_payment_request(v_cust, v_bal + 1, '0244123456', v_inv);
    assert false, 'a request for more than the invoice owes was accepted';
  exception when others then
    assert sqlerrm like '%only owes%', format('wrong refusal: %s', sqlerrm);
  end;

  -- below the floor is refused: a gateway fee would cost more than the payment collects
  begin
    perform public.open_payment_request(v_cust, 0.50, '0244123456', v_inv);
    assert false, 'a request below the floor was accepted';
  exception when others then
    assert sqlerrm like '%smallest request%', format('wrong refusal: %s', sqlerrm);
  end;

  -- an invoice belonging to someone else cannot be charged to this customer
  select customer_id into v_other from public.invoices where customer_id <> v_cust limit 1;
  if v_other is not null then
    begin
      perform public.open_payment_request(v_other, 10, '0244123456', v_inv);
      assert false, 'an invoice was charged to the wrong customer';
    exception when others then
      assert sqlerrm like '%another customer%', format('wrong refusal: %s', sqlerrm);
    end;
  end if;

  -- on account, for a deposit asked for before the work is invoiced
  v_open := public.open_payment_request(v_cust, 2500, '0204123456', null);
  assert v_open->>'invoice_id' is null, 'an on-account request picked up an invoice';
  assert (select invoice_id from public.payment_sessions where reference = v_open->>'reference') is null,
    'the on-account session was tied to an invoice';

  -- the customer is told what they are paying for, with the amount in the message
  perform public.notify_payment_request(v_ref, 'https://pay.example/abc', 'link');
  select count(*) into n from public.notifications
  where event_code = 'payment_request' and body like '%' || v_no || '%' and body like '%pay.example/abc%';
  assert n = 1, 'the payment request SMS did not name the invoice and the link';

  -- a prompt says a prompt is coming rather than sending a link that does not exist
  perform public.notify_payment_request(v_open->>'reference', null, 'prompt');
  assert exists (select 1 from public.notifications
    where event_code = 'payment_request' and body like '%sent to your phone%'), 'the prompt SMS wording is wrong';

  -- both requests are visible as still waiting
  select count(*) into n from public.pending_payment_requests(v_cust);
  assert n >= 2, format('pending requests should list both, listed %s', n);

  -- one that could not be sent is closed off rather than left pending
  perform public.fail_payment_request(v_ref, 'Hubtel 403: not allow-listed');
  assert (select status from public.payment_sessions where reference = v_ref) = 'failed', 'a failed request stayed pending';

  perform pg_temp.logout();

  -- a driver has no business asking a customer for money
  perform pg_temp.login('t.driver1@test.local');
  begin
    perform public.open_payment_request(v_cust, 10, '0244123456', null);
    assert false, 'a driver was allowed to request a payment';
  exception when others then
    assert sqlerrm like '%permission%' or sqlerrm like '%not allowed%' or sqlerrm like '%role%',
      format('wrong refusal for a driver: %s', sqlerrm);
  end;
  perform pg_temp.logout();

  raise notice 'PASS a payment request checks the amount, the invoice and the role, and works on account too';
end $$;

-- ---------- 17. Importing master data from a spreadsheet ----------
do $$
declare v_res jsonb; v_t uuid; n int;
begin
  perform pg_temp.login('t.fleet1@test.local');

  /* Cells as a spreadsheet actually gives them: padded, capitalised, with thousands separators
     and a space where the column expects an underscore. */
  v_res := public.import_trucks('[
    {"registration_no":"  gt 9911-26 ","truck_type":"Cesspit Emptier","make":"Isuzu","year":"2019",
     "capacity_litres":"12,000","fuel_type":"Diesel","odometer_km":"184,220.5"},
    {"registration_no":"GT 9911-26","truck_type":"pickup"},
    {"truck_type":"pickup"},
    {"registration_no":"GT 9912-26","truck_type":"helicopter"}
  ]'::jsonb);

  assert (v_res->0->>'ok')::boolean, format('a tidy row failed: %s', v_res->0->>'error');
  assert not (v_res->1->>'ok')::boolean and v_res->1->>'error' like '%already exists%',
    format('a duplicate registration was not reported plainly: %s', v_res->1->>'error');
  assert not (v_res->2->>'ok')::boolean and v_res->2->>'error' like '%required%',
    format('a missing registration was not reported plainly: %s', v_res->2->>'error');
  assert not (v_res->3->>'ok')::boolean and v_res->3->>'error' like '%not one of the values%',
    format('a bad truck type was not reported plainly: %s', v_res->3->>'error');

  -- one bad row must not take the good ones with it
  assert (select count(*) from public.trucks where registration_no = 'GT 9911-26') = 1,
    'the valid row did not land, or landed twice';

  select id into v_t from public.trucks where registration_no = 'GT 9911-26';
  assert (select truck_type from public.trucks where id = v_t) = 'cesspit_emptier',
    'a capitalised truck type with a space was not matched to the column''s values';
  assert (select capacity_litres from public.trucks where id = v_t) = 12000,
    'a thousands separator was not read as a number';
  assert (select odometer_km from public.trucks where id = v_t) = 184220.5, 'a decimal was lost';

  -- employees: the rule a spreadsheet cannot see is that a driver needs a licence
  v_res := public.import_employees('[
    {"full_name":"Kwame Mensah","role_type":"Driver","phone":"024 412 3456","daily_rate":"1,200.50",
     "licence_no":"DL-99281","licence_expiry":"2028-04-30","ghana_card_no":"gha-123456789-0"},
    {"full_name":"Yaw Owusu","role_type":"driver"},
    {"role_type":"cleaner"}
  ]'::jsonb);
  assert (v_res->0->>'ok')::boolean, format('a complete driver failed: %s', v_res->0->>'error');
  assert not (v_res->1->>'ok')::boolean and v_res->1->>'error' like '%licence%',
    format('a driver with no licence was not explained: %s', v_res->1->>'error');
  assert not (v_res->2->>'ok')::boolean and v_res->2->>'error' like '%Full Name%',
    format('a missing name was not named: %s', v_res->2->>'error');

  assert (select phone from public.employees where full_name = 'Kwame Mensah') = public.normalize_phone('0244123456'),
    'a spaced phone number was not tidied the way the rest of the system tidies them';
  assert (select daily_rate from public.employees where full_name = 'Kwame Mensah') = 1200.50, 'a rate lost its decimals';
  assert (select ghana_card_no from public.employees where full_name = 'Kwame Mensah') = 'GHA-123456789-0',
    'a Ghana card number was not put into the case the column requires';

  perform pg_temp.logout();
  perform pg_temp.login('t.manager1@test.local');

  -- the remaining three load too, and blanks become defaults rather than empty strings
  v_res := public.import_services('[{"code":"imp-1","name":"Imported service","unit_of_measure":"per visit","default_price":"450","taxable":"no"}]'::jsonb);
  assert (v_res->0->>'ok')::boolean, format('services import failed: %s', v_res->0->>'error');
  assert (select unit_of_measure from public.services where code = 'IMP-1') = 'per_visit', 'a spaced unit was not matched';
  assert (select taxable from public.services where code = 'IMP-1') = false, '"no" was not read as false';

  v_res := public.import_cost_items('[{"code":"ci-1","name":"Imported item","category":"Consumable","unit_cost":"12.75"}]'::jsonb);
  assert (v_res->0->>'ok')::boolean, format('cost item import failed: %s', v_res->0->>'error');
  assert (select rate_basis from public.cost_items where code = 'CI-1') = 'day', 'a blank cell did not fall back to the default';

  perform pg_temp.logout();
  perform pg_temp.login('t.acc1@test.local');

  v_res := public.import_suppliers('[{"name":"Accra Chemicals","phone":"0302991122","email":"SALES@AC.COM","payment_terms_days":"45"}]'::jsonb);
  assert (v_res->0->>'ok')::boolean, format('supplier import failed: %s', v_res->0->>'error');
  assert (select email from public.suppliers where name = 'Accra Chemicals') = 'sales@ac.com', 'an email was not lower-cased';
  assert (select payment_terms_days from public.suppliers where name = 'Accra Chemicals') = 45, 'terms were not read';

  -- an empty file writes nothing rather than erroring
  assert public.import_trucks('[]'::jsonb) = '[]'::jsonb, 'an empty import did not come back empty';

  perform pg_temp.logout();

  -- a driver has no business loading master data; RLS, not the function, must stop them
  perform pg_temp.login('t.driver1@test.local');
  v_res := public.import_suppliers('[{"name":"Should Not Land"}]'::jsonb);
  assert not (v_res->0->>'ok')::boolean, 'a driver was allowed to import suppliers';
  perform pg_temp.logout();

  raise notice 'PASS master data imports tidy spreadsheet cells, report each row on its own and respect permissions';
end $$;

-- ---------- 18. Approvals go to a named manager, and land in their inbox ----------
do $$
declare
  v_m1 uuid; v_m2 uuid; v_est uuid; v_req uuid; n int; v_status text; v_sms text;
begin
  select id into v_m1 from public.profiles where full_name = 'Test Manager One';
  select id into v_m2 from public.profiles where full_name = 'Test Manager Two';

  -- an approver who cannot approve is refused where it can be fixed: in Settings
  begin
    insert into public.approval_routes (doc_type, approver_profile_id)
    values ('estimate', (select id from public.profiles where full_name = 'Test Driver One'));
    assert false, 'a driver was accepted as an approver';
  exception when others then
    assert sqlerrm like '%Manager role%', format('wrong refusal: %s', sqlerrm);
  end;

  insert into public.approval_routes (doc_type, approver_profile_id) values ('estimate', v_m1);

  -- an estimate below cost must go for approval
  perform pg_temp.login('t.sales1@test.local');
  insert into public.estimates (customer_id, service_id, title, visits_per_period, visit_period,
    contract_months, is_recurring, target_margin_pct, tax_pct, proposed_price, status)
  select c.id, s.id, 'Approval routing test', 4, 'month', 6, true, 25, 15, 100, 'draft'
  from public.customers c, public.services s limit 1
  returning id into v_est;
  insert into public.estimate_lines (estimate_id, category, description, quantity, unit_cost)
  values (v_est, 'labour', 'Crew', 10, 500);
  update public.estimates set requires_approval = true where id = v_est;

  perform public.submit_estimate(v_est);
  perform pg_temp.logout();

  -- it was routed to the named manager, not broadcast at the role
  select id, status into v_req, v_status from public.approval_requests
  where doc_type = 'estimate' and doc_id = v_est;
  assert v_req is not null, 'submitting raised no approval request';
  assert v_status = 'pending', format('request status is %s', v_status);
  assert (select approver_profile_id from public.approval_requests where id = v_req) = v_m1,
    'the request was not routed to the configured approver';

  -- and that manager was texted
  select body into v_sms from public.notifications
  where event_code = 'approval_request' and channel = 'sms' and related_id = v_req;
  assert v_sms is not null, 'the approver was not sent an SMS';
  assert v_sms like '%needs your approval%', format('wrong SMS wording: %s', v_sms);
  assert (select recipient_phone from public.notifications where related_id = v_req and channel = 'sms')
         = public.normalize_phone('0244000001'), 'the SMS went to the wrong number';

  -- the wrong manager cannot decide it
  perform pg_temp.login('t.manager2@test.local');
  begin
    perform public.decide_approval(v_req, true, null);
    assert false, 'a manager approved something routed to someone else';
  exception when others then
    assert sqlerrm like '%someone else%', format('wrong refusal: %s', sqlerrm);
  end;
  perform pg_temp.logout();

  perform pg_temp.login('t.manager1@test.local');

  -- it shows in that manager's inbox
  select count(*) into n from public.my_approvals('pending') where id = v_req;
  assert n = 1, 'the request is not in the approver''s inbox';

  -- a rejection without a reason is refused: the requester must know what to change
  begin
    perform public.decide_approval(v_req, false, '   ');
    assert false, 'a rejection with no reason was accepted';
  exception when others then
    assert sqlerrm like '%reason%', format('wrong refusal: %s', sqlerrm);
  end;

  -- approving drives the document's own workflow, not a status set by hand here
  perform public.decide_approval(v_req, true, null);
  assert (select status from public.estimates where id = v_est) = 'approved',
    'the estimate was not approved by its own workflow';
  assert (select status from public.approval_requests where id = v_req) = 'approved', 'the request was not closed';
  assert (select decided_by from public.approval_requests where id = v_req) = v_m1, 'the decider was not recorded';

  -- and it leaves the inbox
  assert (select count(*) from public.my_approvals('pending') where id = v_req) = 0,
    'a decided request is still in the inbox';

  -- deciding twice is refused
  begin
    perform public.decide_approval(v_req, true, null);
    assert false, 'the same request was decided twice';
  exception when others then
    assert sqlerrm like '%already%', format('wrong refusal: %s', sqlerrm);
  end;
  perform pg_temp.logout();

  -- the person who raised it can see where it got to
  perform pg_temp.login('t.sales1@test.local');
  select status into v_status from public.approval_status('estimate', v_est);
  assert v_status = 'approved', format('the requester sees %s', v_status);
  assert (select count(*) from public.my_requests() where id = v_req) = 1, 'it is not in my requests';
  perform pg_temp.logout();

  raise notice 'PASS approvals route to a named manager, text them, enforce who decides, and drive the document''s own workflow';
end $$;

-- ---------- 19. Requisition -> approval -> issue -> short -> buy -> receive -> issue the rest ----------
/* The whole inventory chain in one run, because the parts only mean anything together: a requisition
   that cannot be filled has to lead somewhere, and what it leads to has to come back and fill it. */
do $$
declare
  v_loc uuid; v_det uuid; v_dis uuid; v_trl uuid;
  v_sup1 uuid; v_sup2 uuid;
begin
  /* A store of this test's own, so the numbers below do not depend on whatever the demo data in
     seed.sql happens to have put on the shelves of the main store. */
  insert into public.stock_locations (name, is_default) values ('Test Store Room', false)
  returning id into v_loc;
  select id into v_det from public.cost_items where code = 'CON-DET';
  select id into v_dis from public.cost_items where code = 'CON-DIS';
  select id into v_trl from public.cost_items where code = 'CON-TRL';
  insert into pg_temp.t values ('loc', v_loc), ('det', v_det), ('dis', v_dis), ('trl', v_trl);

  -- put a known quantity on the shelf: 10 detergent, 2 disinfectant, no toilet rolls at all
  insert into public.stock_movements (cost_item_id, location_id, movement_type, quantity, unit_cost, note)
  values (v_det, v_loc, 'receipt', 10, 85, 'test opening stock'),
         (v_dis, v_loc, 'receipt', 2, 120, 'test opening stock');

  insert into public.suppliers (name, phone, payment_terms_days)
  values ('Test Supplier Cheap', '233244000111', 30) returning id into v_sup1;
  insert into public.suppliers (name, phone, payment_terms_days)
  values ('Test Supplier Fast', '233244000222', 15) returning id into v_sup2;
  insert into pg_temp.t values ('sup1', v_sup1), ('sup2', v_sup2);
end $$;

select pg_temp.login('t.ops1@test.local');
do $$
declare
  v_req uuid; v_no text; v_short int; v_pending uuid;
begin
  -- one call, several items: this is what the list view on the request screen sends
  v_req := public.save_requisition(jsonb_build_object(
    'purpose', 'contract',
    'contract_id', (select v from pg_temp.t where k = 'contractA'),
    'stock_location_id', (select v from pg_temp.t where k = 'loc'),
    'needed_by', (current_date + 3)::text,
    'reason', 'Monthly restock for the site',
    'lines', jsonb_build_array(
      jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'det'), 'quantity_requested', '4'),
      jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'dis'), 'quantity_requested', '5'),
      jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'trl'), 'quantity_requested', '6'),
      jsonb_build_object('cost_item_id', '', 'quantity_requested', ''))));
  insert into pg_temp.t values ('req1', v_req);

  assert (select count(*) from public.requisition_lines where requisition_id = v_req) = 3,
    'the blank row was saved as a line';

  -- what the store actually holds, before anybody is asked to approve it
  select count(*) into v_short from public.requisition_availability(v_req) where shortfall > 0;
  assert v_short = 2, format('expected 2 items short, got %s', v_short);
  assert (select quantity_on_hand from public.requisition_availability(v_req)
          where cost_item_id = (select v from pg_temp.t where k = 'det')) = 10,
    'on-hand for detergent is wrong';

  -- a requisition for a contract has to name one
  begin
    perform public.save_requisition(jsonb_build_object('purpose', 'contract',
      'lines', jsonb_build_array(jsonb_build_object(
        'cost_item_id', (select v from pg_temp.t where k = 'det'), 'quantity_requested', '1'))));
    assert false, 'a contract requisition with no contract was accepted';
  exception when others then
    assert sqlerrm like '%item_requisitions_target%' or sqlerrm like '%contract%',
      format('wrong refusal: %s', sqlerrm);
  end;

  v_no := public.submit_requisition(v_req);
  assert v_no like 'REQ-%', format('requisition number looks wrong: %s', v_no);
  assert (select status from public.item_requisitions where id = v_req) = 'pending_approval',
    'submitting did not move it to pending approval';

  select id into v_pending from public.approval_requests
  where doc_type = 'item_requisition' and doc_id = v_req and status = 'pending';
  assert v_pending is not null, 'no approval request was raised for the requisition';
  assert (select summary from public.approval_requests where id = v_pending) like '%not fully in stock%',
    'the approver was not told some of it is short';
  insert into pg_temp.t values ('reqapp1', v_pending);

  -- it cannot be edited while somebody is deciding on it
  begin
    perform public.save_requisition(jsonb_build_object('id', v_req, 'purpose', 'general',
      'lines', jsonb_build_array(jsonb_build_object(
        'cost_item_id', (select v from pg_temp.t where k = 'det'), 'quantity_requested', '99'))));
    assert false, 'a requisition waiting for approval was edited';
  exception when others then
    assert sqlerrm like '%cannot be changed%', format('wrong refusal: %s', sqlerrm);
  end;
end $$;
select pg_temp.logout();

-- the store keeper cannot issue it until it has been approved
select pg_temp.login('t.store1@test.local');
do $$
begin
  begin
    perform public.issue_requisition((select v from pg_temp.t where k = 'req1'),
      jsonb_build_array(jsonb_build_object('line_id',
        (select id from public.requisition_lines
         where requisition_id = (select v from pg_temp.t where k = 'req1')
           and cost_item_id = (select v from pg_temp.t where k = 'det')),
        'quantity', '4')), 'Site supervisor');
    assert false, 'stock went out before the requisition was approved';
  exception when others then
    assert sqlerrm like '%approved%', format('wrong refusal: %s', sqlerrm);
  end;
end $$;
select pg_temp.logout();

select pg_temp.login('t.manager1@test.local');
do $$
declare v_req uuid := (select v from pg_temp.t where k = 'req1'); v_line uuid;
begin
  -- a manager can cut a quantity down instead of rejecting the whole form
  select id into v_line from public.requisition_lines
  where requisition_id = v_req and cost_item_id = (select v from pg_temp.t where k = 'trl');
  begin
    perform public.set_approved_quantity(v_line, 99);
    assert false, 'a manager approved more than was asked for';
  exception when others then
    assert sqlerrm like '%more than%', format('wrong refusal: %s', sqlerrm);
  end;
  perform public.set_approved_quantity(v_line, 6);

  perform public.decide_approval((select v from pg_temp.t where k = 'reqapp1'), true, null);
  assert (select status from public.item_requisitions where id = v_req) = 'approved',
    'approving the request did not approve the requisition';
  -- untouched lines are approved at what was asked for
  assert (select quantity_approved from public.requisition_lines
          where requisition_id = v_req and cost_item_id = (select v from pg_temp.t where k = 'det')) = 4,
    'an untouched line was not approved at the quantity requested';
end $$;
select pg_temp.logout();

-- the store keeper was told, in the app and by text
do $$
declare v_pid uuid := (select id from public.profiles where email = 't.store1@test.local');
begin
  assert exists (select 1 from public.in_app_notifications
                 where profile_id = v_pid and title like '%items to give out%'),
    'the store keeper was not told the requisition was approved';
  assert exists (select 1 from public.notifications
                 where profile_id = v_pid and channel = 'sms'
                   and event_code = 'requisition_approved'),
    'no text was queued for the store keeper';
end $$;

select pg_temp.login('t.store1@test.local');
do $$
declare
  v_req uuid := (select v from pg_temp.t where k = 'req1');
  v_det_line uuid; v_dis_line uuid; v_res jsonb; v_on_hand numeric;
begin
  select id into v_det_line from public.requisition_lines
  where requisition_id = v_req and cost_item_id = (select v from pg_temp.t where k = 'det');
  select id into v_dis_line from public.requisition_lines
  where requisition_id = v_req and cost_item_id = (select v from pg_temp.t where k = 'dis');

  -- a waybill with nobody signing for it is refused
  begin
    perform public.issue_requisition(v_req,
      jsonb_build_array(jsonb_build_object('line_id', v_det_line, 'quantity', '4')), '  ');
    assert false, 'goods went out with nobody named as collecting them';
  exception when others then
    assert sqlerrm like '%who collected%', format('wrong refusal: %s', sqlerrm);
  end;

  -- more than was approved is refused
  begin
    perform public.issue_requisition(v_req,
      jsonb_build_array(jsonb_build_object('line_id', v_det_line, 'quantity', '5')), 'Kwame Site');
    assert false, 'more than the approved quantity went out';
  exception when others then
    assert sqlerrm like '%still approved%', format('wrong refusal: %s', sqlerrm);
  end;

  -- more than the store holds is refused by the stock guard itself
  begin
    perform public.issue_requisition(v_req,
      jsonb_build_array(jsonb_build_object('line_id', v_dis_line, 'quantity', '5')), 'Kwame Site');
    assert false, 'stock was issued that the store did not have';
  exception when others then
    assert sqlerrm like '%Not enough%', format('wrong refusal: %s', sqlerrm);
  end;

  -- what the store does have goes out now, the rest stays open
  v_res := public.issue_requisition(v_req,
    jsonb_build_array(
      jsonb_build_object('line_id', v_det_line, 'quantity', '4'),
      jsonb_build_object('line_id', v_dis_line, 'quantity', '2')),
    'Kwame Site', 'GT-4411-22', 'Company A head office', 'First half');
  insert into pg_temp.t values ('wb1', (v_res ->> 'goods_issue_id')::uuid);

  assert v_res ->> 'waybill_no' like 'WB-%', format('waybill number looks wrong: %s', v_res ->> 'waybill_no');
  assert v_res ->> 'status' = 'part_issued', format('expected part_issued, got %s', v_res ->> 'status');
  assert (select status from public.item_requisitions where id = v_req) = 'part_issued',
    'the requisition did not go to part issued';

  -- the shelf went down by what went out
  select quantity into v_on_hand from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'det')
    and location_id = (select v from pg_temp.t where k = 'loc');
  assert v_on_hand = 6, format('expected 6 detergent left, got %s', v_on_hand);

  -- and the contract's supply log picked it up without being told twice
  assert (select count(*) from public.contract_supplies
          where contract_id = (select v from pg_temp.t where k = 'contractA')
            and notes like 'Waybill%') = 2,
    'what went out against the contract was not logged on the contract';

  raise notice 'PASS a requisition is raised as one list, approved, and issued on a waybill that moves stock';
end $$;

-- what is still short gets bought
do $$
declare
  v_req uuid := (select v from pg_temp.t where k = 'req1');
  v_res jsonb; v_pq uuid; v_q1 uuid; v_q2 uuid; v_cheapest int;
begin
  v_res := public.purchase_quotation_from_requisition(v_req);
  assert (v_res ->> 'created')::boolean, format('no quotation was raised: %s', v_res ->> 'message');
  v_pq := (v_res ->> 'purchase_quotation_id')::uuid;
  insert into pg_temp.t values ('pq1', v_pq);

  -- exactly the shortfall: 3 disinfectant (5 approved, 2 issued) and 6 toilet rolls
  assert (select count(*) from public.purchase_quotation_lines where purchase_quotation_id = v_pq) = 2,
    'the quotation did not pick up exactly what was short';
  assert (select quantity from public.purchase_quotation_lines
          where purchase_quotation_id = v_pq
            and cost_item_id = (select v from pg_temp.t where k = 'dis')) = 3,
    'the disinfectant shortfall was worked out wrongly';

  -- two suppliers come back with prices
  v_q1 := public.record_supplier_quote(jsonb_build_object(
    'purchase_quotation_id', v_pq,
    'supplier_id', (select v from pg_temp.t where k = 'sup1'),
    'delivery_days', '7',
    'prices', (select jsonb_agg(jsonb_build_object(
        'purchase_quotation_line_id', l.id, 'unit_price',
        case when l.cost_item_id = (select v from pg_temp.t where k = 'dis') then '100' else '40' end))
      from public.purchase_quotation_lines l where l.purchase_quotation_id = v_pq)));
  v_q2 := public.record_supplier_quote(jsonb_build_object(
    'purchase_quotation_id', v_pq,
    'supplier_id', (select v from pg_temp.t where k = 'sup2'),
    'delivery_days', '2',
    'prices', (select jsonb_agg(jsonb_build_object(
        'purchase_quotation_line_id', l.id, 'unit_price',
        case when l.cost_item_id = (select v from pg_temp.t where k = 'dis') then '130' else '35' end))
      from public.purchase_quotation_lines l where l.purchase_quotation_id = v_pq)));
  insert into pg_temp.t values ('sq1', v_q1), ('sq2', v_q2);

  -- 3 x 100 + 6 x 40 = 540 against 3 x 130 + 6 x 35 = 600
  assert (select total from public.supplier_quotes where id = v_q1) = 540,
    format('cheap supplier total is %s', (select total from public.supplier_quotes where id = v_q1));
  assert (select total from public.supplier_quotes where id = v_q2) = 600,
    format('fast supplier total is %s', (select total from public.supplier_quotes where id = v_q2));
  assert (select complete from public.supplier_quotes where id = v_q1), 'a fully priced quote was not marked complete';

  -- the comparison flags the best price on each item, not just the best total
  select count(*) into v_cheapest from public.compare_supplier_quotes(v_pq) where is_cheapest;
  assert v_cheapest = 2, format('expected one cheapest per item, got %s', v_cheapest);
  assert (select supplier_name from public.compare_supplier_quotes(v_pq)
          where is_cheapest and item_code = 'CON-TRL') = 'Test Supplier Fast',
    'the cheaper toilet rolls were not spotted';

  assert (select status from public.purchase_quotations where id = v_pq) = 'quoting',
    'the quotation did not move to quoting';
end $$;
select pg_temp.logout();

select pg_temp.login('t.store1@test.local');
do $$
declare v_res jsonb; v_po uuid; v_no text;
begin
  v_res := public.award_supplier_quote((select v from pg_temp.t where k = 'sq1'), 'Best overall price');
  v_po := (v_res ->> 'purchase_order_id')::uuid;
  insert into pg_temp.t values ('po1', v_po);
  assert (v_res ->> 'total')::numeric = 540, format('the order total is %s', v_res ->> 'total');
  assert (select status from public.purchase_quotations
          where id = (select v from pg_temp.t where k = 'pq1')) = 'awarded',
    'the quotation was not closed when it was awarded';

  -- only one supplier can win
  begin
    perform public.award_supplier_quote((select v from pg_temp.t where k = 'sq2'), null);
    assert false, 'two suppliers were awarded the same quotation';
  exception when others then
    assert sqlerrm like '%already been awarded%', format('wrong refusal: %s', sqlerrm);
  end;

  -- nothing can be received before a manager has approved the spend
  begin
    perform public.receive_goods(v_po, jsonb_build_array(jsonb_build_object('po_line_id',
      (select id from public.purchase_order_lines where purchase_order_id = v_po limit 1),
      'quantity', '1')));
    assert false, 'goods were received against an unapproved order';
  exception when others then
    assert sqlerrm like '%approved purchase order%', format('wrong refusal: %s', sqlerrm);
  end;

  v_no := public.submit_purchase_order(v_po);
  assert v_no like 'PO-%', format('order number looks wrong: %s', v_no);
end $$;
select pg_temp.logout();

select pg_temp.login('t.manager1@test.local');
do $$
declare v_app uuid;
begin
  select id into v_app from public.approval_requests
  where doc_type = 'purchase_order' and doc_id = (select v from pg_temp.t where k = 'po1') and status = 'pending';
  assert v_app is not null, 'the purchase order did not go for approval';
  assert (select amount from public.approval_requests where id = v_app) = 540,
    'the approver was not shown what it costs';
  perform public.decide_approval(v_app, true, null);
  assert (select status from public.purchase_orders where id = (select v from pg_temp.t where k = 'po1')) = 'approved',
    'approving the request did not approve the order';
end $$;
select pg_temp.logout();

select pg_temp.login('t.store1@test.local');
do $$
declare
  v_po uuid := (select v from pg_temp.t where k = 'po1');
  v_res jsonb; v_line uuid; v_on_hand numeric;
begin
  select id into v_line from public.purchase_order_lines
  where purchase_order_id = v_po and cost_item_id = (select v from pg_temp.t where k = 'dis');

  -- more than was ordered is refused
  begin
    perform public.receive_goods(v_po,
      jsonb_build_array(jsonb_build_object('po_line_id', v_line, 'quantity', '10')));
    assert false, 'more was received than was ordered';
  exception when others then
    assert sqlerrm like '%still outstanding%', format('wrong refusal: %s', sqlerrm);
  end;

  -- a short delivery leaves the order open
  v_res := public.receive_goods(v_po,
    jsonb_build_array(jsonb_build_object('po_line_id', v_line, 'quantity', '3')),
    'ACS-WB-8891', 'Supplier driver');
  insert into pg_temp.t values ('grn1', (v_res ->> 'goods_receipt_id')::uuid);
  assert v_res ->> 'grn_no' like 'GRN-%', format('receipt number looks wrong: %s', v_res ->> 'grn_no');
  assert v_res ->> 'status' = 'part_received', format('expected part_received, got %s', v_res ->> 'status');

  -- and the store is now holding what arrived
  select quantity into v_on_hand from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'dis')
    and location_id = (select v from pg_temp.t where k = 'loc');
  assert v_on_hand = 3, format('expected 3 disinfectant after the delivery, got %s', v_on_hand);

  -- which means the requisition can finally be finished
  perform public.issue_requisition(v_req_id, jsonb_build_array(jsonb_build_object('line_id',
    (select id from public.requisition_lines
     where requisition_id = v_req_id and cost_item_id = (select v from pg_temp.t where k = 'dis')),
    'quantity', '3')), 'Kwame Site')
  from (select (select v from pg_temp.t where k = 'req1') as v_req_id) s;

  raise notice 'PASS a shortfall becomes a purchase quotation, suppliers are compared, one is awarded, and the delivery refills the store';
end $$;
select pg_temp.logout();

-- ---------- 20. Damaged goods leave stock only when a manager approves ----------
select pg_temp.login('t.store1@test.local');
do $$
declare
  v_dmg uuid; v_before numeric; v_loc uuid := (select v from pg_temp.t where k = 'loc');
begin
  select quantity into v_before from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'det') and location_id = v_loc;
  insert into pg_temp.t values ('det_before_damage', gen_random_uuid());

  -- you cannot write off more than is there
  begin
    perform public.save_damage_report(jsonb_build_object(
      'circumstances', 'Pallet fell',
      'stock_location_id', (select v from pg_temp.t where k = 'loc'),
      'lines', jsonb_build_array(jsonb_build_object(
        'cost_item_id', (select v from pg_temp.t where k = 'det'), 'quantity', '999', 'cause', 'damaged'))));
    assert false, 'more stock was written off than the store holds';
  exception when others then
    assert sqlerrm like '%there are only%' or sqlerrm like '%There are only%',
      format('wrong refusal: %s', sqlerrm);
  end;

  v_dmg := public.save_damage_report(jsonb_build_object(
    'circumstances', 'Two bottles split when a pallet fell in the store',
    'stock_location_id', (select v from pg_temp.t where k = 'loc'),
    'discovered_on', current_date::text,
    'lines', jsonb_build_array(
      jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'det'),
        'quantity', '2', 'cause', 'damaged', 'note', 'Split on the floor'))));
  insert into pg_temp.t values ('dmg1', v_dmg);

  -- the value comes from the catalogue, not from the form
  assert (select total_cost from public.damage_reports where id = v_dmg) = 170,
    format('expected 2 x 85 = 170, got %s', (select total_cost from public.damage_reports where id = v_dmg));

  -- nothing has left the shelf yet
  assert (select quantity from public.stock_levels
          where cost_item_id = (select v from pg_temp.t where k = 'det') and location_id = v_loc) = v_before,
    'writing the report moved stock before anybody approved it';

  -- and it cannot go up without evidence
  begin
    perform public.submit_damage_report(v_dmg);
    assert false, 'a write-off was sent for approval with no evidence';
  exception when others then
    assert sqlerrm like '%evidence%', format('wrong refusal: %s', sqlerrm);
  end;

  insert into public.attachments (entity_type, entity_id, bucket, file_path, file_name, mime_type)
  values ('damage_report', v_dmg, 'evidence', 'damage/' || v_dmg || '/split.jpg', 'split.jpg', 'image/jpeg');
  assert public.damage_evidence_count(v_dmg) = 1, 'the photo was not counted as evidence';

  perform public.submit_damage_report(v_dmg);
  assert (select status from public.damage_reports where id = v_dmg) = 'pending_approval',
    'the report did not go for approval';
end $$;
select pg_temp.logout();

select pg_temp.login('t.manager1@test.local');
do $$
declare
  v_dmg uuid := (select v from pg_temp.t where k = 'dmg1');
  v_app uuid; v_loc uuid := (select v from pg_temp.t where k = 'loc'); v_after numeric; v_j uuid;
begin
  select id into v_app from public.approval_requests
  where doc_type = 'damaged_goods' and doc_id = v_dmg and status = 'pending';
  assert v_app is not null, 'the write-off did not reach an approver';
  assert (select summary from public.approval_requests where id = v_app) like '%photo%',
    'the approver was not told there is evidence to look at';

  perform public.decide_approval(v_app, true, null);
  assert (select status from public.damage_reports where id = v_dmg) = 'approved', 'the write-off was not approved';

  -- now, and only now, the stock is gone
  select quantity into v_after from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'det') and location_id = v_loc;
  assert v_after = 4, format('expected 4 detergent after writing off 2, got %s', v_after);

  -- and it is on the books as a cost, not a silent correction
  select journal_entry_id into v_j from public.damage_reports where id = v_dmg;
  assert v_j is not null, 'the write-off was not posted to the ledger';
  assert (select sum(debit) from public.journal_lines where entry_id = v_j) = 170,
    'the journal does not carry the value written off';
  assert (select status from public.journal_entries where id = v_j) = 'posted', 'the journal was left unposted';

  -- an approved write-off is a posted record
  begin
    update public.damage_reports set status = 'draft' where id = v_dmg;
    assert false, 'an approved write-off was reopened';
  exception when others then
    assert sqlerrm like '%posted record%' or sqlerrm like '%cannot be changed%',
      format('wrong refusal: %s', sqlerrm);
  end;

  raise notice 'PASS damaged stock needs evidence, stays on the shelf until approval, then leaves with a journal behind it';
end $$;
select pg_temp.logout();

-- ---------- 21. A contract's supply plan works out what is due and raises the requisition ----------
select pg_temp.login('t.ops1@test.local');
do $$
declare
  v_c uuid := (select v from pg_temp.t where k = 'contractA');
  v_n int; v_due int; v_res jsonb; v_req uuid; v_days int;
begin
  v_n := public.save_contract_supply_plan(v_c, jsonb_build_array(
    jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'det'),
      'quantity_per_cycle', '4', 'restock_days', '30'),
    jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'trl'),
      'quantity_per_cycle', '10', 'restock_days', '90'),
    jsonb_build_object('cost_item_id', '', 'quantity_per_cycle', '', 'restock_days', '')));
  assert v_n = 2, format('expected 2 plan lines, got %s', v_n);

  -- the detergent that went out on the waybill started its clock
  assert (select last_supplied_on from public.contract_supply_plan
          where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det'))
         is not null,
    'issuing stock against the contract did not start the restock clock';
  select restock_days into v_days from public.contract_supply_plan
  where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det');
  assert (select next_restock_on from public.contract_supply_plan
          where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det'))
         = current_date + v_days,
    'the next restock date was not counted from the day the goods went out';

  -- the toilet rolls were never supplied, so they are due from the contract start date
  select count(*) into v_due from public.v_contract_restock_due
  where contract_id = v_c and days_to_go <= 0;
  assert v_due = 1, format('expected 1 item due now, got %s', v_due);
  assert (select item_code from public.v_contract_restock_due where contract_id = v_c and days_to_go <= 0) = 'CON-TRL',
    'the wrong item came up as due';

  -- the button on the contract turns what is due into a draft, ready to check over
  v_res := public.requisition_from_contract(v_c, 0, null);
  assert (v_res ->> 'created')::boolean, format('nothing was raised: %s', v_res ->> 'message');
  v_req := (v_res ->> 'requisition_id')::uuid;
  assert (select status from public.item_requisitions where id = v_req) = 'draft',
    'the restock requisition skipped being checked over';
  assert (select count(*) from public.requisition_lines where requisition_id = v_req) = 1,
    'the draft did not carry exactly the items that are due';
  assert (select quantity_requested from public.requisition_lines where requisition_id = v_req) = 10,
    'the plan quantity was not carried onto the requisition';

  -- taking an item off the plan stops it being due but keeps its history
  v_n := public.save_contract_supply_plan(v_c, jsonb_build_array(
    jsonb_build_object('cost_item_id', (select v from pg_temp.t where k = 'det'),
      'quantity_per_cycle', '4', 'restock_days', '30')));
  assert v_n = 1, 'the shortened plan was not saved';
  assert (select count(*) from public.contract_supply_plan where contract_id = v_c) = 2,
    'the dropped line was deleted instead of switched off';
  assert not (select active from public.contract_supply_plan
              where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'trl')),
    'the dropped line is still active';
  assert (select count(*) from public.v_contract_restock_due where contract_id = v_c) = 1,
    'a switched-off line is still showing as due';

  raise notice 'PASS a contract supply plan counts restock days from the day goods arrive and raises the next requisition itself';
end $$;
select pg_temp.logout();

-- ---------- 22. A general store issue, which belongs to no contract or job ----------
/* This path writes the stock movement and posts the journal itself, instead of going through
   contract_supplies or job_order_actual_costs. It is the one route that has its own posting code,
   so it gets its own test - plpgsql compiles lazily and untested branches fail in production. */
select pg_temp.login('t.ops1@test.local');
do $$
declare v_req uuid; v_no text;
begin
  v_req := public.save_requisition(jsonb_build_object(
    'purpose', 'general',
    'stock_location_id', (select v from pg_temp.t where k = 'loc'),
    'reason', 'Office cleaning cupboard',
    'lines', jsonb_build_array(jsonb_build_object(
      'cost_item_id', (select v from pg_temp.t where k = 'det'), 'quantity_requested', '1'))));
  insert into pg_temp.t values ('req2', v_req);
  v_no := public.submit_requisition(v_req);
  assert v_no like 'REQ-%', format('requisition number looks wrong: %s', v_no);
end $$;
select pg_temp.logout();

select pg_temp.login('t.manager1@test.local');
select public.decide_approval(
  (select id from public.approval_requests
   where doc_type = 'item_requisition' and doc_id = (select v from pg_temp.t where k = 'req2')
     and status = 'pending'), true, null);
select pg_temp.logout();

select pg_temp.login('t.store1@test.local');
do $$
declare
  v_req uuid := (select v from pg_temp.t where k = 'req2');
  v_loc uuid := (select v from pg_temp.t where k = 'loc');
  v_before numeric; v_after numeric; v_res jsonb;
begin
  select quantity into v_before from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'det') and location_id = v_loc;

  v_res := public.issue_requisition(v_req,
    jsonb_build_array(jsonb_build_object('line_id',
      (select id from public.requisition_lines where requisition_id = v_req), 'quantity', '1')),
    'Office administrator');

  assert v_res ->> 'status' = 'issued', format('expected issued, got %s', v_res ->> 'status');

  select quantity into v_after from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'det') and location_id = v_loc;
  assert v_after = v_before - 1, format('expected %s left, got %s', v_before - 1, v_after);

  insert into pg_temp.t values ('gi2', (v_res ->> 'goods_issue_id')::uuid);

  -- nothing was written against a contract, because it is not for one
  assert not exists (select 1 from public.contract_supplies
                     where notes like '%' || (v_res ->> 'waybill_no') || '%'),
    'a general issue was logged against a contract';
end $$;
select pg_temp.logout();

/* The journal check runs as the database owner, not as the store keeper: a store keeper cannot read
   journal_entries, and under RLS an unreadable row counts as no row - which would make this assert
   pass or fail for the wrong reason. */
do $$
declare v_j int; v_dr numeric; v_cr numeric;
begin
  select count(*) into v_j from public.journal_entries
  where event_code = 'stock_issue' and source_type = 'goods_issue'
    and source_id = (select v from pg_temp.t where k = 'gi2');
  assert v_j = 1, format('expected one stock_issue journal for the general issue, got %s', v_j);

  select sum(jl.debit), sum(jl.credit) into v_dr, v_cr
  from public.journal_lines jl join public.journal_entries je on je.id = jl.entry_id
  where je.source_type = 'goods_issue' and je.source_id = (select v from pg_temp.t where k = 'gi2');
  assert v_dr = 85 and v_cr = 85, format('the general issue posted Dr %s / Cr %s', v_dr, v_cr);

  raise notice 'PASS a general store issue moves stock and posts its own balanced journal with no contract or job attached';
end $$;

-- ---------- 23. A delivery and its invoice settle the clearing account between them ----------
/* A delivery and its invoice rarely land on the same day. The receipt debits inventory and credits
   goods-received-not-invoiced; approving the bill clears that and credits payables. This checks the
   two halves actually net to nil, because a clearing account that never clears is worse than not
   having one. */
select pg_temp.login('t.acc1@test.local');
do $$
declare v_res jsonb; v_bill uuid;
begin
  v_res := public.bill_from_goods_receipt((select v from pg_temp.t where k = 'grn1'));
  v_bill := (v_res ->> 'bill_id')::uuid;
  insert into pg_temp.t values ('grnbill', v_bill);

  -- 3 disinfectant at the awarded 100 each
  assert (v_res ->> 'total')::numeric = 300, format('the bill came to %s', v_res ->> 'total');
  assert (select count(*) from public.bill_lines where bill_id = v_bill) = 1, 'the bill lines are wrong';

  -- the line carries no stock location, so approving it must not move stock a second time
  assert (select stock_location_id from public.bill_lines where bill_id = v_bill) is null,
    'the bill would move the stock again when it is approved';

  -- a second bill for the same delivery is refused
  begin
    perform public.bill_from_goods_receipt((select v from pg_temp.t where k = 'grn1'));
    assert false, 'the same delivery was billed twice';
  exception when others then
    assert sqlerrm like '%already been raised%', format('wrong refusal: %s', sqlerrm);
  end;

  perform public.submit_bill(v_bill);
end $$;
select pg_temp.logout();

select pg_temp.login('t.manager1@test.local');
do $$
declare v_app uuid; v_bill uuid := (select v from pg_temp.t where k = 'grnbill');
begin
  select id into v_app from public.approval_requests
  where doc_type = 'supplier_bill' and doc_id = v_bill and status = 'pending';
  assert v_app is not null, 'the bill did not go for approval';
  perform public.decide_approval(v_app, true, null);
  assert (select status from public.bills where id = v_bill) = 'approved', 'the bill was not approved';
end $$;
select pg_temp.logout();

do $$
declare v_grni numeric; v_qty numeric;
begin
  -- the clearing account nets to nil now that both halves have been posted
  select coalesce(sum(jl.debit - jl.credit), 0) into v_grni
  from public.journal_lines jl
  join public.accounts a on a.id = jl.account_id
  where a.code = '2050';
  assert v_grni = 0, format('goods received not invoiced is left holding %s', v_grni);

  -- and approving the bill did not move the stock a second time
  select quantity into v_qty from public.stock_levels
  where cost_item_id = (select v from pg_temp.t where k = 'dis')
    and location_id = (select v from pg_temp.t where k = 'loc');
  assert v_qty = 0, format('expected the disinfectant to be all issued, got %s on the shelf', v_qty);

  raise notice 'PASS a delivery and its supplier bill clear the goods-received account between them and move the stock only once';
end $$;

-- ---------- 24. The books still balance after everything the store did ----------
/* The trial balance is checked earlier in this file too, before any of the inventory work. Checking
   it again here covers the postings the store chain adds: issuing to a contract, a general issue,
   a delivery, a supplier bill and a damage write-off. */
do $$
declare v_dr numeric; v_cr numeric;
begin
  select sum(debit), sum(credit) into v_dr, v_cr from public.rpt_trial_balance(current_date);
  assert v_dr = v_cr, format('trial balance is out: debits %s against credits %s', v_dr, v_cr);
  raise notice 'PASS the trial balance still balances after issuing, buying, receiving and writing off stock';
end $$;

-- ---------- 25. The customer portal: who gets in, and whose invoices they see ----------
/* The portal is the first door in this system for somebody who does not work here, so these checks
   are about the door rather than the rooms behind it. The hashes below stand in for what the Edge
   Function computes; the database only ever sees hashes, which is the point. */
do $$
declare
  v_res jsonb; v_cust uuid := (select v from pg_temp.t where k = 'cust');
  v_other uuid := (select v from pg_temp.t where k = 'companyA');
  v_tok text := repeat('a', 64); v_tok2 text := repeat('b', 64);
  v_phone text; v_other_phone text; v_contact_phone text;
  v_got uuid; v_n int;
begin
  select phone into v_phone from public.customers where id = v_cust;
  select company_phone into v_other_phone from public.customers where id = v_other;
  select phone into v_contact_phone from public.customer_contacts
  where customer_id = v_other and is_primary limit 1;

  assert v_phone = '233244123456', format('the test phone normalised to %s', v_phone);

  -- a number is matched on the customer record, the company number, or a named contact
  select customer_id into v_got from public.portal_customer_by_phone(v_phone);
  assert v_got = v_cust, 'a customer was not found by their own number';
  select customer_id into v_got from public.portal_customer_by_phone(v_other_phone);
  assert v_got = v_other, 'a company was not found by its switchboard number';
  select customer_id into v_got from public.portal_customer_by_phone(v_contact_phone);
  assert v_got = v_other, 'a company was not found through its named contact';
  select customer_id into v_got from public.portal_customer_by_phone('233200000000');
  assert v_got is null, 'a number that belongs to nobody matched a customer';

  -- a number nobody holds gets no code, and neither does a malformed one
  v_res := public.portal_start_otp('233200000000', 'hash-x', 10, null);
  assert not (v_res ->> 'send')::boolean and v_res ->> 'reason' = 'no_customer',
    format('a stranger was sent a code: %s', v_res::text);
  v_res := public.portal_start_otp('0244123456', 'hash-x', 10, null);
  assert not (v_res ->> 'send')::boolean and v_res ->> 'reason' = 'bad_phone',
    'an unnormalised number was accepted';

  -- a real customer gets one
  v_res := public.portal_start_otp(v_phone, 'hash-1', 10, '1.2.3.4');
  assert (v_res ->> 'send')::boolean, format('a real customer was refused: %s', v_res::text);
  assert (v_res ->> 'customer_id')::uuid = v_cust, 'the code was tied to the wrong customer';

  -- asking again retires the first code, so only the newest one can be used
  v_res := public.portal_start_otp(v_phone, 'hash-2', 10, null);
  assert (v_res ->> 'send')::boolean, 'a second request was refused too early';
  select count(*) into v_n from public.portal_otps
  where phone = v_phone and consumed_at is null;
  assert v_n = 1, format('expected one live code, found %s', v_n);

  -- three in a quarter of an hour is the limit, so nobody else's phone can be used as a doorbell
  v_res := public.portal_start_otp(v_phone, 'hash-3', 10, null);
  assert (v_res ->> 'send')::boolean, 'the third request was refused';
  v_res := public.portal_start_otp(v_phone, 'hash-4', 10, null);
  assert not (v_res ->> 'send')::boolean and v_res ->> 'reason' = 'too_many_recent',
    format('a fourth code went out within fifteen minutes: %s', v_res::text);

  -- the daily cap holds even once the fifteen minutes have passed
  update public.portal_otps set created_at = now() - interval '20 minutes' where phone = v_phone;
  for v_n in 1..7 loop
    v_res := public.portal_start_otp(v_phone, 'hash-d' || v_n, 10, null);
    assert (v_res ->> 'send')::boolean, format('request %s inside the daily cap was refused', v_n);
    update public.portal_otps set created_at = now() - interval '20 minutes' where phone = v_phone;
  end loop;
  v_res := public.portal_start_otp(v_phone, 'hash-over', 10, null);
  assert not (v_res ->> 'send')::boolean and v_res ->> 'reason' = 'too_many_today',
    format('the daily cap did not hold: %s', v_res::text);

  -- start clean for the sign-in checks
  delete from public.portal_otps where phone = v_phone;

  raise notice 'PASS the portal only sends codes to numbers already on a customer record, and caps how many';
end $$;

do $$
declare
  v_res jsonb; v_cust uuid := (select v from pg_temp.t where k = 'cust');
  v_phone text; v_tok text := repeat('a', 64); v_n int;
begin
  select phone into v_phone from public.customers where id = v_cust;

  -- checking a code before asking for one
  v_res := public.portal_verify_otp(v_phone, 'right', v_tok, 'test');
  assert not (v_res ->> 'ok')::boolean and v_res ->> 'reason' = 'no_code',
    format('a code was accepted before one was asked for: %s', v_res::text);

  perform public.portal_start_otp(v_phone, 'right', 10, null);

  -- a wrong code is counted and the person is told how many tries are left
  v_res := public.portal_verify_otp(v_phone, 'wrong', v_tok, 'test');
  assert not (v_res ->> 'ok')::boolean and v_res ->> 'reason' = 'wrong_code',
    format('a wrong code was accepted: %s', v_res::text);
  assert (v_res ->> 'tries_left')::int = 4, format('tries left reported as %s', v_res ->> 'tries_left');

  -- five wrong tries burn the code rather than the phone, so they can simply ask for another
  for v_n in 1..4 loop
    v_res := public.portal_verify_otp(v_phone, 'wrong', v_tok, 'test');
  end loop;
  assert (select consumed_at is not null from public.portal_otps where phone = v_phone
          order by created_at desc limit 1),
    'a code survived five wrong tries';
  assert public.portal_start_otp(v_phone, 'right2', 10, null) ->> 'send' = 'true',
    'the phone itself was locked out instead of the code';

  -- an expired code is refused
  update public.portal_otps set expires_at = now() - interval '1 minute'
  where phone = v_phone and consumed_at is null;
  v_res := public.portal_verify_otp(v_phone, 'right2', v_tok, 'test');
  assert not (v_res ->> 'ok')::boolean and v_res ->> 'reason' = 'expired',
    format('an expired code was accepted: %s', v_res::text);

  -- and the right code, in time, opens a session
  perform public.portal_start_otp(v_phone, 'right3', 10, null);
  v_res := public.portal_verify_otp(v_phone, 'right3', v_tok, 'Test browser');
  assert (v_res ->> 'ok')::boolean, format('the right code was refused: %s', v_res::text);
  assert (v_res ->> 'customer_id')::uuid = v_cust, 'the session was opened for the wrong customer';
  assert public.portal_session_customer(v_tok) = v_cust, 'the session does not resolve to the customer';

  -- a code cannot be used twice
  v_res := public.portal_verify_otp(v_phone, 'right3', repeat('c', 64), 'test');
  assert not (v_res ->> 'ok')::boolean, 'the same code opened a second session';

  raise notice 'PASS a wrong code burns the code and not the number, an expired one is refused, and the right one opens a session';
end $$;

do $$
declare
  v_cust uuid := (select v from pg_temp.t where k = 'cust');
  v_other uuid := (select v from pg_temp.t where k = 'companyA');
  v_tok text := repeat('a', 64); v_other_tok text := repeat('d', 64);
  v_other_phone text; v_res jsonb; v_invoices jsonb; v_n int;
begin
  -- a session for one customer never shows another's papers
  select company_phone into v_other_phone from public.customers where id = v_other;
  perform public.portal_start_otp(v_other_phone, 'oh', 10, null);
  perform public.portal_verify_otp(v_other_phone, 'oh', v_other_tok, 'test');

  v_res := public.portal_overview(v_tok);
  assert (v_res ->> 'customer_name') = (select display_name from public.customers where id = v_cust),
    'the overview named the wrong customer';

  v_invoices := public.portal_invoices(v_tok);
  select count(*) into v_n from jsonb_array_elements(v_invoices) e
  where not exists (select 1 from public.invoices i
                    where i.id = (e ->> 'id')::uuid and i.customer_id = v_cust);
  assert v_n = 0, format('%s invoices belonging to somebody else were served', v_n);

  -- drafts are nobody's debt yet, so they are not shown
  select count(*) into v_n from jsonb_array_elements(public.portal_invoices(v_other_tok)) e
  where e ->> 'status' in ('draft', 'void');
  assert v_n = 0, 'a draft or voided invoice was shown to a customer';

  -- a revoked session stops working immediately
  perform public.portal_sign_out(v_other_tok);
  begin
    perform public.portal_overview(v_other_tok);
    assert false, 'a signed-out session still worked';
  exception when others then
    assert sqlerrm like '%sign in again%', format('wrong refusal: %s', sqlerrm);
  end;

  -- so does an expired one
  update public.portal_sessions set expires_at = now() - interval '1 day' where token_hash = v_tok;
  begin
    perform public.portal_invoices(v_tok);
    assert false, 'an expired session still worked';
  exception when others then
    assert sqlerrm like '%sign in again%', format('wrong refusal: %s', sqlerrm);
  end;
  update public.portal_sessions set expires_at = now() + interval '14 days' where token_hash = v_tok;

  -- and a token nobody issued never worked in the first place
  begin
    perform public.portal_overview(repeat('f', 64));
    assert false, 'an invented token was accepted';
  exception when others then
    assert sqlerrm like '%sign in again%', format('wrong refusal: %s', sqlerrm);
  end;

  raise notice 'PASS a portal session sees only its own customer, and stops working when it is signed out or expires';
end $$;

-- ---------- 26. Support tickets from the portal and the office's reply ----------
do $$
declare
  v_tok text := repeat('a', 64); v_res jsonb; v_ticket uuid; v_n int;
  v_cust uuid := (select v from pg_temp.t where k = 'cust');
begin
  -- a message needs a subject and more than a grunt
  begin
    perform public.portal_create_ticket(v_tok, '  ', 'The bins were not emptied this morning.');
    assert false, 'a message with no subject was accepted';
  exception when others then
    assert sqlerrm like '%subject%', format('wrong refusal: %s', sqlerrm);
  end;
  begin
    perform public.portal_create_ticket(v_tok, 'Bins', 'help');
    assert false, 'a one-word complaint was accepted';
  exception when others then
    assert sqlerrm like '%sentence or two%', format('wrong refusal: %s', sqlerrm);
  end;

  v_res := public.portal_create_ticket(v_tok, 'Bins not emptied',
    'The bins at the back gate were not emptied on Tuesday or Wednesday this week.',
    'missed_visit', 'Ama');
  v_ticket := (v_res ->> 'ticket_id')::uuid;
  insert into pg_temp.t values ('ticket1', v_ticket);
  assert v_res ->> 'ticket_no' like 'TKT-%', format('ticket number looks wrong: %s', v_res ->> 'ticket_no');
  assert (select customer_id from public.support_tickets where id = v_ticket) = v_cust,
    'the ticket was filed against the wrong customer';
  assert (select count(*) from public.ticket_messages where ticket_id = v_ticket and from_customer) = 1,
    'the customer''s own words were not saved';

  -- the office is told in the app
  assert exists (select 1 from public.in_app_notifications n
                 join public.user_roles ur on ur.profile_id = n.profile_id
                 where ur.role_code = 'ops_officer' and n.title like 'New message from%'),
    'nobody in the office was told about the message';

  -- the reply number is the one they signed in with
  assert (select contact_phone from public.support_tickets where id = v_ticket)
         = (select phone from public.customers where id = v_cust),
    'the ticket did not record a number to reply to';

  -- a customer cannot reply to somebody else's ticket
  begin
    perform public.portal_reply_ticket(repeat('a', 64), gen_random_uuid(), 'Any news?');
    assert false, 'a reply was accepted on a ticket that does not exist';
  exception when others then
    assert sqlerrm like '%not one of yours%', format('wrong refusal: %s', sqlerrm);
  end;

  raise notice 'PASS a customer can raise a message from the portal and the office is told about it';
end $$;

select pg_temp.login('t.ops1@test.local');
do $$
declare v_ticket uuid := (select v from pg_temp.t where k = 'ticket1');
begin
  -- a complaint cannot be marked resolved before anybody has answered it
  begin
    perform public.set_ticket_status(v_ticket, 'resolved');
    assert false, 'a ticket was resolved without a reply';
  exception when others then
    assert sqlerrm like '%Reply to the customer%', format('wrong refusal: %s', sqlerrm);
  end;

  -- an internal note is not an answer either
  perform public.reply_to_ticket(v_ticket, 'Checked the route sheet, the truck skipped the back gate.', true, false);
  begin
    perform public.set_ticket_status(v_ticket, 'resolved');
    assert false, 'an internal note counted as answering the customer';
  exception when others then
    assert sqlerrm like '%Reply to the customer%', format('wrong refusal: %s', sqlerrm);
  end;

  -- answering moves it along, assigns it, and queues the customer a text
  perform public.reply_to_ticket(v_ticket,
    'Sorry about that. The crew will clear the back gate tomorrow morning and we have told the supervisor.',
    false, true);
  assert (select status from public.support_tickets where id = v_ticket) = 'in_progress',
    'answering did not move the ticket on';
  assert (select assigned_to from public.support_tickets where id = v_ticket) is not null,
    'answering did not give the ticket an owner';
  assert (select first_replied_at from public.support_tickets where id = v_ticket) is not null,
    'the first reply was not timed';
  assert exists (select 1 from public.notifications
                 where event_code = 'ticket_reply' and related_id = v_ticket and channel = 'sms'),
    'the customer was not told a reply is waiting';
  -- the reply itself goes in the portal, not in the text
  assert (select body from public.notifications
          where event_code = 'ticket_reply' and related_id = v_ticket limit 1) not like '%back gate tomorrow%',
    'the reply was sent by text instead of being kept in the portal';

  -- now it can be resolved
  perform public.set_ticket_status(v_ticket, 'resolved');
  assert (select status from public.support_tickets where id = v_ticket) = 'resolved', 'it did not resolve';
end $$;
select pg_temp.logout();

do $$
declare v_ticket uuid := (select v from pg_temp.t where k = 'ticket1'); v_tok text := repeat('a', 64);
begin
  -- the customer writing back reopens it, because resolved is the office's opinion, not theirs
  perform public.portal_reply_ticket(v_tok, v_ticket, 'They came, but only took the front bins.');
  assert (select status from public.support_tickets where id = v_ticket) = 'open',
    'a customer writing back did not reopen the ticket';

  -- the customer sees the office's reply but never the internal note
  assert (select count(*) from jsonb_array_elements(public.portal_tickets(v_tok)) t,
                 jsonb_array_elements(t -> 'messages') m
          where m ->> 'body' like '%route sheet%') = 0,
    'an internal note was shown to the customer';
  assert (select count(*) from jsonb_array_elements(public.portal_tickets(v_tok)) t,
                 jsonb_array_elements(t -> 'messages') m
          where m ->> 'body' like '%told the supervisor%') = 1,
    'the customer cannot see the reply';

  raise notice 'PASS the office must answer before resolving, the customer reopens it by writing back, and internal notes stay internal';
end $$;

-- ---------- 27. The portal tables are not readable from any browser session ----------
/* The two portal tables hold what amounts to the keys to somebody else's account. Nothing that
   reaches the browser - no role, not even Super Admin - reads them; only the service-role Edge
   Function does, and it bypasses RLS. */
select pg_temp.login('t.manager1@test.local');
do $$
declare v_n int;
begin
  /* The grant itself is revoked, so this is a hard refusal rather than an empty result. Either
     would be safe; a refusal is better, because an empty table invites somebody to "fix" the
     missing policy. */
  begin
    select count(*) into v_n from public.portal_sessions;
    assert false, format('a manager could read %s portal sessions', v_n);
  exception when insufficient_privilege then
    null;
  end;
  begin
    select count(*) into v_n from public.portal_otps;
    assert false, format('a manager could read %s sign-in codes', v_n);
  exception when insufficient_privilege then
    null;
  end;

  -- and the portal's own functions are not callable from a browser session
  begin
    perform public.portal_overview(repeat('a', 64));
    assert false, 'a staff login could call the portal functions';
  exception when insufficient_privilege then
    null;  -- exactly what should happen
  when others then
    assert sqlerrm like '%permission denied%', format('wrong refusal: %s', sqlerrm);
  end;
end $$;
select pg_temp.logout();

do $$
declare v_live int;
begin
  -- the owner can still see them, which is what the Edge Function does
  select count(*) into v_live from public.portal_sessions where revoked_at is null;
  assert v_live > 0, 'the sessions were not there to be hidden in the first place';

  -- housekeeping clears spent codes and dead sessions
  update public.portal_otps set created_at = now() - interval '3 days';
  perform public.portal_cleanup();
  assert (select count(*) from public.portal_otps) = 0, 'spent codes were not cleared';

  raise notice 'PASS no browser session can read portal codes or sessions, and spent ones are cleared away';
end $$;

-- ---------- 28. Turning the portal off closes the door ----------
do $$
declare v_res jsonb; v_phone text;
begin
  select phone into v_phone from public.customers where id = (select v from pg_temp.t where k = 'cust');
  update public.company_settings set customer_portal_enabled = false where id = 1;

  v_res := public.portal_start_otp(v_phone, 'nope', 10, null);
  assert not (v_res ->> 'send')::boolean and v_res ->> 'reason' = 'portal_disabled',
    format('a code went out with the portal switched off: %s', v_res::text);

  begin
    perform public.portal_overview(repeat('a', 64));
    assert false, 'a live session still worked with the portal switched off';
  exception when others then
    assert sqlerrm like '%switched off%', format('wrong refusal: %s', sqlerrm);
  end;

  update public.company_settings set customer_portal_enabled = true where id = 1;
  assert public.portal_session_customer(repeat('a', 64)) is not null,
    'switching the portal back on did not restore the session';

  raise notice 'PASS switching the portal off stops new sign-ins and existing sessions alike';
end $$;

-- ---------- 29. The nightly job runs, including the chores added since ----------
/* job_nightly had no test, and 0040 added two calls to it. A scheduled job that throws at one in
   the morning fails silently until somebody notices the overdue invoices stopped being marked, so
   it is worth running once here where a failure is loud. */
do $$
declare v_res jsonb;
begin
  v_res := public.job_nightly();
  assert v_res ? 'overdue', 'the nightly job did not report what it marked overdue';
  assert v_res ? 'restock_reminders', 'the restock reminder was not wired into the nightly job';
  assert v_res ? 'portal_rows_cleared', 'the portal clean-up was not wired into the nightly job';

  -- and it is safe to run twice, which is what happens after a retry
  v_res := public.job_nightly();
  assert v_res ? 'overdue', 'the nightly job is not safe to run twice';

  raise notice 'PASS the nightly job runs end to end, including the restock reminder and the portal clean-up';
end $$;

-- ---------- 30. Audiences, campaigns and who is deliberately left out ----------
/* The whole point of this module is who does NOT get the message. These checks are mostly about
   the exclusions, because that is where a bulk send does damage. */
select pg_temp.login('t.manager1@test.local');
do $$
declare
  v_a uuid := (select v from pg_temp.t where k = 'cust');
  v_b uuid := (select v from pg_temp.t where k = 'cust2');
  v_co uuid := (select v from pg_temp.t where k = 'companyA');
  v_prev jsonb; v_n int;
begin
  -- a known starting point: one opted out of texts, one with no marketing consent, one blacklisted
  update public.customers set sms_opt_in = true, marketing_consent = true where id = v_a;
  update public.customers set sms_opt_in = false, marketing_consent = true where id = v_b;
  update public.customers set sms_opt_in = true, marketing_consent = false where id = v_co;

  -- an empty filter is every reachable customer, and the blacklisted one is never in it
  update public.customers set status = 'blacklisted' where id = (select v from pg_temp.t where k = 'companyB');
  assert not exists (select 1 from public.resolve_audience('{}'::jsonb)
                     where customer_id = (select v from pg_temp.t where k = 'companyB')),
    'a blacklisted customer was in the audience';
  update public.customers set status = 'active' where id = (select v from pg_temp.t where k = 'companyB');

  -- filters narrow it
  select count(*) into v_n from public.resolve_audience(jsonb_build_object('customer_type', 'company'));
  assert v_n >= 2, format('expected the companies, got %s', v_n);
  assert not exists (select 1 from public.resolve_audience(jsonb_build_object('customer_type', 'company'))
                     where customer_id = v_a),
    'an individual came back from a company-only filter';

  select count(*) into v_n from public.resolve_audience(
    jsonb_build_object('customer_ids', jsonb_build_array(v_a::text, v_b::text)));
  assert v_n = 2, format('an explicit list of two returned %s', v_n);

  -- the preview tells the truth about who will actually be reached
  v_prev := public.preview_audience(jsonb_build_object(
    'customer_ids', jsonb_build_array(v_a::text, v_b::text, v_co::text)), true);
  assert (v_prev ->> 'matched')::int = 3, format('matched %s', v_prev ->> 'matched');
  -- of the three: one is opted out of texts, one has no marketing consent, so one is left
  assert (v_prev ->> 'sms_reachable')::int = 1,
    format('expected one reachable by text for a marketing send, got %s', v_prev ->> 'sms_reachable');
  assert (v_prev ->> 'opted_out_of_sms')::int = 1, 'the opt-out was not counted';
  assert (v_prev ->> 'no_marketing_consent')::int = 1, 'the missing consent was not counted';

  -- the same audience as a service notice reaches two: consent is only needed for marketing
  v_prev := public.preview_audience(jsonb_build_object(
    'customer_ids', jsonb_build_array(v_a::text, v_b::text, v_co::text)), false);
  assert (v_prev ->> 'sms_reachable')::int = 2,
    format('expected two reachable for a service notice, got %s', v_prev ->> 'sms_reachable');

  raise notice 'PASS an audience always drops the blacklisted, and the preview says plainly how many will be left out and why';
end $$;

do $$
declare
  v_a uuid := (select v from pg_temp.t where k = 'cust');
  v_b uuid := (select v from pg_temp.t where k = 'cust2');
  v_co uuid := (select v from pg_temp.t where k = 'companyA');
  v_c uuid; v_res jsonb; v_body text;
begin
  v_c := public.save_campaign(jsonb_build_object(
    'name', 'December price notice',
    'channel', 'sms',
    'is_marketing', true,
    'body', 'Dear {customer_name}, our rates change in January. {company_name}',
    'audience', jsonb_build_object('customer_ids',
      jsonb_build_array(v_a::text, v_b::text, v_co::text))));
  insert into pg_temp.t values ('campaign1', v_c);
  assert (select campaign_no from public.campaigns where id = v_c) like 'CMP-%',
    'the campaign got no number';

  -- the count the screen showed has to still be true, or the send is refused
  begin
    perform public.send_campaign(v_c, 99);
    assert false, 'a campaign went out against a stale count';
  exception when others then
    assert sqlerrm like '%audience has changed%', format('wrong refusal: %s', sqlerrm);
  end;

  v_res := public.send_campaign(v_c, 3);
  assert (v_res ->> 'matched')::int = 3, format('matched %s', v_res ->> 'matched');
  assert (v_res ->> 'queued')::int = 1, format('queued %s, expected 1', v_res ->> 'queued');
  assert (v_res ->> 'skipped')::int = 2, format('skipped %s, expected 2', v_res ->> 'skipped');

  -- only the one who agreed to marketing and accepts texts was actually queued
  assert exists (select 1 from public.campaign_recipients
                 where campaign_id = v_c and customer_id = v_a and notification_id is not null),
    'the customer who agreed was not sent the campaign';
  assert (select skipped_reason from public.campaign_recipients
          where campaign_id = v_c and customer_id = v_b) = 'asked not to be texted',
    'the opt-out was not recorded as the reason';
  assert (select skipped_reason from public.campaign_recipients
          where campaign_id = v_c and customer_id = v_co) = 'has not agreed to marketing',
    'the missing consent was not recorded as the reason';

  -- the message went out with the customer's own name filled in
  select n.body into v_body from public.campaign_recipients cr
  join public.notifications n on n.id = cr.notification_id
  where cr.campaign_id = v_c and cr.customer_id = v_a;
  assert v_body like 'Dear %' and v_body not like '%{customer_name}%',
    format('the message was not filled in: %s', v_body);
  assert (select is_marketing from public.notifications n
          join public.campaign_recipients cr on cr.notification_id = n.id
          where cr.campaign_id = v_c limit 1),
    'a marketing campaign was not marked as marketing on the message';

  -- it cannot be sent twice
  begin
    perform public.send_campaign(v_c, null);
    assert false, 'the same campaign was sent twice';
  exception when others then
    assert sqlerrm like '%already sent%', format('wrong refusal: %s', sqlerrm);
  end;

  -- nor edited afterwards, because the log is the record of what customers were told
  begin
    update public.campaigns set body = 'Something else entirely' where id = v_c;
    assert false, 'a sent campaign was reworded';
  exception when others then
    assert sqlerrm like '%already gone out%', format('wrong refusal: %s', sqlerrm);
  end;

  -- and the results are read from the messages themselves
  v_res := public.campaign_results(v_c);
  assert (v_res ->> 'queued')::int + (v_res ->> 'sent')::int = 1,
    format('results say %s queued and %s sent', v_res ->> 'queued', v_res ->> 'sent');
  assert (v_res ->> 'skipped')::int = 2, 'the results lost the skipped recipients';

  raise notice 'PASS a campaign reaches only those who agreed, records why each person was left out, and cannot be sent or reworded twice';
end $$;

do $$
declare v_c uuid; v_res jsonb;
begin
  -- an empty audience is a mistake, not a send
  v_c := public.save_campaign(jsonb_build_object(
    'name', 'Nobody at all', 'channel', 'sms', 'body', 'Hello',
    'audience', jsonb_build_object('customer_ids', jsonb_build_array(gen_random_uuid()::text))));
  begin
    perform public.send_campaign(v_c, null);
    assert false, 'a campaign to nobody was sent';
  exception when others then
    assert sqlerrm like '%Nobody matches%', format('wrong refusal: %s', sqlerrm);
  end;
end $$;
select pg_temp.logout();

-- a sales executive can draft but not send: it costs money and cannot be recalled
select pg_temp.login('t.sales1@test.local');
do $$
declare v_c uuid;
begin
  v_c := public.save_campaign(jsonb_build_object(
    'name', 'Sales draft', 'channel', 'sms', 'body', 'Hello {customer_name}',
    'audience', '{}'::jsonb));
  assert v_c is not null, 'a sales executive could not draft a campaign';
  begin
    perform public.send_campaign(v_c, null);
    assert false, 'a sales executive sent a campaign';
  exception when others then
    assert sqlerrm like '%Permission denied%' or sqlerrm like '%permission%',
      format('wrong refusal: %s', sqlerrm);
  end;
  raise notice 'PASS a sales executive can write a campaign but only a manager can send it';
end $$;
select pg_temp.logout();

-- ---------- 31. Sending a survey to a chosen group ----------
select pg_temp.login('t.manager1@test.local');
do $$
declare
  v_a uuid := (select v from pg_temp.t where k = 'cust');
  v_b uuid := (select v from pg_temp.t where k = 'cust2');
  v_survey uuid; v_res jsonb; v_before int; v_token text; v_title text;
begin
  select id into v_survey from public.surveys where active and archived_at is null limit 1;
  assert v_survey is not null, 'there is no active survey to send';

  select count(*) into v_before from public.survey_invitations where customer_id = v_a;

  -- cust2 has opted out of texts, so is skipped even though a survey is not marketing
  v_res := public.send_survey_to_audience(v_survey,
    jsonb_build_object('customer_ids', jsonb_build_array(v_a::text, v_b::text)), 2);
  assert (v_res ->> 'sent')::int = 1, format('sent %s, expected 1', v_res ->> 'sent');
  assert (v_res ->> 'skipped')::int = 1, format('skipped %s, expected 1', v_res ->> 'skipped');

  assert (select count(*) from public.survey_invitations where customer_id = v_a) = v_before + 1,
    'the invitation was not created';

  -- the text carries a working link and the survey'\''s own name, not a placeholder
  select n.body into v_token from public.notifications n
  where n.event_code = 'survey_invite' and n.customer_id = v_a
  order by n.created_at desc limit 1;
  assert v_token like '%/p/survey/%', format('the invitation carries no link: %s', v_token);
  assert v_token not like '%{survey_link}%' and v_token not like '%{customer_name}%',
    format('the invitation was not filled in: %s', v_token);

  -- asking the same person again while their invitation is still live does not send a second link
  v_res := public.send_survey_to_audience(v_survey,
    jsonb_build_object('customer_ids', jsonb_build_array(v_a::text)), 1);
  assert (v_res ->> 'sent')::int = 0 and (v_res ->> 'skipped')::int = 1,
    format('a second link went out: %s', v_res::text);

  raise notice 'PASS a survey can be sent to a chosen group, skipping opt-outs and anyone already asked';
end $$;
select pg_temp.logout();

-- ---------- 32. The portal lists the surveys a customer has been sent ----------
/* portal_surveys reads the surveys table, and nothing had exercised it against a real invitation.
   That is exactly where a wrong column name hides. */
do $$
declare v_tok text := repeat('a', 64); v_list jsonb;
begin
  v_list := public.portal_surveys(v_tok);
  assert jsonb_array_length(v_list) >= 1,
    format('the portal shows no surveys though one was just sent: %s', v_list::text);
  assert (v_list -> 0 ->> 'survey_title') is not null, 'the survey came back with no name';
  assert (v_list -> 0 ->> 'token') is not null, 'the survey came back with no link token';

  raise notice 'PASS the portal lists a survey the customer has actually been invited to';
end $$;

-- ---------- 33. Customer growth, and the raw answers behind a response ----------
select pg_temp.login('t.manager1@test.local');
do $$
declare v_n int; v_first int; v_last int; v_rows int;
begin
  -- the trend covers every month in the window, including ones where nobody signed up
  select count(*) into v_rows from public.rpt_customer_growth(
    (date_trunc('month', current_date) - interval '5 months')::date, current_date);
  assert v_rows = 6, format('expected six months of trend, got %s', v_rows);

  -- the running total only ever goes up, which is what makes it a growth line
  assert not exists (
    select 1 from (
      select running_total, lag(running_total) over (order by month_start) as prev
      from public.rpt_customer_growth((current_date - interval '1 year')::date, current_date)) q
    where prev is not null and running_total < prev),
  'the running total went down';

  -- and the last month's total is every customer registered up to now
  select running_total into v_last from public.rpt_customer_growth(
    (date_trunc('month', current_date) - interval '5 months')::date, current_date)
  order by month_start desc limit 1;
  select count(*) into v_n from public.customers
  where archived_at is null and registered_on <= current_date;
  assert v_last = v_n, format('the trend ends at %s customers but there are %s', v_last, v_n);

  raise notice 'PASS the customer growth trend covers every month and its running total matches the customer list';
end $$;
select pg_temp.logout();

select pg_temp.login('t.manager1@test.local');
do $$
declare
  v_resp uuid; v_qs int; v_answered int; v_detail jsonb;
begin
  select id into v_resp from public.survey_responses order by submitted_at desc limit 1;
  assert v_resp is not null, 'there is no survey response to read';

  -- every question on the survey comes back, answered or not
  select count(*) into v_qs from public.survey_response_answers(v_resp);
  assert v_qs = (select count(*) from public.survey_questions q
                 join public.survey_responses r on r.survey_id = q.survey_id
                 where r.id = v_resp),
    'the raw answers left some questions out';

  select count(*) into v_answered from public.survey_response_answers(v_resp)
  where answer_text is not null;
  assert v_answered > 0, 'no answer came back with anything in it';

  -- a star answer reads as words, not as a bare number nobody can interpret
  assert not exists (
    select 1 from public.survey_response_answers(v_resp)
    where question_type = 'star' and rating is not null and answer_text not like '% out of 5'),
    'a star rating was not spelled out';

  -- and the printable version carries the customer and the scores alongside the answers
  v_detail := public.survey_response_detail(v_resp);
  assert v_detail ->> 'customer_name' is not null, 'the printable response does not say who it is from';
  assert v_detail ->> 'survey_name' is not null, 'the printable response does not name the survey';
  assert jsonb_array_length(v_detail -> 'answers') = v_qs,
    'the printable response lost some questions';

  raise notice 'PASS a survey response can be read back question by question, including the ones left blank';
end $$;
select pg_temp.logout();

-- ---------- 33b. A store keeper can read the names of what they are handing over ----------
/* The waybill once showed quantities and values against blank item names: the store keeper could
   read goods_issue_lines but not cost_items, and an embedded read that row level security blocks
   comes back empty rather than refused. These check the reference tables their screens join to. */
select pg_temp.login('t.store1@test.local');
do $$
declare v_named int; v_total int;
begin
  select count(*), count(ci.name) into v_total, v_named
  from public.goods_issue_lines gil
  left join public.cost_items ci on ci.id = gil.cost_item_id;
  assert v_total > 0, 'there are no waybill lines to check';
  assert v_named = v_total,
    format('%s of %s waybill lines came back with no item name', v_total - v_named, v_total);

  -- the rest of what their screens show
  assert (select count(*) from public.suppliers) > 0, 'a store keeper cannot see suppliers';
  assert (select count(*) from public.contracts) > 0, 'a store keeper cannot see contracts';
  assert (select count(*) from public.cost_items) > 0, 'a store keeper cannot see the catalogue';

  raise notice 'PASS a store keeper can read the item, supplier and contract names their own screens show';
end $$;
do $$
begin
  -- reading is all they gained: the catalogue is still not theirs to change
  begin
    update public.cost_items set unit_cost = 1 where code = 'CON-DET';
    if found then
      assert false, 'a store keeper changed a price in the catalogue';
    end if;
  exception when insufficient_privilege then
    null;
  end;
  raise notice 'PASS the store keeper gained reading only, not the right to change the catalogue';
end $$;
select pg_temp.logout();

-- ---------- 33c. The restock interval is actually used, and the estimate fills the plan ----------
/* Reported: a broom set to restock every 300 days showed as due now. The plan screen read "due"
   from whether a last-supplied date existed at all, so the interval never came into it. */
select pg_temp.login('t.ops1@test.local');
do $$
declare
  v_c uuid := (select v from pg_temp.t where k = 'contractA');
  v_brm uuid := (select v from pg_temp.t where k = 'trl');
  r record; v_start date; v_res jsonb;
begin
  select start_date into v_start from public.contracts where id = v_c;

  -- with nothing supplied, the first delivery is due from the day the contract starts
  perform public.save_contract_supply_plan(v_c, jsonb_build_array(
    jsonb_build_object('cost_item_id', v_brm, 'quantity_per_cycle', '1', 'restock_days', '300')));
  select * into r from public.contract_supply_plan_rows(v_c) where cost_item_id = v_brm;
  assert r.never_supplied, 'a brand new plan line claims to have been supplied';
  assert r.due_on = v_start,
    format('a never-supplied item is due %s, expected the contract start %s', r.due_on, v_start);

  -- say when it was last supplied and the interval is what decides, not the contract start
  perform public.save_contract_supply_plan(v_c, jsonb_build_array(
    jsonb_build_object('cost_item_id', v_brm, 'quantity_per_cycle', '1', 'restock_days', '300',
      'last_supplied_on', (current_date - 10)::text)));
  select * into r from public.contract_supply_plan_rows(v_c) where cost_item_id = v_brm;
  assert not r.never_supplied, 'the supply date was not kept';
  assert r.due_on = current_date + 290,
    format('300 days from ten days ago should fall on %s, got %s', current_date + 290, r.due_on);
  assert r.days_to_go = 290, format('days to go is %s', r.days_to_go);

  -- and it is no longer chased
  assert not exists (select 1 from public.v_contract_restock_due
                     where contract_id = v_c and cost_item_id = v_brm and days_to_go <= 0),
    'an item 290 days from due is still being chased';

  -- a date in the future is somebody mistyping, not a plan
  begin
    perform public.save_contract_supply_plan(v_c, jsonb_build_array(
      jsonb_build_object('cost_item_id', v_brm, 'quantity_per_cycle', '1', 'restock_days', '300',
        'last_supplied_on', (current_date + 5)::text)));
    assert false, 'a supply date in the future was accepted';
  exception when others then
    assert sqlerrm like '%cannot be in the future%', format('wrong refusal: %s', sqlerrm);
  end;

  -- leaving the key out keeps the date; sending it empty clears it
  perform public.save_contract_supply_plan(v_c, jsonb_build_array(
    jsonb_build_object('cost_item_id', v_brm, 'quantity_per_cycle', '2', 'restock_days', '300')));
  select * into r from public.contract_supply_plan_rows(v_c) where cost_item_id = v_brm;
  assert not r.never_supplied, 'saving without the date wiped it';
  assert r.quantity_per_cycle = 2, 'the quantity did not change';

  raise notice 'PASS the restock interval decides when an item is next due, counted from the day it was last supplied';
end $$;

do $$
declare
  v_c uuid;
  v_est uuid; v_res jsonb;
begin
  /* Its own draft contract: contractA is active, and an active contract refuses the edits this
     test needs to make to it. */
  insert into public.contracts (customer_id, contract_type, title, start_date, end_date,
    billing_frequency, amount_per_period, billing_day, payment_terms_days, service_id)
  values ((select v from pg_temp.t where k = 'companyA'), 'recurring', 'Plan from estimate',
    current_date, (current_date + interval '12 months')::date, 'monthly', 100, 1, 30,
    (select id from public.services where code = 'JAN'))
  returning id into v_c;

  -- a contract with no estimate behind it says so rather than failing
  v_res := public.supply_plan_from_estimate(v_c, 30);
  assert (v_res ->> 'added')::int = 0 and v_res ->> 'message' like '%not raised from an estimate%',
    format('wrong answer with no estimate: %s', v_res::text);

  -- give it one with a consumable costed on it
  insert into public.estimates (customer_id, title, status)
  select customer_id, 'Plan source', 'draft' from public.contracts where id = v_c
  returning id into v_est;
  insert into public.estimate_lines (estimate_id, cost_item_id, category, description, quantity, unit_cost)
  values (v_est, (select v from pg_temp.t where k = 'det'), 'consumable', 'Detergent', 7, 85),
         (v_est, (select v from pg_temp.t where k = 'dis'), 'labour', 'Not a consumable', 5, 10);
  update public.contracts set estimate_id = v_est where id = v_c;

  v_res := public.supply_plan_from_estimate(v_c, 45);
  assert (v_res ->> 'added')::int = 1,
    format('expected one consumable copied across, got %s', v_res ->> 'added');

  -- the labour line was not treated as something to restock
  assert not exists (
    select 1 from public.contract_supply_plan
    where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'dis')
      and note = 'From the estimate'),
    'a labour line was copied onto the supply plan';

  -- quantity and the interval asked for both came across
  assert (select quantity_per_cycle from public.contract_supply_plan
          where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det')) = 7,
    'the estimated quantity was not carried over';
  assert (select restock_days from public.contract_supply_plan
          where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det')) = 45,
    'the restock interval asked for was not used';

  -- running it again leaves tuned intervals alone
  update public.contract_supply_plan set restock_days = 90
  where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det');
  v_res := public.supply_plan_from_estimate(v_c, 45);
  assert (v_res ->> 'added')::int = 0 and (v_res ->> 'skipped')::int = 1,
    format('a second run did not leave the plan alone: %s', v_res::text);
  assert (select restock_days from public.contract_supply_plan
          where contract_id = v_c and cost_item_id = (select v from pg_temp.t where k = 'det')) = 90,
    'a second run overwrote an interval somebody had tuned';

  raise notice 'PASS the consumables costed on the estimate fill the supply plan, and a second run leaves tuned intervals alone';
end $$;
select pg_temp.logout();

-- ---------- 34. Clearing the pilot data ----------
/* This runs last on purpose: it empties most of the database. Everything above has already been
   checked by the time it fires, and the whole file is rolled back afterwards. */
select pg_temp.login('t.manager1@test.local');
do $$
begin
  -- a manager cannot do this, however sure they are
  begin
    perform public.reset_transaction_data('DELETE ALL DATA');
    assert false, 'a manager cleared the whole database';
  exception when others then
    assert sqlerrm like '%Permission denied%' or sqlerrm like '%permission%',
      format('wrong refusal: %s', sqlerrm);
  end;
end $$;
select pg_temp.logout();

do $$
declare v_res jsonb; v_prev jsonb; v_cust int; v_users int; v_accounts int; v_services int;
begin
  -- the owner stands in for a Super Admin here: require_role lets a server-side caller through
  v_prev := public.reset_preview();
  assert (v_prev ->> 'customers')::int > 0, 'there was no pilot data to clear';
  assert (v_prev ->> 'users_kept')::int > 0, 'the preview does not say what is kept';

  -- the phrase has to be exact: no stray click, no close-enough
  begin
    perform public.reset_transaction_data('delete all data');
    assert false, 'a lowercase phrase cleared the database';
  exception when others then
    assert sqlerrm like '%type DELETE ALL DATA%', format('wrong refusal: %s', sqlerrm);
  end;
  begin
    perform public.reset_transaction_data('yes');
    assert false, 'a vague confirmation cleared the database';
  exception when others then
    assert sqlerrm like '%type DELETE ALL DATA%', format('wrong refusal: %s', sqlerrm);
  end;

  select count(*) into v_users from public.profiles;
  select count(*) into v_accounts from public.accounts;
  select count(*) into v_services from public.services;

  v_res := public.reset_transaction_data('DELETE ALL DATA');
  assert (v_res ->> 'cleared_rows')::int > 0, 'nothing was cleared';

  -- the data is gone
  select count(*) into v_cust from public.customers;
  assert v_cust = 0, format('%s customers survived', v_cust);
  assert (select count(*) from public.invoices) = 0, 'invoices survived';
  assert (select count(*) from public.journal_entries) = 0, 'journals survived';
  assert (select count(*) from public.payments) = 0, 'payments survived';
  assert (select count(*) from public.job_orders) = 0, 'job orders survived';
  assert (select count(*) from public.stock_movements) = 0, 'stock movements survived';
  assert (select count(*) from public.support_tickets) = 0, 'support tickets survived';
  assert (select count(*) from public.campaigns) = 0, 'campaigns survived';
  assert (select count(*) from public.notifications) = 0, 'queued messages survived';

  -- and the setup is not
  assert (select count(*) from public.profiles) = v_users, 'the logins were cleared';
  assert (select count(*) from public.accounts) = v_accounts, 'the chart of accounts was cleared';
  assert (select count(*) from public.services) = v_services, 'the service catalogue was cleared';
  assert (select count(*) from public.company_settings) = 1, 'the company settings were cleared';
  assert (select count(*) from public.tax_rates) > 0, 'the tax rates were cleared';
  assert (select count(*) from public.notification_templates) > 0, 'the message templates were cleared';
  assert (select count(*) from public.roles) > 0, 'the roles were cleared';

  -- numbering starts again, so the first real invoice is not INV-2026-00187
  assert (select coalesce(max(last_value), 0) from public.document_sequences) = 0,
    'document numbering did not go back to zero';
  assert public.next_doc_no('invoice', current_date) like '%-00001',
    format('the next invoice number is %s', public.next_doc_no('invoice', current_date));

  -- and the system still works afterwards: a customer can be created on the empty database
  insert into public.customers (customer_type, first_name, last_name, phone)
  values ('individual', 'First', 'Real', '0244777888');
  assert (select count(*) from public.customers) = 1, 'the cleared system will not take new data';

  raise notice 'PASS clearing the system empties the pilot data, keeps the setup, restarts numbering, and still works afterwards';
end $$;

rollback;
