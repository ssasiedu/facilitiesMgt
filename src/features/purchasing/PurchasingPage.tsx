import { Link } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Plus } from 'lucide-react';
import { rpc } from '@/lib/rpc';
import { formatDate, formatGHS, humanize } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface Row {
  kind: 'quotation' | 'order';
  id: string; doc_no: string | null; supplier_name: string | null; status: string;
  needed_by: string | null; total: number | null; lines: number; updated_at: string;
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  draft: 'grey', quoting: 'amber', awarded: 'green', pending_approval: 'amber',
  approved: 'blue', part_received: 'blue', received: 'green', rejected: 'red', cancelled: 'grey',
};

/**
 * Buying: what is still being priced, and what has been ordered.
 *
 * Quotations and orders share one list because they are two stages of the same errand. The store
 * keeper wants to know what is outstanding, not which table a row happens to live in.
 */
export default function PurchasingPage() {
  const { roles } = useAuth();
  const mayBuy = canEdit(roles, 'purchasing');

  const { data, isPending, error } = useQuery({
    queryKey: ['purchasing-queue'],
    queryFn: () => rpc<Row[]>('purchasing_queue', {}),
  });

  const quotations = (data ?? []).filter((r) => r.kind === 'quotation');
  const orders = (data ?? []).filter((r) => r.kind === 'order');

  const table = (rows: Row[], path: string, showSupplier: boolean) => (
    <table className="min-w-full text-sm">
      <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
        <tr>
          <th scope="col" className="px-3 py-2 font-medium">Number</th>
          {showSupplier ? <th scope="col" className="px-3 py-2 font-medium">Supplier</th> : null}
          <th scope="col" className="px-3 py-2 text-right font-medium">Items</th>
          <th scope="col" className="px-3 py-2 font-medium">{showSupplier ? 'Expected' : 'Needed by'}</th>
          <th scope="col" className="px-3 py-2 text-right font-medium">Value</th>
          <th scope="col" className="px-3 py-2 font-medium">Status</th>
        </tr>
      </thead>
      <tbody className="divide-y divide-stone-100">
        {rows.map((r) => (
          <tr key={r.id} className="hover:bg-stone-50">
            <td className="whitespace-nowrap px-3 py-2">
              <Link to={`${path}/${r.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                {r.doc_no}
              </Link>
            </td>
            {showSupplier ? <td className="px-3 py-2">{r.supplier_name ?? '—'}</td> : null}
            <td className="px-3 py-2 text-right tabular-nums">{r.lines}</td>
            <td className="whitespace-nowrap px-3 py-2">{r.needed_by ? formatDate(r.needed_by) : '—'}</td>
            <td className="px-3 py-2 text-right tabular-nums">
              {r.total === null ? <span className="text-stone-400">not priced</span> : formatGHS(r.total)}
            </td>
            <td className="px-3 py-2"><Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge></td>
          </tr>
        ))}
      </tbody>
    </table>
  );

  return (
    <div>
      <PageHeader title="Purchasing"
        subtitle="Getting prices from suppliers, and the orders placed with them"
        actions={mayBuy
          ? <Link to="/purchasing/quotations/new">
              <Button icon={<Plus className="h-4 w-4" />}>New purchase quotation</Button>
            </Link>
          : null} />

      {isPending ? <Spinner /> : null}
      {error ? <p className="text-sm text-red-700">{(error as Error).message}</p> : null}

      {!isPending && !error ? (
        quotations.length || orders.length ? (
          <div className="space-y-4">
            {quotations.length ? (
              <Card title="Getting prices" bodyClassName="p-0">
                {table(quotations, '/purchasing/quotations', false)}
              </Card>
            ) : null}
            {orders.length ? (
              <Card title="Orders" bodyClassName="p-0">
                {table(orders, '/purchasing/orders', true)}
              </Card>
            ) : null}
          </div>
        ) : (
          <EmptyState title="Nothing on order"
            message="When the store cannot fill a request, raise a purchase quotation from it, enter what each supplier quoted, and award the best one."
            action={mayBuy
              ? <Link to="/purchasing/quotations/new">
                  <Button icon={<Plus className="h-4 w-4" />}>New purchase quotation</Button>
                </Link>
              : undefined} />
        )
      ) : null}
    </div>
  );
}
