import { Link } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Plus } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check } from '@/lib/rpc';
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
  id: string; damage_no: string | null; report_date: string; status: string;
  total_cost: number; circumstances: string | null;
  stock_locations: { name: string } | null;
  profiles: { full_name: string | null } | null;
  damage_report_lines: { id: string }[];
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey'> = {
  draft: 'grey', pending_approval: 'amber', approved: 'green', rejected: 'red', cancelled: 'grey',
};

/** Items that broke, spoiled or went missing, and whether the write-off has been approved. */
export default function DamagePage() {
  const { roles } = useAuth();
  const mayReport = canEdit(roles, 'store');

  const { data, isPending, error } = useQuery({
    queryKey: ['damage-reports'],
    queryFn: async () => check(await supabase
      .from('damage_reports')
      .select('id, damage_no, report_date, status, total_cost, circumstances, '
        + 'stock_locations(name), profiles!damage_reports_reported_by_fkey(full_name), damage_report_lines(id)')
      .order('report_date', { ascending: false })
      .limit(200)) as unknown as Row[],
  });

  return (
    <div>
      <PageHeader title="Damaged and lost items" back="/store"
        subtitle="Stock stays on the shelf until a manager approves the write-off"
        actions={mayReport
          ? <Link to="/store/damage/new"><Button icon={<Plus className="h-4 w-4" />}>Report damage</Button></Link>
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
                  <th scope="col" className="px-3 py-2 font-medium">Date</th>
                  <th scope="col" className="px-3 py-2 font-medium">Store</th>
                  <th scope="col" className="px-3 py-2 font-medium">What happened</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Items</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Value</th>
                  <th scope="col" className="px-3 py-2 font-medium">Status</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {data.map((r) => (
                  <tr key={r.id} className="hover:bg-stone-50">
                    <td className="whitespace-nowrap px-3 py-2">
                      <Link to={`/store/damage/${r.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                        {r.damage_no}
                      </Link>
                    </td>
                    <td className="whitespace-nowrap px-3 py-2">{formatDate(r.report_date)}</td>
                    <td className="px-3 py-2">{r.stock_locations?.name ?? '—'}</td>
                    <td className="max-w-xs truncate px-3 py-2 text-stone-600">{r.circumstances ?? '—'}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{r.damage_report_lines?.length ?? 0}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatGHS(r.total_cost)}</td>
                    <td className="px-3 py-2"><Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge></td>
                  </tr>
                ))}
              </tbody>
            </table>
          </Card>
        ) : (
          <EmptyState title="Nothing reported"
            message="When something breaks, spoils or goes missing, report it here with a photo. The stock only leaves once a manager approves it."
            action={mayReport
              ? <Link to="/store/damage/new"><Button icon={<Plus className="h-4 w-4" />}>Report damage</Button></Link>
              : undefined} />
        )
      ) : null}
    </div>
  );
}
