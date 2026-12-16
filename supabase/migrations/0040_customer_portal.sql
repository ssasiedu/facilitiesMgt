-- 0040_customer_portal.sql : the customer portal - invoices, statements, surveys and support
-- tickets, with a one-time code sent to the customer's own phone standing in for a password.
--
-- THE SHAPE OF IT. This is the first door in the system for somebody who does not work here, so the
-- browser gets no database access at all: the portal Edge Function holds the service key, and these
-- functions are granted to service_role only. The pattern is the same one the public invoice and
-- survey links already use; this does not open a second route in.
--
-- WHAT IS STORED. Never the code and never the session token - only a hash of each, salted with the
-- phone number and peppered with a secret that lives in the Edge Function, not in the database. A
-- six-digit code is a space of a million, which is nothing to grind through offline, so a bare hash
-- in a leaked table would be as good as plaintext. With the pepper, the table on its own is useless.
--
-- WHO CAN GET IN. Only a phone number already on a customer record - as the customer's own number,
-- their company number, or a named contact. There is no sign-up, so the portal can only ever reach
-- people the office already put in the system.

insert into public.document_sequences (doc_type, year, prefix, padding, per_year) values
  ('ticket', 0, 'TKT', 5, true)
on conflict (doc_type, year) do nothing;

/* Turning the portal off has to be possible without a deploy: if a number is wrong, or codes are
   going astray, somebody needs to be able to shut the door from Settings. */
alter table public.company_settings
  add column if not exists customer_portal_enabled boolean not null default true;

-- ------------------------------------------------------------------------------ the one-time code
create table if not exists public.portal_otps (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.customers(id) on delete cascade,
  phone text not null,
  code_hash text not null,
  expires_at timestamptz not null,
  attempts int not null default 0,
  consumed_at timestamptz,
  requested_ip text,
  created_at timestamptz not null default now()
);
create index if not exists portal_otps_phone_idx on public.portal_otps(phone, created_at desc);
create index if not exists portal_otps_live_idx on public.portal_otps(phone)
  where consumed_at is null;

-- ------------------------------------------------------------------------------- the session
create table if not exists public.portal_sessions (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.customers(id) on delete cascade,
  token_hash text not null unique,
  phone text,
  user_agent text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '14 days'),
  revoked_at timestamptz
);
create index if not exists portal_sessions_customer_idx on public.portal_sessions(customer_id);
create index if not exists portal_sessions_live_idx on public.portal_sessions(expires_at)
  where revoked_at is null;

-- -------------------------------------------------------------------------------- support tickets
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  ticket_no text unique,
  customer_id uuid not null references public.customers(id),
  subject text not null,
  category text not null default 'other' check (category in
    ('service_quality','missed_visit','billing','request_quote','complaint','other')),
  priority text not null default 'normal' check (priority in ('low','normal','high','urgent')),
  status text not null default 'open' check (status in ('open','in_progress','waiting_customer','resolved','closed')),
  raised_via text not null default 'portal' check (raised_via in ('portal','staff','phone','email')),
  contact_name text,
  contact_phone text,
  job_order_id uuid references public.job_orders(id),
  contract_id uuid references public.contracts(id),
  invoice_id uuid references public.invoices(id),
  assigned_to uuid references public.profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  first_replied_at timestamptz,
  resolved_at timestamptz,
  closed_at timestamptz
);
create index if not exists support_tickets_customer_idx on public.support_tickets(customer_id, created_at desc);
create index if not exists support_tickets_status_idx on public.support_tickets(status);
create index if not exists support_tickets_assigned_idx on public.support_tickets(assigned_to)
  where status in ('open','in_progress','waiting_customer');

