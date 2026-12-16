import { Link } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Plus } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check } from '@/lib/rpc';
import { formatDate, humanize } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface Row {
  id: string;
  requisition_no: string | null;
  purpose: string;
  status: string;
  needed_by: string | null;
  reason: string | null;
  created_at: string;
  contracts: { title: string } | null;
  job_orders: { job_no: string | null } | null;
  profiles: { full_name: string | null } | null;
  requisition_lines: { id: string }[];
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  draft: 'grey', pending_approval: 'amber', approved: 'blue',
  part_issued: 'blue', issued: 'green', rejected: 'red', cancelled: 'grey',
};

/**
 * Every request for items from the store, newest first.
 *
 * Row-level security decides what lands here rather than this page: an officer sees their own
 * requests, the store keeper and the office see all of them. So there is no "mine" filter to get
 * wrong - the list is already the right list for whoever is looking at it.
 */
export default function RequisitionsPage() {
  const { roles } = useAuth();
  const mayRaise = canEdit(roles, 'requisitions');

  const { data, isPending, error } = useQuery({
    queryKey: ['requisitions'],
    queryFn: async () => check(await supabase
      .from('item_requisitions')
      .select('id, requisition_no, purpose, status, needed_by, reason, created_at, '
        + 'contracts(title), job_orders(job_no), profiles!item_requisitions_requested_by_fkey(full_name), '
        + 'requisition_lines(id)')
      .order('created_at', { ascending: false })
      .limit(200)) as unknown as Row[],
  });

  const what = (r: Row) =>
    r.purpose === 'contract' ? r.contracts?.title ?? 'A contract'
      : r.purpose === 'job_order' ? r.job_orders?.job_no ?? 'A job order'
        : r.reason ?? 'General store use';

  return (
    <div>
      <PageHeader title="Item requisitions"
        subtitle="Ask the store for the items a site or a job needs"
        actions={mayRaise
          ? <Link to="/requisitions/new"><Button icon={<Plus className="h-4 w-4" />}>New request</Button></Link>
          : null} />

      {isPending ? <Spinner /> : null}
      {error ? <p className="text-sm text-red-700">{(error as Error).message}</p> : null}

      {!isPending && !error ? (
        data?.length ? (
          <Card bodyClassName="p-0">
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Number</th>
                  <th scope="col" className="px-3 py-2 font-medium">For</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Items</th>
                  <th scope="col" className="px-3 py-2 font-medium">Needed by</th>
                  <th scope="col" className="px-3 py-2 font-medium">Raised by</th>
                  <th scope="col" className="px-3 py-2 font-medium">Status</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {data.map((r) => (
                  <tr key={r.id} className="hover:bg-stone-50">
                    <td className="whitespace-nowrap px-3 py-2">
                      <Link to={`/requisitions/${r.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                        {r.requisition_no ?? 'Draft'}
                      </Link>
                    </td>
                    <td className="px-3 py-2">{what(r)}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{r.requisition_lines?.length ?? 0}</td>
                    <td className="whitespace-nowrap px-3 py-2">{r.needed_by ? formatDate(r.needed_by) : '—'}</td>
                    <td className="px-3 py-2">{r.profiles?.full_name ?? '—'}</td>
                    <td className="px-3 py-2"><Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge></td>
                  </tr>
                ))}
              </tbody>
            </table>
          </Card>
        ) : (
          <EmptyState title="No requests yet"
            message="A requisition lists the items a site or a job needs. It goes to a manager to approve, and then to the store keeper to hand over."
            action={mayRaise
              ? <Link to="/requisitions/new"><Button icon={<Plus className="h-4 w-4" />}>New request</Button></Link>
              : undefined} />
        )
      ) : null}
    </div>
  );
}
