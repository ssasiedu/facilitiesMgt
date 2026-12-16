import { Link, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Printer } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, formatNumber } from '@/lib/format';
import { useSettings } from '@/lib/settings';
import { companyFromSettings } from '@/lib/pdf/company';
import { openPdf } from '@/lib/pdf/download';
import { WaybillPdf, type WaybillDoc } from '@/lib/pdf/WaybillPdf';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card, DetailList } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Spinner } from '@/components/ui/Spinner';

interface Row {
  id: string; waybill_no: string | null; issue_date: string; received_by: string | null;
  vehicle_reg: string | null; destination: string | null; note: string | null; total_cost: number;
  requisition_id: string;
  stock_locations: { name: string } | null;
  profiles: { full_name: string | null } | null;
  item_requisitions: {
    requisition_no: string | null; purpose: string; reason: string | null;
    contracts: { title: string } | null;
    job_orders: { job_no: string | null } | null;
    contract_sites: { name: string } | null;
  } | null;
  goods_issue_lines: {
    id: string; quantity: number; unit_cost: number; amount: number;
    cost_items: { code: string; name: string; unit_of_measure: string } | null;
  }[];
}

/** One handover, as it was recorded, with the waybill ready to print. */
export default function WaybillPage() {
  const { id } = useParams<{ id: string }>();
  const settings = useSettings();

  const { data, isPending, error } = useQuery({
    queryKey: ['waybill', id],
    queryFn: async () => check(await supabase
      .from('goods_issues')
      .select('id, waybill_no, issue_date, received_by, vehicle_reg, destination, note, total_cost, requisition_id, '
        + 'stock_locations(name), profiles!goods_issues_issued_by_fkey(full_name), '
        + 'item_requisitions(requisition_no, purpose, reason, contracts(title), job_orders(job_no), contract_sites(name)), '
        + 'goods_issue_lines(id, quantity, unit_cost, amount, cost_items(code, name, unit_of_measure))')
      .eq('id', id!)
      .single()) as unknown as Row,
  });

  const print = useAction(async () => {
    if (!data || !settings) return;
    const r = data.item_requisitions;
    const doc: WaybillDoc = {
      waybill_no: data.waybill_no ?? '',
      issue_date: data.issue_date,
      requisition_no: r?.requisition_no ?? null,
      store_name: data.stock_locations?.name ?? null,
      issued_by: data.profiles?.full_name ?? null,
      received_by: data.received_by,
      vehicle_reg: data.vehicle_reg,
      destination: data.destination,
      note: data.note,
      what_for: r
        ? r.purpose === 'contract' ? r.contracts?.title ?? 'A contract'
          : r.purpose === 'job_order' ? r.job_orders?.job_no ?? 'A job order'
            : r.reason ?? 'General store use'
        : null,
      site_name: r?.contract_sites?.name ?? null,
      total_cost: data.total_cost,
      lines: data.goods_issue_lines.map((l) => ({
        code: l.cost_items?.code ?? '',
        name: l.cost_items?.name ?? '',
        unit: l.cost_items?.unit_of_measure ?? '',
        quantity: l.quantity,
        unit_cost: l.unit_cost,
        amount: l.amount,
      })),
    };
    await openPdf(<WaybillPdf company={companyFromSettings(settings)} waybill={doc} />);
  });

  if (isPending) return <Spinner />;
  if (error) return <p className="text-sm text-red-700">{(error as Error).message}</p>;

  const w = data!;

  return (
    <div>
      <PageHeader back={`/requisitions/${w.requisition_id}`}
        title={<span className="font-mono">{w.waybill_no}</span>}
        subtitle={`Issued ${formatDate(w.issue_date)} from ${w.stock_locations?.name ?? 'the store'}`}
        actions={
          <Button icon={<Printer className="h-4 w-4" />} loading={print.isPending}
            disabled={!settings} onClick={() => print.mutate()}>Print waybill</Button>
        } />

      <div className="space-y-4">
        <Card>
          <DetailList items={[
            ['Against request', w.item_requisitions?.requisition_no
              ? <Link to={`/requisitions/${w.requisition_id}`} className="font-mono text-brand-700 hover:underline">
                  {w.item_requisitions.requisition_no}
                </Link>
              : '—'],
            ['Collected by', w.received_by ?? '—'],
            ['Vehicle', w.vehicle_reg ?? '—'],
            ['Going to', w.destination ?? '—'],
            ['Issued by', w.profiles?.full_name ?? '—'],
            ['Total value', formatGHS(w.total_cost)],
          ]} />
          {w.note ? <p className="mt-3 text-sm text-stone-600">{w.note}</p> : null}
        </Card>

        <Card title="Items" bodyClassName="p-0">
          <table className="min-w-full text-sm">
            <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
              <tr>
                <th scope="col" className="px-3 py-2 font-medium">Item</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Quantity</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Unit cost</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Value</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {w.goods_issue_lines.map((l) => (
                <tr key={l.id}>
                  <td className="px-3 py-2">
                    <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                    {l.cost_items?.name}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">
                    {formatNumber(l.quantity)} {l.cost_items?.unit_of_measure}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">{formatGHS(l.unit_cost)}</td>
                  <td className="px-3 py-2 text-right tabular-nums">{formatGHS(l.amount)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </Card>
      </div>
    </div>
  );
}
