-- 0041_campaigns_audiences.sql : sending something to a group of customers rather than one.
--
-- Changes 8 and 10 are the same job twice over - pick a group, send them something - so the picking
-- is written once here and used by both. A campaign sends a message; a targeted survey sends an
-- invitation. Everything else about them is shared.
--
-- CONSENT IS ENFORCED HERE, NOT ON THE SCREEN. Three rules, and no screen can get round them:
--   * anyone archived or blacklisted is never in an audience, whatever the filter says;
--   * sms_opt_in = false means no text, ever, campaign or notice - the customer said do not text me;
--   * marketing_consent is additionally required for anything marked as marketing.
-- A service notice ("the office is closed on Friday") is not marketing and goes to customers who
-- have not opted out of texts. An offer is, and goes only to those who agreed to hear from us.
--
-- WHO GOT WHAT IS FROZEN AT SEND. The recipients are written into campaign_recipients when the
-- campaign goes out, not worked out again later from the filter. Otherwise "who did we text about
-- the price rise?" would be answered by re-running a query against a customer list that has since
-- changed, which is no answer at all.

insert into public.document_sequences (doc_type, year, prefix, padding, per_year) values
  ('campaign', 0, 'CMP', 4, true)
on conflict (doc_type, year) do nothing;

-- ==================================================================================
-- Who the audience is
-- ==================================================================================
/* The filter is one jsonb object so the same shape can be saved on a campaign, passed from a
   screen, or handed to the survey sender. Every key is optional and an absent key means "do not
   narrow by this", so an empty object is every reachable customer.

   Keys:
     zone_ids         uuid[]   customers in these zones
     customer_type    text     'individual' | 'company'
     sources          text[]   how they came to us
     districts        text[]   district, matched case-insensitively
     tags             text[]   customers carrying ANY of these tags
     service_ids      uuid[]   customers who have had a job or contract for any of these services
     has_contract     bool     true = only customers with a live contract, false = only those without
     with_balance     bool     true = only customers who owe something
     only_overdue     bool     true = only customers with something past its due date
     registered_from  date     registered on or after
     registered_to    date     registered on or before
     customer_ids     uuid[]   an explicit list, for "send to these people" */
create or replace function public.resolve_audience(p_filter jsonb)
returns table (
  customer_id uuid, display_name text, phone text, email text,
  sms_opt_in boolean, marketing_consent boolean, balance numeric
)
language sql stable security definer set search_path = public as $$
  with f as (select coalesce(p_filter, '{}'::jsonb) as j),
  owed as (
    select i.customer_id,
           coalesce(sum(i.balance), 0) as balance,
           coalesce(sum(i.balance) filter (where i.due_date < current_date), 0) as overdue
    from public.invoices i
    where i.status not in ('draft','void') and i.balance > 0
    group by i.customer_id
  )
  select c.id, c.display_name,
         coalesce(nullif(c.phone, ''), nullif(c.company_phone, '')),
         coalesce(nullif(c.email, ''), nullif(c.company_email, '')),
         c.sms_opt_in, c.marketing_consent, coalesce(o.balance, 0)
  from public.customers c
  cross join f
  left join owed o on o.customer_id = c.id
  where c.archived_at is null
    and c.status <> 'blacklisted'
    and (f.j -> 'customer_ids' is null
         or c.id = any(array(select jsonb_array_elements_text(f.j -> 'customer_ids')::uuid)))
    and (f.j -> 'zone_ids' is null
         or c.zone_id = any(array(select jsonb_array_elements_text(f.j -> 'zone_ids')::uuid)))
    and (f.j ->> 'customer_type' is null or c.customer_type = f.j ->> 'customer_type')
    and (f.j -> 'sources' is null
         or c.source = any(array(select jsonb_array_elements_text(f.j -> 'sources'))))
    and (f.j -> 'districts' is null
         or lower(coalesce(c.district, '')) = any(array(
              select lower(x) from jsonb_array_elements_text(f.j -> 'districts') x)))
    and (f.j -> 'tags' is null
         or c.tags && array(select jsonb_array_elements_text(f.j -> 'tags')))
    and (f.j -> 'service_ids' is null or exists (
          select 1 from public.job_orders j
          join public.job_order_lines jl on jl.job_order_id = j.id
          where j.customer_id = c.id
            and jl.service_id = any(array(select jsonb_array_elements_text(f.j -> 'service_ids')::uuid))
          union all
          select 1 from public.contracts k
          where k.customer_id = c.id
            and k.service_id = any(array(select jsonb_array_elements_text(f.j -> 'service_ids')::uuid))))
    and (f.j ->> 'has_contract' is null
         or (f.j ->> 'has_contract')::boolean = exists (
              select 1 from public.contracts k
              where k.customer_id = c.id and k.status = 'active' and k.archived_at is null))
    and (f.j ->> 'with_balance' is null
         or not (f.j ->> 'with_balance')::boolean or coalesce(o.balance, 0) > 0)
    and (f.j ->> 'only_overdue' is null
         or not (f.j ->> 'only_overdue')::boolean or coalesce(o.overdue, 0) > 0)
    and (f.j ->> 'registered_from' is null or c.registered_on >= (f.j ->> 'registered_from')::date)
    and (f.j ->> 'registered_to' is null or c.registered_on <= (f.j ->> 'registered_to')::date)
  order by c.display_name
