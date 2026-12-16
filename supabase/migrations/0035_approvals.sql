-- 0035: approvals go to a named manager, who has one place to deal with them.
--
-- Until now a document awaiting approval notified the whole manager role and then sat on its own
-- screen. Nobody owned it, nothing chased it, and the person who raised it could not tell whether
-- it had been seen. Every document that needs approval now raises a row in one table, routed to
-- the manager configured for that kind of document, who gets an SMS and finds it in an inbox.
--
-- The documents' own rules are untouched: deciding an approval calls the same approve_ and
-- reject_ functions that already exist, so what an approval means is still defined in one place
-- per document type. This adds the routing, the record and the chasing.

-- ------------------------------------------------------------------ who approves what
create table if not exists public.approval_routes (
  id                  uuid primary key default extensions.gen_random_uuid(),
  doc_type            text not null unique check (doc_type in (
                        'estimate', 'job_order', 'contract', 'supplier_bill', 'expense',
                        'item_requisition', 'damaged_goods', 'purchase_order')),
  approver_profile_id uuid not null references public.profiles(id),
  notify_sms          boolean not null default true,
  active              boolean not null default true,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

drop trigger if exists trg_approval_routes_updated on public.approval_routes;
create trigger trg_approval_routes_updated before update on public.approval_routes
  for each row execute function public.set_updated_at();

/* An approver who cannot carry out the approval is worse than no approver: the request would sit
   in their inbox and refuse every time they pressed the button. The role is checked when the
   route is set, so the failure happens in Settings where it can be fixed. */
create or replace function public.trg_approval_route_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (
    select 1 from public.user_roles r
    where r.profile_id = new.approver_profile_id and r.role_code in ('manager', 'super_admin')
  ) then
    raise exception 'That person cannot approve documents. Give them the Manager role first.';
  end if;
  return new;
end $$;

drop trigger if exists trg_approval_route_check on public.approval_routes;
create trigger trg_approval_route_check before insert or update on public.approval_routes
  for each row execute function public.trg_approval_route_check();

-- --------------------------------------------------------------- the requests themselves
create table if not exists public.approval_requests (
  id            uuid primary key default extensions.gen_random_uuid(),
  doc_type      text not null,
  doc_id        uuid not null,
  doc_no        text,
  summary       text,
  amount        numeric(14,2),
  link          text,
  requested_by  uuid references public.profiles(id),
  requested_at  timestamptz not null default now(),
  approver_profile_id uuid references public.profiles(id),
  status        text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'cancelled')),
  decided_by    uuid references public.profiles(id),
  decided_at    timestamptz,
  reason        text,
  created_at    timestamptz not null default now()
);

-- One open request per document: re-submitting replaces the old one rather than stacking.
create unique index if not exists approval_requests_one_open
  on public.approval_requests (doc_type, doc_id) where status = 'pending';
create index if not exists approval_requests_inbox
  on public.approval_requests (approver_profile_id, status, requested_at desc);
create index if not exists approval_requests_doc
  on public.approval_requests (doc_type, doc_id, requested_at desc);

alter table public.approval_routes enable row level security;
alter table public.approval_requests enable row level security;

drop policy if exists approval_routes_read on public.approval_routes;
create policy approval_routes_read on public.approval_routes for select to authenticated using (true);
drop policy if exists approval_routes_write on public.approval_routes;
create policy approval_routes_write on public.approval_routes for all to authenticated
  using (public.has_role('super_admin')) with check (public.has_role('super_admin'));

/* Everyone may see the requests they raised; approvers and managers see all of them. The write
   path is the functions below, which is why there is no write policy. */
drop policy if exists approval_requests_read on public.approval_requests;
create policy approval_requests_read on public.approval_requests for select to authenticated
  using (
    requested_by = public.current_profile_id()
    or approver_profile_id = public.current_profile_id()
    or public.has_role('manager') or public.has_role('super_admin')
  );

grant select on public.approval_routes, public.approval_requests to authenticated;
grant insert, update, delete on public.approval_routes to authenticated;

-- ------------------------------------------------------------------------ raising one
/* Called by each document's own submit function. Where no route is configured the request is
   still recorded and every manager is told, so a document can never be submitted into silence
   because somebody forgot to fill in Settings. */
