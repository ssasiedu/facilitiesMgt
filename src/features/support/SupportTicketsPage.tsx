import { useState } from 'react';
import { Link } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Plus } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDateTime, humanize } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { Modal } from '@/components/ui/Modal';
import { Tabs } from '@/components/ui/Tabs';
import { AsyncPicker } from '@/components/ui/AsyncPicker';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface Row {
  id: string; ticket_no: string | null; subject: string; category: string; status: string;
  priority: string; raised_via: string; created_at: string; updated_at: string;
  first_replied_at: string | null;
  customers: { id: string; display_name: string | null } | null;
  profiles: { full_name: string | null } | null;
  ticket_messages: { id: string }[];
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  open: 'red', in_progress: 'blue', waiting_customer: 'amber', resolved: 'green', closed: 'grey',
};

const CATEGORIES = [
  { value: 'service_quality', label: 'Service quality' },
  { value: 'missed_visit', label: 'Missed visit' },
  { value: 'billing', label: 'Billing question' },
  { value: 'request_quote', label: 'Wants a quote' },
  { value: 'complaint', label: 'Complaint' },
  { value: 'other', label: 'Other' },
];

/**
 * Everything customers have written in, and what the office has done about it.
 *
 * "Not answered yet" is its own tab rather than a filter buried in a dropdown, because a complaint
 * nobody has replied to is the only thing on this screen that is actually urgent.
 */