$$;

revoke all on function public.resolve_audience(jsonb) from public;
grant execute on function public.resolve_audience(jsonb) to authenticated;

/* What the screen shows before anybody presses send: how many match, how many can actually be
   reached, and - the number that matters - how many are dropped because they asked not to be
   contacted. Seeing "412 match, 180 will get it" before sending is what stops somebody assuming a
   campaign went to everyone. */
create or replace function public.preview_audience(p_filter jsonb, p_marketing boolean default false)
returns jsonb
language sql stable security definer set search_path = public as $$
  with a as (select * from public.resolve_audience(p_filter))
  select jsonb_build_object(
    'matched', (select count(*) from a),
    'sms_reachable', (select count(*) from a
      where phone is not null and sms_opt_in
        and (not p_marketing or marketing_consent)),
    'email_reachable', (select count(*) from a
      where email is not null and (not p_marketing or marketing_consent)),
    'no_phone', (select count(*) from a where phone is null),
    'no_email', (select count(*) from a where email is null),
    'opted_out_of_sms', (select count(*) from a where not sms_opt_in),
    'no_marketing_consent', (select count(*) from a where not marketing_consent),
    'total_owed', (select coalesce(sum(balance), 0) from a),
    'sample', (select coalesce(jsonb_agg(jsonb_build_object(
        'customer_id', customer_id, 'name', display_name, 'phone', phone, 'email', email,
        'sms_opt_in', sms_opt_in, 'marketing_consent', marketing_consent)), '[]'::jsonb)
      from (select * from a limit 25) s))
$$;

revoke all on function public.preview_audience(jsonb, boolean) from public;
grant execute on function public.preview_audience(jsonb, boolean) to authenticated;

