import { useEffect, useState } from 'react';
import { Link, useNavigate, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Ban, PackageCheck, Send } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, formatNumber, humanize, isoDate } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card, DetailList } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Textarea } from '@/components/ui/Textarea';
import { Modal } from '@/components/ui/Modal';
import { Spinner } from '@/components/ui/Spinner';

interface Line {
  id: string; line_no: number; cost_item_id: string; quantity_ordered: number;
  quantity_received: number; unit_price: number; amount: number; note: string | null;
  cost_items: { code: string; name: string; unit_of_measure: string } | null;
}

interface Receipt {
  id: string; grn_no: string | null; receipt_date: string; supplier_waybill_no: string | null;
  total_cost: number; bill_id: string | null;
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  draft: 'grey', pending_approval: 'amber', approved: 'blue',
  part_received: 'blue', received: 'green', rejected: 'red', cancelled: 'grey',
};

/**
 * One purchase order: what was ordered, what has arrived, and what the supplier still owes.
 *
 * Receiving happens here rather than on a screen of its own, because the quantities being typed in
 * only make sense next to what was ordered. A short delivery leaves the order open, so the same
 * screen is where the rest is received when it turns up.
 */
export default function PurchaseOrderPage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const { roles } = useAuth();

  const [receiving, setReceiving] = useState(false);
  const [qty, setQty] = useState<Record<string, string>>({});
  const [supplierWaybill, setSupplierWaybill] = useState('');
  const [deliveredBy, setDeliveredBy] = useState('');
  const [receiptDate, setReceiptDate] = useState(isoDate());
  const [receiptNote, setReceiptNote] = useState('');
  const [cancelling, setCancelling] = useState(false);
  const [reason, setReason] = useState('');

  const po = useQuery({
    queryKey: ['purchase-order', id],
    queryFn: async () => check(await supabase
      .from('purchase_orders')
      .select('*, suppliers(id, name, phone, payment_terms_days), stock_locations(name), '
        + 'item_requisitions(id, requisition_no), purchase_quotations(id, pq_no), '
        + 'purchase_order_lines(id, line_no, cost_item_id, quantity_ordered, quantity_received, unit_price, amount, note, cost_items(code, name, unit_of_measure))')
      .eq('id', id!)
      .single()) as unknown as {
        id: string; po_no: string | null; status: string; status_reason: string | null;
        order_date: string; expected_date: string | null; total: number; note: string | null;
        suppliers: { id: string; name: string; phone: string | null; payment_terms_days: number } | null;
        stock_locations: { name: string } | null;
        item_requisitions: { id: string; requisition_no: string | null } | null;
        purchase_quotations: { id: string; pq_no: string | null } | null;
        purchase_order_lines: Line[];
      },
  });

  const receipts = useQuery({
    queryKey: ['purchase-order-receipts', id],
    queryFn: async () => check(await supabase.from('goods_receipts')
      .select('id, grn_no, receipt_date, supplier_waybill_no, total_cost, bill_id')
      .eq('purchase_order_id', id!).order('receipt_date', { ascending: false })) as Receipt[],
  });

  const approval = useQuery({
    queryKey: ['approval-status', 'purchase_order', id],
    queryFn: () => rpc<{ status: string; approver_name: string | null; decided_at: string | null; reason: string | null }[]>(
      'approval_status', { p_doc_type: 'purchase_order', p_doc_id: id! }),
  });

  const refresh = () => { void po.refetch(); void receipts.refetch(); void approval.refetch(); };

  // pre-fill the receiving form with whatever is still outstanding
  useEffect(() => {
    if (!receiving || !po.data) return;
    setQty(Object.fromEntries(po.data.purchase_order_lines.map((l) =>
      [l.id, String(Math.max(l.quantity_ordered - l.quantity_received, 0))])));
  }, [receiving, po.data]);

  const submit = useAction(() => rpc<string>('submit_purchase_order', { p_purchase_order_id: id! }), {
    success: (no) => `${no} sent for approval`, onSuccess: refresh,
  });

  const receive = useAction(() => rpc<{ grn_no: string; goods_receipt_id: string }>('receive_goods', {
    p_purchase_order_id: id!,
    p_lines: (po.data?.purchase_order_lines ?? [])
      .filter((l) => Number(qty[l.id] ?? 0) > 0)
      .map((l) => ({ po_line_id: l.id, quantity: qty[l.id] })),
    p_supplier_waybill_no: supplierWaybill || null,
    p_delivered_by: deliveredBy || null,
    p_receipt_date: receiptDate || null,
    p_note: receiptNote || null,
  }), {
    success: (r) => `${r.grn_no} recorded and the store updated`,
    onSuccess: (r) => { setReceiving(false); navigate(`/purchasing/receipts/${r.goods_receipt_id}`); },
  });

  const cancel = useAction(() => rpc('cancel_purchase_order', {
    p_purchase_order_id: id!, p_reason: reason,
  }), {
    success: 'Cancelled', onSuccess: () => { setCancelling(false); setReason(''); refresh(); },
  });

  if (po.isPending) return <Spinner />;
  if (po.error) return <p className="text-sm text-red-700">{(po.error as Error).message}</p>;

  const o = po.data!;
  const a = approval.data?.[0];
  const mayBuy = canEdit(roles, 'purchasing');
  const mayReceive = canEdit(roles, 'store') && ['approved', 'part_received'].includes(o.status);
  const outstanding = o.purchase_order_lines.reduce(
    (t, l) => t + Math.max(l.quantity_ordered - l.quantity_received, 0), 0);

  return (
    <div>
      <PageHeader back="/purchasing"
        title={<span className="font-mono">{o.po_no}</span>}
        subtitle={<>{o.suppliers?.name ?? 'A supplier'} · ordered {formatDate(o.order_date)}
          {o.expected_date ? ` · expected ${formatDate(o.expected_date)}` : ''}</>}
        actions={<>
          <Badge tone={TONE[o.status] ?? 'grey'}>{humanize(o.status)}</Badge>
          {mayBuy && ['draft', 'rejected'].includes(o.status) ? (
            <Button icon={<Send className="h-4 w-4" />} loading={submit.isPending}
              onClick={() => submit.mutate()}>Send for approval</Button>
          ) : null}
          {mayReceive ? (
            <Button icon={<PackageCheck className="h-4 w-4" />}
              onClick={() => setReceiving(true)}>Receive a delivery</Button>
          ) : null}
          {mayBuy && !['received', 'cancelled', 'part_received'].includes(o.status) ? (
            <Button variant="ghost" icon={<Ban className="h-4 w-4" />}
              onClick={() => { setCancelling(true); setReason(''); }}>Cancel</Button>
          ) : null}
        </>} />

      {o.status === 'rejected' && o.status_reason ? (
        <Card className="mb-4">
          <p className="text-sm"><span className="font-medium text-red-700">Sent back:</span> {o.status_reason}</p>
        </Card>
      ) : null}

      <div className="grid gap-4 lg:grid-cols-3">
        <div className="space-y-4 lg:col-span-2">
          <Card title="Ordered" bodyClassName="p-0">
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Item</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Ordered</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Received</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Unit price</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Amount</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {[...o.purchase_order_lines].sort((x, y) => x.line_no - y.line_no).map((l) => (
                  <tr key={l.id}>
                    <td className="px-3 py-2">
                      <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                      {l.cost_items?.name}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      {formatNumber(l.quantity_ordered)} {l.cost_items?.unit_of_measure}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      <span className={l.quantity_received < l.quantity_ordered ? 'text-amber-700' : 'text-emerald-700'}>
                        {formatNumber(l.quantity_received)}
                      </span>
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatGHS(l.unit_price)}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatGHS(l.amount)}</td>
                  </tr>
                ))}
              </tbody>
              <tfoot className="border-t-2 border-stone-200 bg-stone-50">
                <tr>
                  <th scope="row" colSpan={4} className="px-3 py-2 text-right font-semibold">Order total</th>
                  <td className="px-3 py-2 text-right font-semibold tabular-nums">{formatGHS(o.total)}</td>
                </tr>
              </tfoot>
            </table>
            {outstanding > 0 && ['approved', 'part_received'].includes(o.status) ? (
              <p className="border-t border-stone-100 px-3 py-2 text-sm text-stone-600">
                {formatNumber(outstanding)} still to be delivered.
              </p>
            ) : null}
          </Card>

          {receipts.data?.length ? (
            <Card title="Deliveries received" bodyClassName="p-0">
              <table className="min-w-full text-sm">
                <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                  <tr>
                    <th scope="col" className="px-3 py-2 font-medium">GRN</th>
                    <th scope="col" className="px-3 py-2 font-medium">Date</th>
                    <th scope="col" className="px-3 py-2 font-medium">Their waybill</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Value</th>
                    <th scope="col" className="px-3 py-2 font-medium">Billed</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-stone-100">
                  {receipts.data.map((g) => (
                    <tr key={g.id}>
                      <td className="px-3 py-2">
                        <Link to={`/purchasing/receipts/${g.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                          {g.grn_no}
                        </Link>
                      </td>
                      <td className="whitespace-nowrap px-3 py-2">{formatDate(g.receipt_date)}</td>
                      <td className="px-3 py-2">{g.supplier_waybill_no ?? '—'}</td>
                      <td className="px-3 py-2 text-right tabular-nums">{formatGHS(g.total_cost)}</td>
                      <td className="px-3 py-2">
                        {g.bill_id
                          ? <Link to={`/finance/bills/${g.bill_id}`}><Badge tone="green">Billed</Badge></Link>
                          : <Badge tone="amber">Not yet</Badge>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Card>
          ) : null}
        </div>

        <Card title="Details">
          <DetailList items={[
            ['Supplier', o.suppliers?.name ?? '—'],
            ['Payment terms', o.suppliers ? `${o.suppliers.payment_terms_days} days` : '—'],
            ['Into store', o.stock_locations?.name ?? '—'],
            ['From quotation', o.purchase_quotations?.pq_no
              ? <Link to={`/purchasing/quotations/${o.purchase_quotations.id}`} className="font-mono text-brand-700 hover:underline">
                  {o.purchase_quotations.pq_no}
                </Link>
              : '—'],
            ['For request', o.item_requisitions?.requisition_no
              ? <Link to={`/requisitions/${o.item_requisitions.id}`} className="font-mono text-brand-700 hover:underline">
                  {o.item_requisitions.requisition_no}
                </Link>
              : '—'],
            ['Approval', a
              ? <>
                  <Badge tone={TONE[a.status] ?? 'grey'}>{humanize(a.status)}</Badge>
                  <span className="ml-2 text-stone-600">
                    {a.status === 'pending' ? `with ${a.approver_name ?? 'a manager'}`
                      : a.decided_at ? `on ${formatDate(a.decided_at)}` : ''}
                  </span>
                </>
              : <span className="text-stone-500">Not sent yet</span>],
          ]} />
          {o.note ? <p className="mt-3 text-sm text-stone-600">{o.note}</p> : null}
        </Card>
      </div>

      <Modal open={receiving} onClose={() => setReceiving(false)} size="lg"
        title={`Receive a delivery on ${o.po_no ?? 'this order'}`}
        footer={<>
          <Button variant="secondary" onClick={() => setReceiving(false)}>Cancel</Button>
          <Button loading={receive.isPending}
            disabled={!o.purchase_order_lines.some((l) => Number(qty[l.id] ?? 0) > 0)}
            onClick={() => receive.mutate()}>Receive into store</Button>
        </>}>
        <div className="grid gap-4 sm:grid-cols-2">
          <Input label="Delivery date" type="date" value={receiptDate}
            onChange={(e) => setReceiptDate(e.target.value)} max={isoDate()} />
          <Input label="Supplier's waybill number" value={supplierWaybill}
            onChange={(e) => setSupplierWaybill(e.target.value)} placeholder="Optional" />
          <Input label="Delivered by" value={deliveredBy}
            onChange={(e) => setDeliveredBy(e.target.value)} placeholder="Driver or rep" />
          <Input label="Note" value={receiptNote}
            onChange={(e) => setReceiptNote(e.target.value)} placeholder="Optional" />
        </div>

        <table className="mt-4 min-w-full text-sm">
          <thead className="text-left text-xs uppercase tracking-wide text-stone-500">
            <tr>
              <th scope="col" className="py-2 font-medium">Item</th>
              <th scope="col" className="py-2 text-right font-medium">Outstanding</th>
              <th scope="col" className="w-32 py-2 text-right font-medium">Received now</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-stone-100">
            {o.purchase_order_lines.map((l) => {
              const owed = Math.max(l.quantity_ordered - l.quantity_received, 0);
              return (
                <tr key={l.id} className={owed === 0 ? 'text-stone-400' : undefined}>
                  <td className="py-2">
                    <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                    {l.cost_items?.name}
                  </td>
                  <td className="py-2 text-right tabular-nums">
                    {formatNumber(owed)} {l.cost_items?.unit_of_measure}
                  </td>
                  <td className="py-2">
                    <Input aria-label={`Quantity of ${l.cost_items?.name} received`} type="number"
                      min="0" max={String(owed)} step="0.001" className="text-right" disabled={owed === 0}
                      value={qty[l.id] ?? ''}
                      onChange={(e) => setQty({ ...qty, [l.id]: e.target.value })} />
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
        <p className="mt-2 text-xs text-stone-500">
          Enter what actually came, counted at the store. A short delivery leaves the order open so
          the rest can be received later.
        </p>
      </Modal>

      <Modal open={cancelling} onClose={() => setCancelling(false)} size="sm"
        title={`Cancel ${o.po_no ?? 'this order'}?`}
        footer={<>
          <Button variant="secondary" onClick={() => setCancelling(false)}>Keep it</Button>
          <Button variant="danger" loading={cancel.isPending} disabled={!reason.trim()}
            onClick={() => cancel.mutate()}>Cancel the order</Button>
        </>}>
        <Textarea label="Why is it being cancelled?" rows={3} required value={reason}
          onChange={(e) => setReason(e.target.value)}
          hint="The quotation reopens so another supplier can be awarded." />
      </Modal>
    </div>
  );
}
