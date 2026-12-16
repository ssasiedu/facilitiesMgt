-- 0042_growth_answers_reset.sql : three smaller changes.
--   9  the raw answers behind a survey response, so they can be read and printed
--   15 how many customers were registered each month, for the dashboard
--   14 clearing the pilot data out before the real transactions start

-- ==================================================================================
-- 15. Customer acquisition
-- ==================================================================================
/* Kept out of get_dashboard deliberately. That function is already long and runs as one round
   trip for the whole page; a second small query is easier to read, easier to test, and easier to
   put on another screen later than another branch inside it.

   Both the monthly count and the running total are returned, because they answer different
   questions: the count says whether this month was better than last, and the total says whether
   the business is actually growing or just replacing customers it has lost. */
create or replace function public.rpt_customer_growth(p_from date, p_to date, p_zone uuid default null)
returns table (month_start date, label text, new_customers int, running_total int)
language sql stable security definer set search_path = public as $$
  with months as (
    select generate_series(date_trunc('month', p_from), date_trunc('month', p_to), interval '1 month') as m
  ),
  added as (
    select date_trunc('month', c.registered_on) as m, count(*)::int as n
    from public.customers c
    where c.archived_at is null
      and (p_zone is null or c.zone_id = p_zone)
      and c.registered_on <= p_to
    group by 1
  ),
  before_window as (
    select count(*)::int as n
    from public.customers c
    where c.archived_at is null
      and (p_zone is null or c.zone_id = p_zone)
      and c.registered_on < date_trunc('month', p_from)
  )
  select months.m::date,
         to_char(months.m, 'Mon YY'),
         coalesce(added.n, 0),
         (select n from before_window)
           + (sum(coalesce(added.n, 0)) over (order by months.m rows between unbounded preceding and current row))::int
  from months
  left join added on added.m = months.m
  order by months.m
$$;

revoke all on function public.rpt_customer_growth(date, date, uuid) from public;
grant execute on function public.rpt_customer_growth(date, date, uuid) to authenticated;

-- ==================================================================================
-- 9. The raw answers behind a response
-- ==================================================================================
/* The dashboard shows averages. This shows what one customer actually said, question by question,
   in the order the questions were asked - including the questions they skipped, which are often the
   interesting ones. Printing it is the point: a complaint is easier to act on when the supervisor
   can hold the page. */
create or replace function public.survey_response_answers(p_response_id uuid)
returns table (
  question_id uuid, question_position int, question_type text, question_text text, metric_key text,
  required boolean, options jsonb,
  rating int, choice text, bool_value boolean, text_value text, answer_text text
)
language sql stable security definer set search_path = public as $$
  select q.id, q.position, q.question_type, q.question_text, q.metric_key, q.required, q.options,
         a.rating, a.choice, a.bool_value, a.text_value,
         case
           when a.id is null then null
           when q.question_type = 'star' then a.rating || ' out of 5'
           when q.question_type = 'nps'  then a.rating || ' out of 10'
           when q.question_type = 'yes_no' then case when a.bool_value then 'Yes' else 'No' end
           when q.question_type = 'choice' then a.choice
           else a.text_value
         end
  from public.survey_responses r
  join public.survey_questions q on q.survey_id = r.survey_id
  left join public.survey_answers a on a.response_id = r.id and a.question_id = q.id
  where r.id = p_response_id
  order by q.position, q.question_text
$$;

revoke all on function public.survey_response_answers(uuid) from public;
grant execute on function public.survey_response_answers(uuid) to authenticated;

/* Everything a printed response needs, in one call: who, when, what job, and the scores. */
create or replace function public.survey_response_detail(p_response_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', r.id,
    'survey_name', s.name,
    'submitted_at', r.submitted_at,
    'customer_name', c.display_name,
    'customer_code', c.customer_code,
    'job_no', j.job_no,
    'invoice_no', i.invoice_no,
    'service_name', sv.name,
    'officer_name', p.full_name,
    'driver_name', e.full_name,
    'truck_reg', t.registration_no,
    'csat', r.csat,
    'overall_score', r.overall_score,
    'nps_score', r.nps_score,
    'comments', r.comments,
    'answers', coalesce((
      select jsonb_agg(jsonb_build_object(
        'position', a.question_position, 'question_text', a.question_text, 'question_type', a.question_type,
        'metric_key', a.metric_key, 'answer_text', a.answer_text,
        'rating', a.rating, 'choice', a.choice,
        'bool_value', a.bool_value, 'text_value', a.text_value)
        order by a.question_position, a.question_text)
      from public.survey_response_answers(r.id) a), '[]'::jsonb))
  from public.survey_responses r
  join public.surveys s on s.id = r.survey_id
  join public.customers c on c.id = r.customer_id
  left join public.job_orders j on j.id = r.job_order_id
  left join public.invoices i on i.id = r.invoice_id
  left join public.services sv on sv.id = r.service_id
  left join public.profiles p on p.id = r.officer_id
  left join public.employees e on e.id = r.driver_id
  left join public.trucks t on t.id = r.truck_id
  where r.id = p_response_id
$$;

revoke all on function public.survey_response_detail(uuid) from public;
grant execute on function public.survey_response_detail(uuid) to authenticated;