-- ==================================================================================
-- Campaigns
-- ==================================================================================
create table if not exists public.campaigns (
  id uuid primary key default gen_random_uuid(),
  campaign_no text unique,
  name text not null,
  channel text not null default 'sms' check (channel in ('sms','email','both')),
  is_marketing boolean not null default true,
  subject text,
  body text not null,
  audience jsonb not null default '{}'::jsonb,
  status text not null default 'draft' check (status in ('draft','sending','sent','cancelled')),
  -- frozen at send, so the figures on an old campaign never move
  matched_count int,
  queued_count int,
  skipped_count int,
  sent_at timestamptz,
  sent_by uuid references public.profiles(id),
  created_by uuid references public.profiles(id) default public.current_profile_id(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  notes text
);
create index if not exists campaigns_status_idx on public.campaigns(status, created_at desc);

create table if not exists public.campaign_recipients (
  id uuid primary key default gen_random_uuid(),
  campaign_id uuid not null references public.campaigns(id) on delete cascade,
  customer_id uuid not null references public.customers(id),
  channel text not null check (channel in ('sms','email')),
  recipient text,                       -- the number or address as it was at the time
  notification_id uuid references public.notifications(id),
  skipped_reason text,                  -- null when it was queued
  created_at timestamptz not null default now(),
  unique (campaign_id, customer_id, channel)
);
create index if not exists campaign_recipients_campaign_idx on public.campaign_recipients(campaign_id);
create index if not exists campaign_recipients_customer_idx on public.campaign_recipients(customer_id);

/* A sent campaign is a record of what went out. Editing the words afterwards would make the log a
   lie about what the customer actually read. */
create or replace function public.trg_campaign_locked() returns trigger
language plpgsql as $$
begin
  if tg_op = 'DELETE' then
    if old.status in ('sending','sent') then
      raise exception 'A campaign that has gone out cannot be deleted. Its log is the record of what customers were told.';
    end if;
    return old;
  end if;
  if old.status in ('sending','sent')
     and (new.body is distinct from old.body or new.subject is distinct from old.subject
          or new.audience is distinct from old.audience or new.channel is distinct from old.channel) then
    raise exception 'This campaign has already gone out. Copy it into a new one instead of changing it.';
  end if;
  return new;
end $$;
drop trigger if exists trg_campaign_locked on public.campaigns;
create trigger trg_campaign_locked before update or delete on public.campaigns
  for each row execute function public.trg_campaign_locked();

drop trigger if exists trg_campaign_recipients_lock on public.campaign_recipients;
create trigger trg_campaign_recipients_lock before update or delete on public.campaign_recipients
  for each row execute function public.trg_no_update_delete();

-- --------------------------------------------------------------------------- write one
create or replace function public.save_campaign(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid := nullif(p ->> 'id', '')::uuid; v_status text;
begin
  perform public.require_role(array['manager','sales_exec','ops_officer']);

  if coalesce(btrim(p ->> 'name'), '') = '' then
    raise exception 'Give the campaign a name so you can find it again';
  end if;
  if coalesce(btrim(p ->> 'body'), '') = '' then
    raise exception 'Write the message first';
  end if;
  if coalesce(p ->> 'channel', 'sms') not in ('sms','email','both') then
    raise exception 'Choose SMS, email, or both';
  end if;

  if v_id is null then
    insert into public.campaigns (campaign_no, name, channel, is_marketing, subject, body, audience, notes)
    values (public.next_doc_no('campaign', current_date),
      btrim(p ->> 'name'), coalesce(p ->> 'channel', 'sms'),
      coalesce((p ->> 'is_marketing')::boolean, true),
      nullif(btrim(coalesce(p ->> 'subject', '')), ''),
      btrim(p ->> 'body'), coalesce(p -> 'audience', '{}'::jsonb),
      nullif(btrim(coalesce(p ->> 'notes', '')), ''))
    returning id into v_id;
  else
    select status into v_status from public.campaigns where id = v_id;
    if v_status is null then raise exception 'That campaign no longer exists'; end if;
    if v_status <> 'draft' then
      raise exception 'This campaign is already %. Copy it into a new one instead of changing it.', v_status;
    end if;
    update public.campaigns set
      name = btrim(p ->> 'name'),
      channel = coalesce(p ->> 'channel', 'sms'),
      is_marketing = coalesce((p ->> 'is_marketing')::boolean, true),
      subject = nullif(btrim(coalesce(p ->> 'subject', '')), ''),
      body = btrim(p ->> 'body'),
      audience = coalesce(p -> 'audience', '{}'::jsonb),
      notes = nullif(btrim(coalesce(p ->> 'notes', '')), ''),
      updated_at = now()
    where id = v_id;
  end if;

  return v_id;
end $$;

revoke all on function public.save_campaign(jsonb) from public;
grant execute on function public.save_campaign(jsonb) to authenticated;

-- --------------------------------------------------------------------------- send one
/* Sending is a manager's decision, not a sales executive's: it costs money per message and it
   cannot be taken back once the provider has it.

   p_expected_count is the number the screen showed the person before they pressed send. If the
   audience has moved since - somebody added forty customers, or a filter was edited in another
   tab - the send is refused rather than going to a list nobody has seen. Pass null to skip that
   check, which the tests do.

   Nothing is handed to a provider here. Each message is queued into notifications and the existing
   outbox worker sends it at its own pace, so a campaign to six hundred customers cannot tie up a
   request or half-send and leave no record of where it got to. */
create or replace function public.send_campaign(p_campaign_id uuid, p_expected_count int default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c public.campaigns;
  r record;
  v_company text;
  v_subject text;
  v_queued int := 0;
  v_skipped int := 0;
  v_matched int := 0;
  v_note uuid;
  v_to text;
  v_reason text;
begin
  perform public.require_role(array['manager']);

  select * into c from public.campaigns where id = p_campaign_id for update;
  if c.id is null then raise exception 'That campaign no longer exists'; end if;
  if c.status <> 'draft' then
    raise exception 'This campaign is already %', c.status;
  end if;

  select count(*) into v_matched from public.resolve_audience(c.audience);
  if v_matched = 0 then
    raise exception 'Nobody matches this audience, so there is nothing to send';
  end if;
  if p_expected_count is not null and p_expected_count <> v_matched then
    raise exception 'The audience has changed since you checked it: % customers now, not %. Look at it again before sending.',
      v_matched, p_expected_count;
  end if;

  select company_name into v_company from public.company_settings where id = 1;
  v_subject := coalesce(c.subject, 'A message from ' || coalesce(v_company, 'us'));

  update public.campaigns set status = 'sending', sent_at = now(),
    sent_by = public.current_profile_id(), matched_count = v_matched, updated_at = now()
  where id = c.id;

  for r in select * from public.resolve_audience(c.audience) loop
    -- SMS
    if c.channel in ('sms','both') then
      v_reason := case
        when r.phone is null then 'no phone number'
        when not r.sms_opt_in then 'asked not to be texted'
        when c.is_marketing and not r.marketing_consent then 'has not agreed to marketing'
        else null end;

      if v_reason is null then
        insert into public.notifications (event_code, channel, recipient_name, recipient_phone,
          recipient_type, customer_id, body, related_type, related_id, is_marketing, profile_id)
        values ('campaign', 'sms', r.display_name, public.normalize_phone(r.phone), 'customer',
          r.customer_id,
          public.render_template(c.body, jsonb_build_object(
            'customer_name', coalesce(r.display_name, 'customer'),
            'company_name', coalesce(v_company, ''),
            'balance', public.money_text(r.balance))),
          'campaign', c.id, c.is_marketing, public.current_profile_id())
        returning id into v_note;
        v_queued := v_queued + 1;
      else
        v_note := null;
        v_skipped := v_skipped + 1;
      end if;

      insert into public.campaign_recipients (campaign_id, customer_id, channel, recipient,
        notification_id, skipped_reason)
      values (c.id, r.customer_id, 'sms', r.phone, v_note, v_reason)
      on conflict (campaign_id, customer_id, channel) do nothing;
    end if;

    -- email
    if c.channel in ('email','both') then
      v_reason := case
        when r.email is null then 'no email address'
        when c.is_marketing and not r.marketing_consent then 'has not agreed to marketing'
        else null end;

      if v_reason is null then
        insert into public.notifications (event_code, channel, recipient_name, recipient_email,
          recipient_type, customer_id, subject, body, related_type, related_id, is_marketing, profile_id)
        values ('campaign', 'email', r.display_name, lower(r.email), 'customer', r.customer_id,
          public.render_template(v_subject, jsonb_build_object(
            'customer_name', coalesce(r.display_name, 'customer'),
            'company_name', coalesce(v_company, ''))),
          public.render_template(c.body, jsonb_build_object(
            'customer_name', coalesce(r.display_name, 'customer'),
            'company_name', coalesce(v_company, ''),
            'balance', public.money_text(r.balance))),
          'campaign', c.id, c.is_marketing, public.current_profile_id())
        returning id into v_note;
        v_queued := v_queued + 1;
      else
        v_note := null;
        v_skipped := v_skipped + 1;
      end if;

      insert into public.campaign_recipients (campaign_id, customer_id, channel, recipient,
        notification_id, skipped_reason)
      values (c.id, r.customer_id, 'email', r.email, v_note, v_reason)
      on conflict (campaign_id, customer_id, channel) do nothing;
    end if;
  end loop;

  update public.campaigns
  set status = 'sent', queued_count = v_queued, skipped_count = v_skipped, updated_at = now()
  where id = c.id;

  perform public.notify_role('manager',
    'Campaign sent: ' || c.name,
    v_queued || ' queued, ' || v_skipped || ' skipped', '/campaigns/' || c.id, 'info',
    'campaign-' || c.id);

  return jsonb_build_object('matched', v_matched, 'queued', v_queued, 'skipped', v_skipped,
    'message', v_queued || ' message' || case when v_queued = 1 then '' else 's' end || ' queued'
      || case when v_skipped > 0
              then ', ' || v_skipped || ' skipped because they cannot or asked not to be contacted'
              else '' end);
end $$;

revoke all on function public.send_campaign(uuid, int) from public;
grant execute on function public.send_campaign(uuid, int) to authenticated;

create or replace function public.cancel_campaign(p_campaign_id uuid, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
declare v_status text;
begin
  perform public.require_role(array['manager','sales_exec','ops_officer']);
  select status into v_status from public.campaigns where id = p_campaign_id;
  if v_status is null then raise exception 'That campaign no longer exists'; end if;
  if v_status <> 'draft' then
    raise exception 'Only a draft can be cancelled. This one is already %.', v_status;
  end if;
  update public.campaigns
  set status = 'cancelled', notes = coalesce(nullif(btrim(coalesce(p_reason, '')), ''), notes),
      updated_at = now()
  where id = p_campaign_id;
end $$;

revoke all on function public.cancel_campaign(uuid, text) from public;
grant execute on function public.cancel_campaign(uuid, text) to authenticated;

/* How a campaign actually landed, read from the notifications it queued rather than from a counter
   kept here - so a message that failed at the provider shows as failed, not as sent. */
create or replace function public.campaign_results(p_campaign_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'queued', (select count(*) from public.campaign_recipients cr
               join public.notifications n on n.id = cr.notification_id
               where cr.campaign_id = p_campaign_id and n.status = 'queued'),
    'sent', (select count(*) from public.campaign_recipients cr
             join public.notifications n on n.id = cr.notification_id
             where cr.campaign_id = p_campaign_id and n.status = 'sent'),
    'failed', (select count(*) from public.campaign_recipients cr
               join public.notifications n on n.id = cr.notification_id
               where cr.campaign_id = p_campaign_id and n.status = 'failed'),
    'skipped', (select count(*) from public.campaign_recipients
                where campaign_id = p_campaign_id and skipped_reason is not null),
    'cost', (select coalesce(sum(n.cost), 0) from public.campaign_recipients cr
             join public.notifications n on n.id = cr.notification_id
             where cr.campaign_id = p_campaign_id),
    'skipped_why', (select coalesce(jsonb_object_agg(skipped_reason, n), '{}'::jsonb)
      from (select skipped_reason, count(*) as n from public.campaign_recipients
            where campaign_id = p_campaign_id and skipped_reason is not null
            group by skipped_reason) s))
$$;

revoke all on function public.campaign_results(uuid) from public;
grant execute on function public.campaign_results(uuid) to authenticated;

-- ==================================================================================
-- Targeted surveys (change 10)
-- ==================================================================================
/* The same audience, sent a survey instead of a message.

   A survey invitation is not marketing: it is asking an existing customer about work already done
   for them, so marketing_consent is not required. sms_opt_in still is, because that is the customer
   saying do not text me and it does not have an exception.

   Somebody already holding a live invitation to the same survey is skipped rather than sent a
   second link - two links to one survey is how you get one reply and one confused customer. */
create or replace function public.send_survey_to_audience(
  p_survey_id uuid, p_filter jsonb, p_expected_count int default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s public.surveys;
  cs public.company_settings;
  r record;
  v_inv uuid;
  v_matched int := 0;
  v_sent int := 0;
  v_skipped int := 0;
  v_link text;
begin
  perform public.require_role(array['manager','ops_officer','sales_exec']);

  select * into s from public.surveys where id = p_survey_id;
  if s.id is null then raise exception 'That survey no longer exists'; end if;
  if not s.active or s.archived_at is not null then
    raise exception 'That survey is not active, so it cannot be sent out';
  end if;

  cs := public.app_settings();

  select count(*) into v_matched from public.resolve_audience(p_filter);
  if v_matched = 0 then
    raise exception 'Nobody matches this audience, so there is nobody to send the survey to';
  end if;
  if p_expected_count is not null and p_expected_count <> v_matched then
    raise exception 'The audience has changed since you checked it: % customers now, not %. Look at it again before sending.',
      v_matched, p_expected_count;
  end if;

  for r in select * from public.resolve_audience(p_filter) loop
    if r.phone is null or not r.sms_opt_in then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    -- already holding a live invitation to this survey
    if exists (select 1 from public.survey_invitations si
               where si.customer_id = r.customer_id and si.survey_id = p_survey_id
                 and si.status = 'sent' and si.expires_at > now()) then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    insert into public.survey_invitations (survey_id, customer_id, expires_at)
    values (p_survey_id, r.customer_id,
            now() + make_interval(days => coalesce(cs.survey_expiry_days, 30)))
    returning id into v_inv;

    v_link := public.survey_link(v_inv);

    perform public.queue_notification('survey_invite', 'sms', r.display_name, r.phone, null,
      jsonb_build_object('survey_title', s.name, 'survey_link', v_link),
      r.customer_id, null, 'customer', 'survey_invitation', v_inv,
      'surveyinvite-' || v_inv);

    v_sent := v_sent + 1;
  end loop;

  return jsonb_build_object('matched', v_matched, 'sent', v_sent, 'skipped', v_skipped,
    'message', v_sent || ' invitation' || case when v_sent = 1 then '' else 's' end || ' sent'
      || case when v_skipped > 0
              then ', ' || v_skipped || ' skipped (no number, opted out, or already asked)'
              else '' end);
end $$;

revoke all on function public.send_survey_to_audience(uuid, jsonb, int) from public;
grant execute on function public.send_survey_to_audience(uuid, jsonb, int) to authenticated;

insert into public.notification_templates (event_code, channel, name, body, is_marketing, active) values
  ('survey_invite', 'sms', 'Survey invitation',
   'Dear {customer_name}, please tell us how we are doing - it takes a minute: {survey_link} Thank you, {company_name}',
   false, true),
  ('campaign', 'sms', 'Campaign (wording comes from the campaign itself)',
   '{customer_name}', true, true),
  ('campaign', 'email', 'Campaign (wording comes from the campaign itself)',
   '{customer_name}', true, true)
on conflict (event_code, channel) do nothing;

-- -------------------------------------------------------------------------------------- RLS
do $$
declare
  CMP_VIEW text := public._r('manager,ops_officer,sales_exec,accountant,executive');
  CMP_WRITE text := public._r('manager,ops_officer,sales_exec');
begin
  perform public._apply_rls('campaigns', CMP_VIEW, CMP_WRITE, CMP_WRITE, public._r('manager'));
  perform public._apply_rls('campaign_recipients',
    'exists (select 1 from public.campaigns c where c.id = campaign_id)', null, null, null);
end $$;

grant select, insert, update, delete on public.campaigns to authenticated;
grant select on public.campaign_recipients to authenticated;
