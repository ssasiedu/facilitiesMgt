import { Link } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { AlertTriangle, Boxes, PackageCheck, ShoppingCart, Truck } from 'lucide-react';
import { rpc } from '@/lib/rpc';
import { formatDate, formatNumber, humanize } from '@/lib/format';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface QueueRow {
  id: string; requisition_no: string | null; purpose: string; what_for: string;
  needed_by: string | null; requested_by_name: string | null; location_name: string | null;
  lines: number; outstanding: number; status: string; approved_at: string | null;
}

/**
 * The store keeper's morning screen: everything approved that has not been handed over yet.
 *
 * Sorted by the day it is needed, overdue first, because that is the order the work actually has
 * to happen in - not the order the requests came in.
 */
export default function StorePage() {
  const queue = useQuery({
    queryKey: ['store-issue-queue'],
    queryFn: () => rpc<QueueRow[]>('store_issue_queue', {}),
  });

  const today = new Date().toISOString().slice(0, 10);

  return (
    <div>
      <PageHeader title="Store" subtitle="Items to give out, deliveries to receive and damage to report"
        actions={<>
          <Link to="/supplies/stock"><Button variant="secondary" icon={<Boxes className="h-4 w-4" />}>Stock levels</Button></Link>
          <Link to="/store/damage"><Button variant="secondary" icon={<AlertTriangle className="h-4 w-4" />}>Report damage</Button></Link>
          <Link to="/purchasing"><Button variant="secondary" icon={<ShoppingCart className="h-4 w-4" />}>Purchasing</Button></Link>
        </>} />

      <Card title={`To give out${queue.data?.length ? ` (${queue.data.length})` : ''}`} bodyClassName="p-0">
        {queue.isPending ? <div className="p-4"><Spinner /></div> : null}
        {queue.error ? <p className="p-4 text-sm text-red-700">{(queue.error as Error).message}</p> : null}

        {!queue.isPending && !queue.error ? (
          queue.data?.length ? (
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Request</th>
                  <th scope="col" className="px-3 py-2 font-medium">For</th>
                  <th scope="col" className="px-3 py-2 font-medium">Asked by</th>
                  <th scope="col" className="px-3 py-2 font-medium">Needed by</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Still owed</th>
                  <th scope="col" className="px-3 py-2 font-medium">Status</th>
                  <th scope="col" className="px-3 py-2" aria-label="Action" />
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {queue.data.map((r) => {
                  const late = r.needed_by !== null && r.needed_by < today;
                  return (
                    <tr key={r.id} className="hover:bg-stone-50">
                      <td className="whitespace-nowrap px-3 py-2">
                        <Link to={`/requisitions/${r.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                          {r.requisition_no}
                        </Link>
                        <p className="text-xs text-stone-500">{r.location_name}</p>
                      </td>
                      <td className="px-3 py-2">{r.what_for}</td>
                      <td className="px-3 py-2">{r.requested_by_name ?? '—'}</td>
                      <td className="whitespace-nowrap px-3 py-2">
                        {r.needed_by
                          ? <span className={late ? 'font-medium text-red-700' : ''}>{formatDate(r.needed_by)}</span>
                          : <span className="text-stone-400">—</span>}
                      </td>
                      <td className="px-3 py-2 text-right tabular-nums">{formatNumber(r.outstanding)}</td>
                      <td className="px-3 py-2">
                        <Badge tone={r.status === 'part_issued' ? 'blue' : 'amber'}>{humanize(r.status)}</Badge>
                      </td>
                      <td className="px-3 py-2 text-right">
                        <Link to={`/store/issue/${r.id}`}>
                          <Button size="sm" icon={<Truck className="h-4 w-4" />}>Issue</Button>
                        </Link>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          ) : (
            <div className="p-4">
              <EmptyState title="Nothing waiting to go out"
                message="Approved requests appear here, and you are sent a text when one is approved."
                action={<Link to="/purchasing"><Button variant="secondary" icon={<PackageCheck className="h-4 w-4" />}>Deliveries to receive</Button></Link>} />
            </div>
          )
        ) : null}
      </Card>
    </div>
  );
}