-- ==================================================================================
-- 14. Clear the pilot data and start afresh
-- ==================================================================================
/* A pilot leaves behind invented customers, practice invoices and journals that would otherwise sit
   in the accounts for ever. This empties the system of them while leaving the setup in place, so
   the office does not have to rebuild the chart of accounts and re-invite every user.
--
   WHAT SURVIVES is listed in the keep-list below: logins and roles, company settings, numbering,
   the chart of accounts and posting rules, tax rates, payment and bank accounts, the service and
   cost catalogues, estimate and message templates, survey designs, stock locations, zones and the
   approval routing. Everything else goes - and that does include customers, trucks and employees,
   because during a pilot those are usually invented too.

   WHAT MAKES THIS SAFE TO RUN is not a warning on a screen. It is:
     * only a Super Admin may call it;
     * the exact phrase has to be typed, so it cannot be fired by a stray click or a script;
     * a table added in a later migration is cleared by default rather than quietly kept, because
       forgetting to add a new table to a clear-list is how "start afresh" leaves a surprise behind;
     * and before anything is truncated it checks that no table being kept points at a table being
       cleared. TRUNCATE ... CASCADE would silently empty a kept table in that case, so instead of
       risking it the whole thing stops and says which table is the problem.

   It is not undoable. The screen that calls it makes you export first. */
create or replace function public.reset_transaction_data(p_confirm text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  k_keep constant text[] := array[
    -- who can log in, and what they may do
    'roles', 'profiles', 'user_roles', 'zones', 'user_zones',
    -- how the company is set up
    'company_settings', 'document_sequences', 'list_options', 'task_types',
    -- the books
    'accounts', 'posting_rules', 'tax_rates', 'payment_methods', 'bank_accounts', 'fiscal_periods',
    -- what the company sells and what it costs
    'services', 'cost_items', 'estimate_templates', 'estimate_template_lines', 'stock_locations',
    -- the wording of messages and the design of surveys
    'notification_templates', 'surveys', 'survey_questions',
    -- who approves what
    'approval_routes', 'approval_handlers'
  ];
  v_clear text[];
  v_bad text;
  r record;
  v_rows bigint := 0;
  v_n bigint;
  v_counts jsonb := '{}'::jsonb;
begin
  perform public.require_role(array['super_admin']);

  if p_confirm is distinct from 'DELETE ALL DATA' then
    raise exception 'To clear the system, type DELETE ALL DATA exactly as it is written';
  end if;

  -- every ordinary table in public that is not on the keep-list
  select array_agg(c.relname::text order by c.relname) into v_clear
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r'
    and not (c.relname::text = any(k_keep))
    and c.relname::text not like 'pg_%';

  if v_clear is null or array_length(v_clear, 1) = 0 then
    return jsonb_build_object('cleared', 0, 'message', 'There was nothing to clear.');
  end if;

  /* The cascade guard. If something being kept has a foreign key into something being cleared,
     TRUNCATE CASCADE would empty the kept table too, without saying so. */
  select format('%s points at %s', kept.relname, cleared.relname) into v_bad
  from pg_constraint fk
  join pg_class kept on kept.oid = fk.conrelid
  join pg_class cleared on cleared.oid = fk.confrelid
  join pg_namespace nk on nk.oid = kept.relnamespace
  join pg_namespace nc on nc.oid = cleared.relnamespace
  where fk.contype = 'f'
    and nk.nspname = 'public' and nc.nspname = 'public'
    and kept.relname::text = any(k_keep)
    and cleared.relname::text = any(v_clear)
  limit 1;

  if v_bad is not null then
    raise exception 'Cannot clear the system safely: % , so clearing would empty a table that should be kept. Tell whoever maintains the system before trying again.', v_bad;
  end if;

  -- count first, so the answer can say what was actually removed
  foreach v_bad in array v_clear loop
    execute format('select count(*) from public.%I', v_bad) into v_n;
    if v_n > 0 then
      v_counts := v_counts || jsonb_build_object(v_bad, v_n);
      v_rows := v_rows + v_n;
    end if;
  end loop;

  execute format('truncate table %s restart identity cascade',
    (select string_agg(format('public.%I', t), ', ') from unnest(v_clear) t));

  -- numbering starts again from one, so the first real invoice is not INV-2026-00187
  delete from public.document_sequences where year <> 0;
  update public.document_sequences set last_value = 0 where year = 0;

  -- the customer statistics view is built from tables that are now empty
  refresh materialized view public.mv_customer_stats;

  return jsonb_build_object(
    'cleared_tables', array_length(v_clear, 1),
    'cleared_rows', v_rows,
    'per_table', v_counts,
    'kept', to_jsonb(k_keep),
    'message', 'Cleared ' || v_rows || ' record' || case when v_rows = 1 then '' else 's' end
      || ' from ' || array_length(v_clear, 1) || ' tables. Logins, settings, the chart of accounts'
      || ' and the catalogues are still here, and document numbering starts again from one.');
end $$;

revoke all on function public.reset_transaction_data(text) from public;
grant execute on function public.reset_transaction_data(text) to authenticated;

/* What the confirmation screen shows before anybody types the phrase: how much is about to go, so
   the decision is made against real numbers rather than a vague warning. */
create or replace function public.reset_preview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  perform public.require_role(array['super_admin']);
  select jsonb_build_object(
    'customers', (select count(*) from public.customers),
    'job_orders', (select count(*) from public.job_orders),
    'invoices', (select count(*) from public.invoices),
    'payments', (select count(*) from public.payments),
    'contracts', (select count(*) from public.contracts),
    'journal_entries', (select count(*) from public.journal_entries),
    'employees', (select count(*) from public.employees),
    'trucks', (select count(*) from public.trucks),
    'survey_responses', (select count(*) from public.survey_responses),
    'support_tickets', (select count(*) from public.support_tickets),
    'users_kept', (select count(*) from public.profiles),
    'services_kept', (select count(*) from public.services),
    'cost_items_kept', (select count(*) from public.cost_items),
    'accounts_kept', (select count(*) from public.accounts)
  ) into v;
  return v;
end $$;

revoke all on function public.reset_preview() from public;
grant execute on function public.reset_preview() to authenticated;
