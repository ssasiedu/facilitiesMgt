import { useState } from 'react';
import { Link, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Check, Lock, Send, UserCheck } from 'lucide-react';
import { cn } from '@/lib/cn';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { displayPhone, formatDateTime, humanize } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { useStaff, toOptions } from '@/lib/lookups';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card, DetailList } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { Checkbox } from '@/components/ui/Checkbox';
import { Spinner } from '@/components/ui/Spinner';

interface Message {
  id: string; body: string; from_customer: boolean; internal: boolean; created_at: string;
  profiles: { full_name: string | null } | null;
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  open: 'red', in_progress: 'blue', waiting_customer: 'amber', resolved: 'green', closed: 'grey',
};

const STATUSES = [
  { value: 'open', label: 'Open' },
  { value: 'in_progress', label: 'Being looked at' },
  { value: 'waiting_customer', label: 'Waiting on the customer' },
  { value: 'resolved', label: 'Resolved' },
  { value: 'closed', label: 'Closed' },
];

/**
 * One customer message and the conversation around it.
 *
 * A reply goes into the portal and the customer is sent a text saying one is waiting - the reply
 * itself is not texted, because half a conversation by SMS and half in the portal is how threads
 * get lost. An internal note stays here and is never shown to the customer.
 */
export default function SupportTicketPage() {
  const { id } = useParams<{ id: string }>();
  const { roles } = useAuth();
  const staff = useStaff();
  const [body, setBody] = useState('');
  const [internal, setInternal] = useState(false);
  const [notify, setNotify] = useState(true);
  const [assignTo, setAssignTo] = useState('');

  const mayWork = canEdit(roles, 'customers');

  const ticket = useQuery({
    queryKey: ['support-ticket', id],
    queryFn: async () => check(await supabase
      .from('support_tickets')
      .select('*, customers(id, display_name, phone, company_phone, customer_code), '
        + 'profiles!support_tickets_assigned_to_fkey(id, full_name), '
        + 'job_orders(id, job_no), invoices(id, invoice_no)')
      .eq('id', id!)
      .single()) as unknown as {
        id: string; ticket_no: string | null; subject: string; category: string; status: string;
        raised_via: string; contact_name: string | null; contact_phone: string | null;
        created_at: string; updated_at: string; first_replied_at: string | null;
        resolved_at: string | null; assigned_to: string | null;
        customers: { id: string; display_name: string | null; phone: string | null; company_phone: string | null; customer_code: string | null } | null;
        profiles: { id: string; full_name: string | null } | null;
        job_orders: { id: string; job_no: string | null } | null;
        invoices: { id: string; invoice_no: string | null } | null;
      },
  });

  const messages = useQuery({
    queryKey: ['ticket-messages', id],
    queryFn: async () => check(await supabase
      .from('ticket_messages')
      .select('id, body, from_customer, internal, created_at, profiles(full_name)')
      .eq('ticket_id', id!)
      .order('created_at')) as unknown as Message[],
  });

  const refresh = () => { void ticket.refetch(); void messages.refetch(); };

  const reply = useAction(() => rpc('reply_to_ticket', {
    p_ticket_id: id!, p_body: body, p_internal: internal, p_notify: notify && !internal,
  }), {
    success: () => internal ? 'Note added' : 'Reply sent, and the customer has been told',
    onSuccess: () => { setBody(''); setInternal(false); refresh(); },
  });

  const setStatus = useAction((status: string) => rpc('set_ticket_status', {
    p_ticket_id: id!, p_status: status, p_assign_to: assignTo || null,
  }), {
    success: 'Updated', onSuccess: () => { setAssignTo(''); refresh(); },
  });

  if (ticket.isPending) return <Spinner />;
  if (ticket.error) return <p className="text-sm text-red-700">{(ticket.error as Error).message}</p>;

  const t = ticket.data!;
  const answered = t.first_replied_at !== null
    || (messages.data ?? []).some((m) => !m.from_customer && !m.internal);

  return (
    <div>
      <PageHeader back="/support" title={t.subject}
        subtitle={<>
          <span className="font-mono text-xs">{t.ticket_no}</span>
          {t.customers ? <> · <Link to={`/customers/${t.customers.id}`} className="text-brand-700 hover:underline">
            {t.customers.display_name}
          </Link></> : null}
          {' · '}{humanize(t.category)}
          {' · '}came in by {humanize(t.raised_via)}
        </>}
        actions={<Badge tone={TONE[t.status] ?? 'grey'}>{humanize(t.status)}</Badge>} />

      {!answered && !['resolved', 'closed'].includes(t.status) ? (
        <p className="mb-4 rounded-lg bg-red-50 p-3 text-sm text-red-800">
          Nobody has replied to this yet.
        </p>
      ) : null}

      <div className="grid gap-4 lg:grid-cols-3">
        <div className="space-y-4 lg:col-span-2">
          <Card title="Conversation">
            {messages.isPending ? <Spinner /> : null}
            <ol className="space-y-3">
              {(messages.data ?? []).map((m) => (
                <li key={m.id} className={cn('rounded-lg p-3 text-sm',
                  m.internal ? 'border border-dashed border-stone-300 bg-stone-50'
                    : m.from_customer ? 'bg-stone-100' : 'bg-brand-50')}>
                  <p className="flex flex-wrap items-center gap-2 text-xs text-stone-500">
                    <span className="font-medium text-stone-700">
                      {m.from_customer ? (t.customers?.display_name ?? 'The customer')
                        : m.profiles?.full_name ?? 'Our team'}
                    </span>
                    {formatDateTime(m.created_at)}
                    {m.internal ? <Badge tone="grey">Internal note</Badge> : null}
                  </p>
                  <p className="mt-1 whitespace-pre-wrap text-stone-800">{m.body}</p>
                </li>
              ))}
            </ol>
            {!messages.isPending && !(messages.data ?? []).length ? (
              <p className="text-sm text-stone-500">Nothing written yet.</p>
            ) : null}
          </Card>

          {mayWork && t.status !== 'closed' ? (
            <Card title={internal ? 'Add an internal note' : 'Reply to the customer'}>
              <Textarea rows={4} value={body} onChange={(e) => setBody(e.target.value)}
                aria-label={internal ? 'Internal note' : 'Reply to the customer'}
                placeholder={internal
                  ? 'What you found, for the office. The customer never sees this.'
                  : 'What you are going to do about it, and by when.'} />
              <div className="mt-2 flex flex-wrap items-center gap-4">
                <Checkbox label="Internal note only" checked={internal}
                  onChange={(e) => setInternal(e.target.checked)}
                  hint="Kept here for the office" />
                {!internal ? (
                  <Checkbox label="Text them that a reply is waiting" checked={notify}
                    onChange={(e) => setNotify(e.target.checked)}
                    hint={t.contact_phone ? displayPhone(t.contact_phone) : 'No number on this ticket'} />
                ) : null}
              </div>
              <Button className="mt-3" icon={<Send className="h-4 w-4" />} loading={reply.isPending}
                disabled={!body.trim()} onClick={() => reply.mutate()}>
                {internal ? 'Add the note' : 'Send the reply'}
              </Button>
            </Card>
          ) : null}
        </div>

        <div className="space-y-4">
          <Card title="Details">
            <DetailList items={[
              ['Customer', t.customers?.display_name ?? '—'],
              ['Reply to', t.contact_phone ? displayPhone(t.contact_phone) : '—'],
              ['Named contact', t.contact_name ?? '—'],
              ['Raised', formatDateTime(t.created_at)],
              ['First reply', t.first_replied_at ? formatDateTime(t.first_replied_at) : 'Not yet'],
              ['With', t.profiles?.full_name ?? 'Nobody'],
              ['Job order', t.job_orders?.job_no
                ? <Link to={`/jobs/${t.job_orders.id}`} className="font-mono text-brand-700 hover:underline">
                    {t.job_orders.job_no}
                  </Link>
                : '—'],
              ['Invoice', t.invoices?.invoice_no
                ? <Link to={`/invoices/${t.invoices.id}`} className="font-mono text-brand-700 hover:underline">
                    {t.invoices.invoice_no}
                  </Link>
                : '—'],
            ]} />
          </Card>

          {mayWork ? (
            <Card title="Move it along">
              <div className="space-y-3">
                <Select label="Hand it to" value={assignTo} placeholder="Leave as it is"
                  onChange={(e) => setAssignTo(e.target.value)}
                  options={toOptions(staff.data, (s) => s.full_name)} />

                <div className="flex flex-wrap gap-2">
                  {STATUSES.filter((s) => s.value !== t.status).map((s) => (
                    <Button key={s.value} size="sm"
                      variant={s.value === 'resolved' ? 'success' : s.value === 'closed' ? 'secondary' : 'secondary'}
                      icon={s.value === 'resolved' ? <Check className="h-4 w-4" />
                        : s.value === 'closed' ? <Lock className="h-4 w-4" />
                          : <UserCheck className="h-4 w-4" />}
                      loading={setStatus.isPending}
                      onClick={() => setStatus.mutate(s.value)}>
                      {s.label}
                    </Button>
                  ))}
                </div>

                {!answered ? (
                  <p className="text-xs text-stone-500">
                    A message cannot be marked resolved or closed until the customer has had a reply.
                    An internal note does not count.
                  </p>
                ) : null}
              </div>
            </Card>
          ) : null}
        </div>
      </div>
    </div>
  );
}