create table if not exists public.ticket_messages (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references public.support_tickets(id) on delete cascade,
  body text not null,
  from_customer boolean not null default false,
  author_profile_id uuid references public.profiles(id),
  internal boolean not null default false,   -- a staff note the customer never sees
  created_at timestamptz not null default now(),
  -- a message is either from the customer or from a member of staff, never both and never neither
  constraint ticket_messages_author check (
    (from_customer and author_profile_id is null and not internal)
    or (not from_customer and author_profile_id is not null)
  )
);
create index if not exists ticket_messages_ticket_idx on public.ticket_messages(ticket_id, created_at);

-- A customer's own words are not edited by the office.
create or replace function public.trg_ticket_message_locked() returns trigger
language plpgsql as $$
begin
  if old.from_customer then
    raise exception 'A message from the customer is a record of what they said and cannot be changed';
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists trg_ticket_message_locked on public.ticket_messages;
create trigger trg_ticket_message_locked before update or delete on public.ticket_messages
  for each row execute function public.trg_ticket_message_locked();

-- =====================================================================================
-- Portal functions. Every one of these is called by the Edge Function holding the service
-- key and by nothing else, so each ends with a grant to service_role and nobody else.
-- =====================================================================================

-- ---------------------------------------------------------------- find the customer by phone
/* A customer may be reached on their own number, their company number or through a named contact,
   so all three are searched. The office sometimes puts the same number on two records; the most
   recently active customer wins, because that is the one the caller is most likely asking about. */
create or replace function public.portal_customer_by_phone(p_phone text)
returns table (customer_id uuid, display_name text, phone text)
language sql stable security definer set search_path = public as $$
  select c.id, c.display_name, p_phone
  from public.customers c
  where c.archived_at is null
    and (c.phone = p_phone or c.company_phone = p_phone or c.alt_phone = p_phone
         or exists (select 1 from public.customer_contacts cc
                    where cc.customer_id = c.id and cc.phone = p_phone))
  order by c.updated_at desc nulls last
  limit 1
$$;

revoke all on function public.portal_customer_by_phone(text) from public;
grant execute on function public.portal_customer_by_phone(text) to service_role;

-- ------------------------------------------------------------------------- ask for a code
/* The Edge Function generates and hashes the code, so the plaintext never reaches the database at
   all. This records the hash and enforces the limits.

   The answer says whether a code should be sent, never whether the number is on file: the Edge
   Function replies the same way either way, so the portal cannot be used to find out who is a
   customer. The rate limits are per phone, so somebody else's number cannot be flooded with codes
   by a stranger pressing the button. */