export default function SupportTicketsPage() {
  const { roles } = useAuth();
  const mayWork = canEdit(roles, 'customers');
  const [tab, setTab] = useState<'unanswered' | 'open' | 'all'>('unanswered');
  const [raising, setRaising] = useState(false);
  const [customerId, setCustomerId] = useState<string | null>(null);
  const [customerLabel, setCustomerLabel] = useState<string | null>(null);
  const [subject, setSubject] = useState('');
  const [category, setCategory] = useState('other');
  const [note, setNote] = useState('');

  const { data, isPending, error, refetch } = useQuery({
    queryKey: ['support-tickets'],
    queryFn: async () => check(await supabase
      .from('support_tickets')
      .select('id, ticket_no, subject, category, status, priority, raised_via, created_at, updated_at, '
        + 'first_replied_at, customers(id, display_name), '
        + 'profiles!support_tickets_assigned_to_fkey(full_name), ticket_messages(id)')
      .order('updated_at', { ascending: false })
      .limit(300)) as unknown as Row[],
  });

  const raise = useAction(() => rpc<{ ticket_no: string }>('raise_ticket_for_customer', {
    p_customer_id: customerId!, p_subject: subject, p_body: note,
    p_category: category, p_via: 'phone',
  }), {
    success: (r) => `${r.ticket_no} raised`,
    onSuccess: () => {
      setRaising(false); setCustomerId(null); setCustomerLabel(null);
      setSubject(''); setNote(''); setCategory('other');
      void refetch();
    },
  });

  const rows = (data ?? []).filter((r) =>
    tab === 'unanswered' ? r.first_replied_at === null && !['resolved', 'closed'].includes(r.status)
      : tab === 'open' ? !['resolved', 'closed'].includes(r.status)
        : true);

  const unanswered = (data ?? []).filter(
    (r) => r.first_replied_at === null && !['resolved', 'closed'].includes(r.status)).length;

  return (
    <div>
      <PageHeader title="Customer messages"
        subtitle="What customers have written in from the portal, and what we have said back"
        actions={mayWork
          ? <Button icon={<Plus className="h-4 w-4" />} onClick={() => setRaising(true)}>
              Log a call
            </Button>
          : null} />

      <Tabs<'unanswered' | 'open' | 'all'> value={tab} onChange={setTab} tabs={[
        { value: 'unanswered', label: `Not answered yet${unanswered ? ` (${unanswered})` : ''}` },
        { value: 'open', label: 'Still open' },
        { value: 'all', label: 'Everything' },
      ]} />

      <div className="mt-4">
        {isPending ? <Spinner /> : null}
        {error ? <p className="text-sm text-red-700">{(error as Error).message}</p> : null}

        {!isPending && !error ? (
          rows.length ? (
            <Card bodyClassName="p-0">
              <table className="min-w-full text-sm">
                <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                  <tr>
                    <th scope="col" className="px-3 py-2 font-medium">Reference</th>
                    <th scope="col" className="px-3 py-2 font-medium">Customer</th>
                    <th scope="col" className="px-3 py-2 font-medium">Subject</th>
                    <th scope="col" className="px-3 py-2 font-medium">About</th>
                    <th scope="col" className="px-3 py-2 font-medium">With</th>
                    <th scope="col" className="px-3 py-2 font-medium">Last activity</th>
                    <th scope="col" className="px-3 py-2 font-medium">Status</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-stone-100">
                  {rows.map((r) => (
                    <tr key={r.id} className="hover:bg-stone-50">
                      <td className="whitespace-nowrap px-3 py-2">
                        <Link to={`/support/${r.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                          {r.ticket_no}
                        </Link>
                        {r.first_replied_at === null && !['resolved', 'closed'].includes(r.status)
                          ? <Badge tone="red" className="ml-1">New</Badge>
                          : null}
                      </td>
                      <td className="px-3 py-2">{r.customers?.display_name ?? '—'}</td>
                      <td className="max-w-xs truncate px-3 py-2">{r.subject}</td>
                      <td className="px-3 py-2 text-stone-600">{humanize(r.category)}</td>
                      <td className="px-3 py-2">{r.profiles?.full_name ?? <span className="text-amber-700">Nobody</span>}</td>
                      <td className="whitespace-nowrap px-3 py-2 text-stone-600">{formatDateTime(r.updated_at)}</td>
                      <td className="px-3 py-2"><Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge></td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Card>
          ) : (
            <EmptyState
              title={tab === 'unanswered' ? 'Everything has been answered' : 'Nothing here'}
              message={tab === 'unanswered'
                ? 'Every message a customer has sent has had a reply. Well done.'
                : 'Messages customers send from the portal land here, and you are told in the app when one arrives.'} />
          )
        ) : null}
      </div>

      <Modal open={raising} onClose={() => setRaising(false)} size="md"
        title="Log a call or an email"
        footer={<>
          <Button variant="secondary" onClick={() => setRaising(false)}>Cancel</Button>
          <Button loading={raise.isPending} disabled={!customerId || !subject.trim()}
            onClick={() => raise.mutate()}>Raise it</Button>
        </>}>
        <div className="space-y-3">
          <AsyncPicker label="Customer" required queryKey="customers-support"
            value={customerId} valueLabel={customerLabel}
            onChange={(v, item) => { setCustomerId(v); setCustomerLabel(item?.label ?? null); }}
            search={async (q) => {
              const rowsFound = check(await supabase.from('customers')
                .select('id, display_name, customer_code, phone')
                .is('archived_at', null)
                .ilike('display_name', `%${q}%`)
                .order('display_name').limit(20)) as
                { id: string; display_name: string | null; customer_code: string | null; phone: string | null }[];
              return rowsFound.map((c) => ({
                id: c.id, label: c.display_name ?? 'Customer', sub: c.customer_code ?? c.phone,
              }));
            }} />
          <Select label="What is it about" value={category} options={CATEGORIES}
            onChange={(e) => setCategory(e.target.value)} />
          <Input label="Subject" required value={subject} maxLength={120}
            onChange={(e) => setSubject(e.target.value)}
            placeholder="Rang about the Tuesday collection" />
          <Textarea label="What they said" rows={4} value={note}
            onChange={(e) => setNote(e.target.value)}
            hint="Kept as an internal note. The customer does not see it until you reply." />
        </div>
      </Modal>
    </div>
  );
}