create or replace function public.request_approval(
  p_doc_type text, p_doc_id uuid, p_doc_no text, p_summary text,
  p_amount numeric default null, p_link text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_route public.approval_routes; v_id uuid; v_who text; v_phone text; v_company text;
begin
  select * into v_route from public.approval_routes
  where doc_type = p_doc_type and active and approver_profile_id is not null;

  -- a resubmission supersedes whatever was pending
  update public.approval_requests set status = 'cancelled', decided_at = now()
  where doc_type = p_doc_type and doc_id = p_doc_id and status = 'pending';

  insert into public.approval_requests (doc_type, doc_id, doc_no, summary, amount, link,
    requested_by, approver_profile_id)
  values (p_doc_type, p_doc_id, p_doc_no, p_summary, p_amount, p_link,
    public.current_profile_id(), v_route.approver_profile_id)
  returning id into v_id;

  select full_name, phone into v_who, v_phone from public.profiles where id = v_route.approver_profile_id;
  select company_name into v_company from public.company_settings where id = 1;

  if v_route.approver_profile_id is not null then
    perform public.notify_profile(v_route.approver_profile_id,
      coalesce(p_doc_no, initcap(replace(p_doc_type, '_', ' '))) || ' needs your approval',
      p_summary, p_link, 'warning');

    if v_route.notify_sms and v_phone is not null then
      insert into public.notifications (event_code, channel, recipient_name, recipient_phone,
        recipient_type, profile_id, body, related_type, related_id)
      values ('approval_request', 'sms', v_who, v_phone, 'staff', v_route.approver_profile_id,
        coalesce(v_company, 'The office') || ': ' || coalesce(p_doc_no, 'A document')
          || ' needs your approval'
          || case when p_amount is not null then ' (GH' || chr(8373) || ' ' || public.money_text(p_amount) || ')' else '' end
          || '. Open Approvals to approve or reject.',
        'approval_request', v_id);
    end if;
  else
    -- nobody is routed, so fall back to telling every manager rather than losing it
    perform public.notify_role('manager',
      coalesce(p_doc_no, initcap(replace(p_doc_type, '_', ' '))) || ' needs approval',
      coalesce(p_summary, '') || ' (no approver is set for this document type)', p_link, 'warning');
  end if;

  return v_id;
end $$;

revoke all on function public.request_approval(text, uuid, text, text, numeric, text) from public;
grant execute on function public.request_approval(text, uuid, text, text, numeric, text) to authenticated;

-- ------------------------------------------------------------------------- deciding one
/* The decision is recorded here and then handed to the document's own approve_ or reject_
   function, so the rules about what approval means to an estimate stay with estimates. */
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
      when 'estimate'      then perform public.approve_estimate(r.doc_id);
      when 'job_order'     then perform public.approve_job_order(r.doc_id);
      when 'contract'      then perform public.approve_contract(r.doc_id);
      when 'supplier_bill' then perform public.approve_bill(r.doc_id);
      else null;  -- document types whose approval is the record itself
    end case;
  else
    case r.doc_type
      when 'estimate'      then perform public.reject_estimate(r.doc_id, p_reason);
      when 'job_order'     then perform public.reject_job_order(r.doc_id, p_reason);
      when 'contract'      then perform public.reject_contract(r.doc_id, p_reason);
      when 'supplier_bill' then perform public.reject_bill(r.doc_id, p_reason);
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

-- ---------------------------------------------------------------------------- the inbox
create or replace function public.my_approvals(p_status text default 'pending')
returns table (
  id uuid, doc_type text, doc_id uuid, doc_no text, summary text, amount numeric, link text,
  requested_by_name text, requested_at timestamptz, status text,
  decided_by_name text, decided_at timestamptz, reason text
)
language sql stable security definer set search_path = public as $$
  select a.id, a.doc_type, a.doc_id, a.doc_no, a.summary, a.amount, a.link,
         rb.full_name, a.requested_at, a.status, db.full_name, a.decided_at, a.reason
  from public.approval_requests a
  left join public.profiles rb on rb.id = a.requested_by
  left join public.profiles db on db.id = a.decided_by
  where a.status = coalesce(nullif(p_status, ''), a.status)
    and (a.approver_profile_id = public.current_profile_id()
         or (a.approver_profile_id is null and (public.has_role('manager') or public.has_role('super_admin')))
         or (p_status <> 'pending' and public.has_role('super_admin')))
  order by a.requested_at desc;
$$;

revoke all on function public.my_approvals(text) from public;
grant execute on function public.my_approvals(text) to authenticated;

-- Where a document has got to, for the person who raised it.
create or replace function public.approval_status(p_doc_type text, p_doc_id uuid)
returns table (status text, approver_name text, requested_at timestamptz, decided_at timestamptz, reason text)
language sql stable security definer set search_path = public as $$
  select a.status, p.full_name, a.requested_at, a.decided_at, a.reason
  from public.approval_requests a
  left join public.profiles p on p.id = a.approver_profile_id
  where a.doc_type = p_doc_type and a.doc_id = p_doc_id
  order by a.requested_at desc
  limit 1;
$$;

revoke all on function public.approval_status(text, uuid) from public;
grant execute on function public.approval_status(text, uuid) to authenticated;

-- What I have raised and am waiting on.
create or replace function public.my_requests()
returns table (id uuid, doc_type text, doc_no text, summary text, amount numeric, link text,
               status text, approver_name text, requested_at timestamptz, decided_at timestamptz, reason text)
language sql stable security definer set search_path = public as $$
  select a.id, a.doc_type, a.doc_no, a.summary, a.amount, a.link, a.status,
         p.full_name, a.requested_at, a.decided_at, a.reason
  from public.approval_requests a
  left join public.profiles p on p.id = a.approver_profile_id
  where a.requested_by = public.current_profile_id()
  order by a.requested_at desc
  limit 200;
$$;

revoke all on function public.my_requests() from public;
grant execute on function public.my_requests() to authenticated;

-- ------------------------------------- the existing documents now route through the engine
/* Each submit function kept its own rules and simply gains the routing: the same checks, the
   same statuses, but the request lands with a named manager instead of being broadcast at a
   role and forgotten. */

create or replace function public.submit_estimate(p_estimate_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare e public.estimates; v_service text;
begin
  perform public.require_role(array['sales_exec','ops_officer','manager']);
  update public.estimates set updated_at = now() where id = p_estimate_id; -- recompute
  select * into e from public.estimates where id = p_estimate_id for update;
  if e.status not in ('draft','rejected') then raise exception 'Only draft estimates can be submitted'; end if;
  if not exists (select 1 from public.estimate_lines where estimate_id = p_estimate_id) then raise exception 'Add cost lines first'; end if;
  if e.proposed_price <= 0 then raise exception 'Enter a proposed selling price'; end if;

  if e.requires_approval or e.price_warning = 'below_cost' then
    update public.estimates set status = 'pending_approval', rejection_reason = null where id = p_estimate_id;
    select name into v_service from public.services where id = e.service_id;
    perform public.request_approval('estimate', e.id, e.estimate_no || ' v' || e.version,
      coalesce(v_service, 'Estimate') || ' at ' || round(e.margin_pct, 1) || '% margin',
      e.proposed_price, '/estimates/' || e.id);
    return 'pending_approval';
  end if;

  update public.estimates set status = 'approved', approved_at = now(), approved_by = null where id = p_estimate_id;
  return 'approved';
end $$;

create or replace function public.submit_contract(p_contract_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare c public.contracts; v_customer text;
begin
  perform public.require_role(array['sales_exec','ops_officer','manager']);
  select * into c from public.contracts where id = p_contract_id for update;
  if c.status <> 'draft' then raise exception 'Only a draft contract can be submitted'; end if;
  update public.contracts set status = 'pending_approval' where id = p_contract_id;

  select display_name into v_customer from public.customers where id = c.customer_id;
  perform public.request_approval('contract', c.id, c.contract_no,
    coalesce(v_customer, 'Contract') || ' from ' || to_char(c.start_date, 'DD Mon YYYY'),
    coalesce(c.total_agreed, c.amount_per_period), '/contracts/' || c.id);
end $$;

create or replace function public.submit_bill(p_bill_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare b public.bills; v_supplier text;
begin
  perform public.require_role(array['accountant','manager']);
  select * into b from public.bills where id = p_bill_id for update;
  if b.status <> 'draft' then raise exception 'Only a draft bill can be submitted'; end if;
  update public.bills set status = 'pending_approval' where id = p_bill_id;

  select name into v_supplier from public.suppliers where id = b.supplier_id;
  perform public.request_approval('supplier_bill', b.id, b.bill_no,
    coalesce(v_supplier, 'Supplier bill'), b.total, '/bills/' || b.id);
end $$;