create or replace function public.portal_start_otp(
  p_phone text, p_code_hash text, p_expires_minutes int default 10, p_ip text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_customer uuid;
  v_name text;
  v_recent int;
  v_today int;
  v_enabled boolean;
begin
  select customer_portal_enabled into v_enabled from public.company_settings where id = 1;
  if not coalesce(v_enabled, false) then
    return jsonb_build_object('send', false, 'reason', 'portal_disabled');
  end if;

  if p_phone !~ '^233[0-9]{9}$' then
    return jsonb_build_object('send', false, 'reason', 'bad_phone');
  end if;

  select customer_id, display_name into v_customer, v_name
  from public.portal_customer_by_phone(p_phone);

  if v_customer is null then
    return jsonb_build_object('send', false, 'reason', 'no_customer');
  end if;

  select count(*) into v_recent from public.portal_otps
  where phone = p_phone and created_at > now() - interval '15 minutes';
  if v_recent >= 3 then
    return jsonb_build_object('send', false, 'reason', 'too_many_recent');
  end if;

  select count(*) into v_today from public.portal_otps
  where phone = p_phone and created_at > now() - interval '24 hours';
  if v_today >= 10 then
    return jsonb_build_object('send', false, 'reason', 'too_many_today');
  end if;

  -- asking for a new code retires any code still outstanding, so only the newest one works
  update public.portal_otps set consumed_at = now()
  where phone = p_phone and consumed_at is null;

  insert into public.portal_otps (customer_id, phone, code_hash, expires_at, requested_ip)
  values (v_customer, p_phone, p_code_hash,
          now() + make_interval(mins => greatest(coalesce(p_expires_minutes, 10), 1)), p_ip);

  return jsonb_build_object('send', true, 'customer_id', v_customer, 'customer_name', v_name);
end $$;

revoke all on function public.portal_start_otp(text, text, int, text) from public;
grant execute on function public.portal_start_otp(text, text, int, text) to service_role;

-- --------------------------------------------------------------------------- check the code
/* A wrong code is counted against the code, not against the phone, so somebody mistyping their own
   code five times is locked out of that code and can simply ask for another - while an attacker
   guessing gets five tries per code and the rate limit above caps how many codes they can cause.

   The session token is also generated and hashed by the Edge Function; this only ever sees hashes. */
create or replace function public.portal_verify_otp(
  p_phone text, p_code_hash text, p_token_hash text, p_user_agent text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  o public.portal_otps;
  v_name text;
  v_session uuid;
begin
  select * into o from public.portal_otps
  where phone = p_phone and consumed_at is null
  order by created_at desc limit 1
  for update;

  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_code');
  end if;
  if o.expires_at < now() then
    update public.portal_otps set consumed_at = now() where id = o.id;
    return jsonb_build_object('ok', false, 'reason', 'expired');
  end if;
  if o.attempts >= 5 then
    update public.portal_otps set consumed_at = now() where id = o.id;
    return jsonb_build_object('ok', false, 'reason', 'too_many_attempts');
  end if;

  if o.code_hash <> p_code_hash then
    /* The code dies on the fifth wrong try, not on the sixth touch of it. Leaving it alive but
       unusable would mean a code that still looks live in the table is not, which is the kind of
       difference somebody later reads the wrong way. */
    update public.portal_otps
    set attempts = attempts + 1,
        consumed_at = case when attempts + 1 >= 5 then now() else consumed_at end
    where id = o.id;
    return jsonb_build_object('ok', false, 'reason', 'wrong_code',
      'tries_left', greatest(5 - (o.attempts + 1), 0));
  end if;

  update public.portal_otps set consumed_at = now() where id = o.id;

  -- signing in again does not end the session on another device; signing out does
  insert into public.portal_sessions (customer_id, token_hash, phone, user_agent)
  values (o.customer_id, p_token_hash, p_phone, left(coalesce(p_user_agent, ''), 300))
  returning id into v_session;

  select display_name into v_name from public.customers where id = o.customer_id;

  return jsonb_build_object('ok', true, 'customer_id', o.customer_id,
    'customer_name', v_name, 'session_id', v_session);
end $$;

revoke all on function public.portal_verify_otp(text, text, text, text) from public;
grant execute on function public.portal_verify_otp(text, text, text, text) to service_role;

-- ------------------------------------------------------------------------ who is this session
/* Every portal read goes through here first. It raises rather than returning null, so a function
   that forgets to check cannot quietly serve somebody else's invoices. */
create or replace function public.portal_session_customer(p_token_hash text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_customer uuid; v_enabled boolean;
begin
  select customer_portal_enabled into v_enabled from public.company_settings where id = 1;
  if not coalesce(v_enabled, false) then
    raise exception 'The customer portal is switched off';
  end if;

  update public.portal_sessions
  set last_seen_at = now()
  where token_hash = p_token_hash and revoked_at is null and expires_at > now()
  returning customer_id into v_customer;

  if v_customer is null then
    raise exception 'Your session has ended. Please sign in again.';
  end if;
  return v_customer;
end $$;

revoke all on function public.portal_session_customer(text) from public;
grant execute on function public.portal_session_customer(text) to service_role;

create or replace function public.portal_sign_out(p_token_hash text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.portal_sessions set revoked_at = now()
  where token_hash = p_token_hash and revoked_at is null;
end $$;

revoke all on function public.portal_sign_out(text) from public;
grant execute on function public.portal_sign_out(text) to service_role;

-- -------------------------------------------------------------------------------- what they see
create or replace function public.portal_overview(p_token_hash text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_customer uuid := public.portal_session_customer(p_token_hash);
  v_name text; v_code text;
  v_balance numeric; v_overdue numeric; v_open int; v_surveys int; v_tickets int;
begin
  select display_name, customer_code into v_name, v_code
  from public.customers where id = v_customer;

  select coalesce(sum(balance), 0),
         coalesce(sum(balance) filter (where due_date < current_date), 0),
         count(*) filter (where balance > 0)
  into v_balance, v_overdue, v_open
  from public.invoices
  where customer_id = v_customer and status not in ('draft','void');

  select count(*) into v_surveys from public.survey_invitations
  where customer_id = v_customer and status = 'sent' and expires_at > now();

  select count(*) into v_tickets from public.support_tickets
  where customer_id = v_customer and status in ('open','in_progress','waiting_customer');

  return jsonb_build_object(
    'customer_name', v_name, 'customer_code', v_code,
    'balance', v_balance, 'overdue', v_overdue,
    'open_invoices', v_open, 'surveys_waiting', v_surveys, 'open_tickets', v_tickets);
end $$;

revoke all on function public.portal_overview(text) from public;
grant execute on function public.portal_overview(text) to service_role;

/* Drafts and voided invoices are left out: a draft is not yet a claim on the customer, and showing
   one would be asking for money the office has not actually asked for. The public token comes back
   so the portal can link straight to the printable invoice the customer may already have been sent. */
create or replace function public.portal_invoices(p_token_hash text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_customer uuid := public.portal_session_customer(p_token_hash);
begin
  return coalesce((
    select jsonb_agg(x order by x ->> 'issue_date' desc)
    from (
      select jsonb_build_object(
        'id', i.id, 'invoice_no', i.invoice_no, 'status', i.status,
        'issue_date', i.issue_date, 'due_date', i.due_date,
        'total', i.total, 'amount_paid', i.amount_paid, 'balance', i.balance,
        'public_token', i.public_token,
        'overdue', (i.balance > 0 and i.due_date < current_date),
        'description', coalesce(
          (select string_agg(l.description, ', ' order by l.sort_order)
           from (select description, sort_order from public.invoice_lines
                 where invoice_id = i.id order by sort_order limit 3) l), '')
      ) as x
      from public.invoices i
      where i.customer_id = v_customer and i.status not in ('draft','void')
      order by i.issue_date desc, i.invoice_no desc
      limit 200
    ) s
  ), '[]'::jsonb);
end $$;

revoke all on function public.portal_invoices(text) from public;
grant execute on function public.portal_invoices(text) to service_role;

create or replace function public.portal_statement(
  p_token_hash text, p_from date default null, p_to date default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_customer uuid := public.portal_session_customer(p_token_hash);
  v_from date := coalesce(p_from, current_date - 180);
  v_to date := coalesce(p_to, current_date);
begin
  return jsonb_build_object(
    'from', v_from, 'to', v_to,
    'lines', coalesce((
      select jsonb_agg(jsonb_build_object(
        'txn_date', s.txn_date, 'doc_type', s.doc_type, 'doc_no', s.doc_no,
        'description', s.description, 'debit', s.debit, 'credit', s.credit, 'balance', s.balance))
      from public.rpt_customer_statement(v_customer, v_from, v_to) s
    ), '[]'::jsonb));
end $$;

revoke all on function public.portal_statement(text, date, date) from public;
grant execute on function public.portal_statement(text, date, date) to service_role;

/* Surveys the customer has been invited to and not yet answered. The portal links to the same
   public survey page the SMS links to, so a survey answered from either place is the same answer. */
create or replace function public.portal_surveys(p_token_hash text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_customer uuid := public.portal_session_customer(p_token_hash);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'token', si.token, 'survey_title', s.title, 'sent_at', si.sent_at,
      'expires_at', si.expires_at, 'status', si.status,
      'job_no', j.job_no, 'invoice_no', i.invoice_no)
      order by si.sent_at desc)
    from public.survey_invitations si
    join public.surveys s on s.id = si.survey_id
    left join public.job_orders j on j.id = si.job_order_id
    left join public.invoices i on i.id = si.invoice_id
    where si.customer_id = v_customer and si.status = 'sent' and si.expires_at > now()
  ), '[]'::jsonb);
end $$;

revoke all on function public.portal_surveys(text) from public;
grant execute on function public.portal_surveys(text) to service_role;

-- --------------------------------------------------------------------------- support tickets
/* Raising a ticket tells the operations officers in the app straight away. It does not text them:
   a complaint is not an emergency, and a text for every ticket would train people to ignore texts.
   The reply the customer gets is what closes the loop, and that is a person's job. */
create or replace function public.portal_create_ticket(
  p_token_hash text, p_subject text, p_body text,
  p_category text default 'other', p_contact_name text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_customer uuid := public.portal_session_customer(p_token_hash);
  v_ticket uuid; v_no text; v_name text; v_phone text; v_open int;
begin
  if coalesce(btrim(p_subject), '') = '' then
    raise exception 'Give the message a subject so we know what it is about';
  end if;
  if length(btrim(coalesce(p_body, ''))) < 10 then
    raise exception 'Please describe the problem in a sentence or two';
  end if;

  -- a customer with a pile of open tickets is usually a stuck form, not ten problems
  select count(*) into v_open from public.support_tickets
  where customer_id = v_customer and status in ('open','in_progress','waiting_customer');
  if v_open >= 10 then
    raise exception 'You already have ten messages open with us. We will reply to those first.';
  end if;

  select display_name, coalesce(phone, company_phone) into v_name, v_phone
  from public.customers where id = v_customer;

  /* Reply to the number they actually signed in with - which for a company is often a named
     contact rather than the switchboard on the customer record. */
  select coalesce(ps.phone, v_phone) into v_phone from public.portal_sessions ps
  where ps.token_hash = p_token_hash limit 1;

  v_no := public.next_doc_no('ticket', current_date);

  insert into public.support_tickets (ticket_no, customer_id, subject, category,
    raised_via, contact_name, contact_phone)
  values (v_no, v_customer, btrim(p_subject),
    case when p_category in ('service_quality','missed_visit','billing','request_quote','complaint','other')
         then p_category else 'other' end,
    'portal', nullif(btrim(coalesce(p_contact_name, '')), ''), v_phone)
  returning id into v_ticket;

  insert into public.ticket_messages (ticket_id, body, from_customer)
  values (v_ticket, btrim(p_body), true);

  perform public.notify_role('ops_officer',
    'New message from ' || coalesce(v_name, 'a customer'),
    btrim(p_subject), '/support/' || v_ticket, 'warning');
  perform public.notify_role('manager',
    'New message from ' || coalesce(v_name, 'a customer'),
    btrim(p_subject), '/support/' || v_ticket, 'info');

  return jsonb_build_object('ticket_id', v_ticket, 'ticket_no', v_no);
end $$;

revoke all on function public.portal_create_ticket(text, text, text, text, text) from public;
grant execute on function public.portal_create_ticket(text, text, text, text, text) to service_role;

create or replace function public.portal_tickets(p_token_hash text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_customer uuid := public.portal_session_customer(p_token_hash);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', t.id, 'ticket_no', t.ticket_no, 'subject', t.subject, 'category', t.category,
      'status', t.status, 'created_at', t.created_at, 'updated_at', t.updated_at,
      'messages', coalesce((
        select jsonb_agg(jsonb_build_object(
          'body', m.body, 'from_customer', m.from_customer, 'created_at', m.created_at,
          'author', case when m.from_customer then null
                         else coalesce((select full_name from public.profiles where id = m.author_profile_id), 'Our team') end)
          order by m.created_at)
        from public.ticket_messages m
        where m.ticket_id = t.id and not m.internal
      ), '[]'::jsonb))
      order by t.created_at desc)
    from public.support_tickets t
    where t.customer_id = v_customer
  ), '[]'::jsonb);
end $$;

revoke all on function public.portal_tickets(text) from public;
grant execute on function public.portal_tickets(text) to service_role;

create or replace function public.portal_reply_ticket(
  p_token_hash text, p_ticket_id uuid, p_body text
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_customer uuid := public.portal_session_customer(p_token_hash);
  t public.support_tickets; v_name text;
begin
  if length(btrim(coalesce(p_body, ''))) < 2 then
    raise exception 'Write a reply first';
  end if;

  select * into t from public.support_tickets where id = p_ticket_id;
  if t.id is null or t.customer_id <> v_customer then
    raise exception 'That message is not one of yours';
  end if;
  if t.status = 'closed' then
    raise exception 'This message has been closed. Start a new one and we will pick it up.';
  end if;

  insert into public.ticket_messages (ticket_id, body, from_customer)
  values (t.id, btrim(p_body), true);

  -- a customer replying puts the ball back in the office's court
  update public.support_tickets
  set status = case when status in ('resolved','waiting_customer') then 'open' else status end,
      updated_at = now()
  where id = t.id;

  select display_name into v_name from public.customers where id = v_customer;

  if t.assigned_to is not null then
    perform public.notify_profile(t.assigned_to,
      'Reply on ' || t.ticket_no, coalesce(v_name, 'The customer') || ' has written back',
      '/support/' || t.id, 'warning');
  else
    perform public.notify_role('ops_officer',
      'Reply on ' || t.ticket_no, coalesce(v_name, 'The customer') || ' has written back',
      '/support/' || t.id, 'warning');
  end if;

  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.portal_reply_ticket(text, uuid, text) from public;
grant execute on function public.portal_reply_ticket(text, uuid, text) to service_role;

-- =====================================================================================
-- The staff side of a ticket
-- =====================================================================================
create or replace function public.reply_to_ticket(
  p_ticket_id uuid, p_body text, p_internal boolean default false, p_notify boolean default true
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  t public.support_tickets; v_me uuid; v_company text; v_who text;
begin
  perform public.require_role(array['manager','ops_officer','sales_exec','accountant']);
  v_me := public.current_profile_id();

  select * into t from public.support_tickets where id = p_ticket_id for update;
  if t.id is null then raise exception 'That ticket no longer exists'; end if;
  if coalesce(btrim(p_body), '') = '' then raise exception 'Write something first'; end if;

  insert into public.ticket_messages (ticket_id, body, from_customer, author_profile_id, internal)
  values (t.id, btrim(p_body), false, v_me, coalesce(p_internal, false));

  update public.support_tickets
  set status = case
        when coalesce(p_internal, false) then status
        when status = 'open' then 'in_progress'
        else status end,
      first_replied_at = case
        when coalesce(p_internal, false) then first_replied_at
        else coalesce(first_replied_at, now()) end,
      assigned_to = coalesce(assigned_to, v_me),
      updated_at = now()
  where id = t.id;

  /* The customer is told a reply is waiting, not sent the reply itself: the portal is where it
     lives, and a complaint answered by text ends up half in one place and half in another.
     Queued through queue_notification so the office can edit the wording in Settings. */
  if coalesce(p_notify, true) and not coalesce(p_internal, false) and t.contact_phone is not null then
    select display_name into v_who from public.customers where id = t.customer_id;
    select rtrim(public_app_url, '/') into v_company from public.company_settings where id = 1;
    perform public.queue_notification('ticket_reply', 'sms', v_who, t.contact_phone, null,
      jsonb_build_object('doc_no', t.ticket_no, 'link', v_company || '/portal'),
      t.customer_id, null, 'customer', 'support_ticket', t.id);
  end if;

  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.reply_to_ticket(uuid, text, boolean, boolean) from public;
grant execute on function public.reply_to_ticket(uuid, text, boolean, boolean) to authenticated;

create or replace function public.set_ticket_status(
  p_ticket_id uuid, p_status text, p_assign_to uuid default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t public.support_tickets;
begin
  perform public.require_role(array['manager','ops_officer','sales_exec','accountant']);
  if p_status not in ('open','in_progress','waiting_customer','resolved','closed') then
    raise exception 'That is not a status a ticket can be in';
  end if;

  select * into t from public.support_tickets where id = p_ticket_id for update;
  if t.id is null then raise exception 'That ticket no longer exists'; end if;

  -- closing without ever having answered is how complaints get quietly buried
  if p_status in ('resolved','closed') and t.first_replied_at is null
     and not exists (select 1 from public.ticket_messages
                     where ticket_id = t.id and not from_customer and not internal) then
    raise exception 'Reply to the customer before marking this %', p_status;
  end if;

  update public.support_tickets
  set status = p_status,
      assigned_to = coalesce(p_assign_to, assigned_to),
      resolved_at = case when p_status in ('resolved','closed') then coalesce(resolved_at, now()) else null end,
      closed_at = case when p_status = 'closed' then now() else null end,
      updated_at = now()
  where id = t.id;

  return jsonb_build_object('status', p_status);
end $$;

revoke all on function public.set_ticket_status(uuid, text, uuid) from public;
grant execute on function public.set_ticket_status(uuid, text, uuid) to authenticated;

/* Staff raising a ticket on a customer's behalf - somebody rang the office and complained. */
create or replace function public.raise_ticket_for_customer(
  p_customer_id uuid, p_subject text, p_body text,
  p_category text default 'other', p_via text default 'phone'
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ticket uuid; v_no text; v_phone text;
begin
  perform public.require_role(array['manager','ops_officer','sales_exec','accountant']);
  if coalesce(btrim(p_subject), '') = '' then raise exception 'Give it a subject'; end if;

  select coalesce(phone, company_phone) into v_phone from public.customers where id = p_customer_id;
  if v_phone is null then
    raise exception 'That customer no longer exists';
  end if;

  v_no := public.next_doc_no('ticket', current_date);
  insert into public.support_tickets (ticket_no, customer_id, subject, category, raised_via,
    contact_phone, assigned_to)
  values (v_no, p_customer_id, btrim(p_subject),
    case when p_category in ('service_quality','missed_visit','billing','request_quote','complaint','other')
         then p_category else 'other' end,
    case when p_via in ('portal','staff','phone','email') then p_via else 'staff' end,
    v_phone, public.current_profile_id())
  returning id into v_ticket;

  if coalesce(btrim(p_body), '') <> '' then
    insert into public.ticket_messages (ticket_id, body, from_customer, author_profile_id, internal)
    values (v_ticket, btrim(p_body), false, public.current_profile_id(), true);
  end if;

  return jsonb_build_object('ticket_id', v_ticket, 'ticket_no', v_no);
end $$;

revoke all on function public.raise_ticket_for_customer(uuid, text, text, text, text) from public;
grant execute on function public.raise_ticket_for_customer(uuid, text, text, text, text) to authenticated;

-- ------------------------------------------------------------------------------- housekeeping
/* Spent codes and dead sessions are of no use to anybody and are a standing liability if the table
   is ever read by somebody who should not have it. The nightly job clears them out. */
create or replace function public.portal_cleanup() returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0; m int;
begin
  delete from public.portal_otps
  where created_at < now() - interval '2 days';
  get diagnostics m = row_count; n := n + m;

  delete from public.portal_sessions
  where (expires_at < now() - interval '30 days')
     or (revoked_at is not null and revoked_at < now() - interval '30 days');
  get diagnostics m = row_count; n := n + m;

  return n;
end $$;

revoke all on function public.portal_cleanup() from public;
grant execute on function public.portal_cleanup() to service_role;

-- ---------------------------------------------------------------------------- message template
insert into public.notification_templates (event_code, channel, name, body, active) values
  ('portal_otp', 'sms', 'Portal sign-in code',
   '{code} is your {company_name} sign-in code. It lasts {minutes} minutes. We will never ask you for it.', true),
  ('ticket_reply', 'sms', 'Reply to a support message',
   '{company_name} have replied to your message {doc_no}. Sign in to read it: {link}', true)
on conflict (event_code, channel) do nothing;


-- ------------------------------------------------------- the nightly job picks up two new chores
/* job_nightly is from 0013. Rather than leave the restock reminder from 0037 and the code clean-up
   above as functions nobody ever calls, it is replaced here with the same body plus those two lines.
   Everything else below is exactly as it was. */
create or replace function public.job_nightly() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_over int; v_exp int; v_surv int; v_quote int; r record; v_new uuid; v_j int := 0; v_restock int := 0; v_portal int := 0;
begin
  v_over := public.job_mark_overdue();
  update public.contracts set status = 'expired', next_billing_date = null where status in ('active','suspended') and end_date < current_date;
  get diagnostics v_exp = row_count;
  update public.survey_invitations set status = 'expired' where status = 'sent' and expires_at < now();
  get diagnostics v_surv = row_count;
  update public.quotations set status = 'expired' where status in ('draft','sent') and valid_until < current_date;
  get diagnostics v_quote = row_count;
  -- recurring manual journals
  for r in select * from public.journal_entries where is_manual and status = 'posted' and recur_frequency <> 'none' and next_recur_date <= current_date loop
    v_new := public._post_journal(r.next_recur_date, r.description || ' (recurring)', 'manual', r.id, 'manual_recurring',
      (select jsonb_agg(jsonb_build_object('account_id', account_id, 'debit', debit, 'credit', credit, 'description', description,
        'customer_id', customer_id, 'supplier_id', supplier_id, 'contract_id', contract_id, 'service_id', service_id, 'truck_id', truck_id) order by line_no)
       from public.journal_lines where entry_id = r.id));
    update public.journal_entries set next_recur_date = (next_recur_date + case recur_frequency when 'monthly' then interval '1 month' else interval '3 months' end)::date where id = r.id;
    v_j := v_j + 1;
  end loop;
  -- added in 0037 and 0040: restock reminders, and clearing out spent sign-in codes
  v_restock := public.notify_restock_due();
  v_portal := public.portal_cleanup();
  refresh materialized view public.mv_customer_stats;
  return jsonb_build_object('overdue', v_over, 'contracts_expired', v_exp, 'surveys_expired', v_surv, 'quotes_expired', v_quote, 'recurring_journals', v_j,
    'restock_reminders', v_restock, 'portal_rows_cleared', v_portal);
end $$;

-- -------------------------------------------------------------------------------------- RLS
/* The portal tables carry the keys to somebody else's account, so no browser role reads them at
   all - not even a Super Admin's. The only way in is the service-role Edge Function. Tickets are
   different: they are the office's own work, so staff see them as they see anything else. */
do $$
declare
  me text := '(select public.current_profile_id())';
  SUP_VIEW text := public._r('manager,ops_officer,sales_exec,accountant,executive');
  SUP_WRITE text := public._r('manager,ops_officer,sales_exec,accountant');
begin
  perform public._apply_rls('portal_otps', null, null, null, null);
  perform public._apply_rls('portal_sessions', null, null, null, null);

  perform public._apply_rls('support_tickets', SUP_VIEW, SUP_WRITE, SUP_WRITE, public._r('super_admin'));
  perform public._apply_rls('ticket_messages',
    'exists (select 1 from public.support_tickets t where t.id = ticket_id)',
    format('exists (select 1 from public.support_tickets t where t.id = ticket_id) and %s', SUP_WRITE),
    null, null);
end $$;

grant select, insert, update on public.support_tickets to authenticated;
grant select, insert on public.ticket_messages to authenticated;

-- No grants to authenticated or anon on the two portal tables: deliberate. Only the service role,
-- which already bypasses RLS, touches them, and it does so through the functions above.
revoke all on public.portal_otps from authenticated, anon;
revoke all on public.portal_sessions from authenticated, anon;
