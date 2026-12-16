import { Link, useNavigate, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { FileText, Printer } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, formatNumber } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { useSettings } from '@/lib/settings';
import { companyFromSettings } from '@/lib/pdf/company';
import { openPdf } from '@/lib/pdf/download';
import { GoodsReceiptPdf, type GoodsReceiptDoc } from '@/lib/pdf/GoodsReceiptPdf';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card, DetailList } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';

interface Row {
  id: string; grn_no: string | null; receipt_date: string; supplier_waybill_no: string | null;
  delivered_by: string | null; note: string | null; total_cost: number; bill_id: string | null;
  purchase_order_id: string;
  suppliers: { id: string; name: string } | null;
  stock_locations: { name: string } | null;
  profiles: { full_name: string | null } | null;
  purchase_orders: { po_no: string | null } | null;
  goods_receipt_lines: {
    id: string; quantity: number; unit_cost: number; amount: number; note: string | null;
    purchase_order_lines: { quantity_ordered: number } | null;
    cost_items: { code: string; name: string; unit_of_measure: string } | null;
  }[];
}

/**
 * A delivery as it was received, with the note ready to print and the supplier bill one click away.
 *
 * The bill button is here because the accounts office works from the receipt: raising the bill from
 * what was counted in, rather than from what the supplier invoiced, is what makes a short delivery
 * show up as a short payment instead of being paid in full by accident.
 */
export default function GoodsReceiptPage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const { roles } = useAuth();
  const settings = useSettings();

  const { data, isPending, error, refetch } = useQuery({
    queryKey: ['goods-receipt', id],
    queryFn: async () => check(await supabase
      .from('goods_receipts')
      .select('id, grn_no, receipt_date, supplier_waybill_no, delivered_by, note, total_cost, bill_id, purchase_order_id, '
        + 'suppliers(id, name), stock_locations(name), profiles!goods_receipts_received_by_fkey(full_name), '
        + 'purchase_orders(po_no), '
        + 'goods_receipt_lines(id, quantity, unit_cost, amount, note, purchase_order_lines(quantity_ordered), cost_items(code, name, unit_of_measure))')
      .eq('id', id!)
      .single()) as unknown as Row,
  });

  const print = useAction(async () => {
    if (!data || !settings) return;
    const doc: GoodsReceiptDoc = {
      grn_no: data.grn_no ?? '',
      receipt_date: data.receipt_date,
      po_no: data.purchase_orders?.po_no ?? null,
      supplier_name: data.suppliers?.name ?? '',
      store_name: data.stock_locations?.name ?? null,
      supplier_waybill_no: data.supplier_waybill_no,
      delivered_by: data.delivered_by,
      received_by: data.profiles?.full_name ?? null,
      note: data.note,
      total_cost: data.total_cost,
      lines: data.goods_receipt_lines.map((l) => ({
        code: l.cost_items?.code ?? '',
        name: l.cost_items?.name ?? '',
        unit: l.cost_items?.unit_of_measure ?? '',
        quantity_ordered: l.purchase_order_lines?.quantity_ordered ?? l.quantity,
        quantity: l.quantity,
        unit_cost: l.unit_cost,
        amount: l.amount,
        note: l.note,
      })),
    };
    await openPdf(<GoodsReceiptPdf company={companyFromSettings(settings)} grn={doc} />);
  });

  const bill = useAction(() => rpc<{ bill_id: string; bill_no: string; message: string }>(
    'bill_from_goods_receipt', { p_goods_receipt_id: id! }), {
    success: (r) => r.message,
    onSuccess: (r) => { void refetch(); navigate(`/finance/bills/${r.bill_id}`); },
  });

  if (isPending) return <Spinner />;
  if (error) return <p className="text-sm text-red-700">{(error as Error).message}</p>;

  const g = data!;
  const mayBill = canEdit(roles, 'accounting') && !g.bill_id;

  return (
    <div>
      <PageHeader back={`/purchasing/orders/${g.purchase_order_id}`}
        title={<span className="font-mono">{g.grn_no}</span>}
        subtitle={`${g.suppliers?.name ?? 'A supplier'} · received ${formatDate(g.receipt_date)} into ${g.stock_locations?.name ?? 'the store'}`}
        actions={<>
          <Button variant="secondary" icon={<Printer className="h-4 w-4" />} loading={print.isPending}
            disabled={!settings} onClick={() => print.mutate()}>Print GRN</Button>
          {mayBill ? (
            <Button icon={<FileText className="h-4 w-4" />} loading={bill.isPending}
              onClick={() => bill.mutate()}>Raise the supplier bill</Button>
          ) : null}
          {g.bill_id ? (
            <Link to={`/finance/bills/${g.bill_id}`}><Badge tone="green">Billed</Badge></Link>
          ) : null}
        </>} />

      <div className="space-y-4">
        <Card>
          <DetailList items={[
            ['Purchase order', g.purchase_orders?.po_no
              ? <Link to={`/purchasing/orders/${g.purchase_order_id}`} className="font-mono text-brand-700 hover:underline">
                  {g.purchase_orders.po_no}
                </Link>
              : '—'],
            ["Supplier's waybill", g.supplier_waybill_no ?? '—'],
            ['Delivered by', g.delivered_by ?? '—'],
            ['Received by', g.profiles?.full_name ?? '—'],
            ['Value received', formatGHS(g.total_cost)],
          ]} />
          {g.note ? <p className="mt-3 text-sm text-stone-600">{g.note}</p> : null}
        </Card>

        <Card title="What came in" bodyClassName="p-0">
          <table className="min-w-full text-sm">
            <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
              <tr>
                <th scope="col" className="px-3 py-2 font-medium">Item</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Ordered</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Received</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Unit cost</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Value</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {g.goods_receipt_lines.map((l) => {
                const ordered = l.purchase_order_lines?.quantity_ordered ?? l.quantity;
                return (
                  <tr key={l.id}>
                    <td className="px-3 py-2">
                      <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                      {l.cost_items?.name}
                      {l.note ? <span className="block text-xs text-stone-500">{l.note}</span> : null}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums text-stone-500">
                      {formatNumber(ordered)} {l.cost_items?.unit_of_measure}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      <span className={l.quantity < ordered ? 'font-medium text-amber-700' : ''}>
                        {formatNumber(l.quantity)}
                      </span>
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatGHS(l.unit_cost)}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatGHS(l.amount)}</td>
                  </tr>
                );
              })}
            </tbody>
            <tfoot className="border-t-2 border-stone-200 bg-stone-50">
              <tr>
                <th scope="row" colSpan={4} className="px-3 py-2 text-right font-semibold">Total received</th>
                <td className="px-3 py-2 text-right font-semibold tabular-nums">{formatGHS(g.total_cost)}</td>
              </tr>
            </tfoot>
          </table>
        </Card>
      </div>
    </div>
  );
}
