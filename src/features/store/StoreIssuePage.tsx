import { useEffect, useState } from 'react';
import { Link, useNavigate, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { ShoppingCart, Truck } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatNumber } from '@/lib/format';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Input } from '@/components/ui/Input';
import { Textarea } from '@/components/ui/Textarea';
import { Spinner } from '@/components/ui/Spinner';

interface Availability {
  line_id: string; cost_item_id: string; item_code: string; item_name: string; unit: string;
  quantity_requested: number; quantity_approved: number | null; quantity_issued: number;
  quantity_on_hand: number; shortfall: number;
}

/**
 * Handing items over, and printing the waybill that goes with them.
 *
 * Each row is pre-filled with the most that can actually go out - whichever is smaller of what the
 * manager approved and what is on the shelf - so the common case is to check the quantities and
 * press the button. The database refuses anything above either limit regardless, which is what
 * stops a mistyped quantity from driving the stock negative.
 */
export default function StoreIssuePage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();

  const [qty, setQty] = useState<Record<string, string>>({});
  const [receivedBy, setReceivedBy] = useState('');
  const [vehicle, setVehicle] = useState('');
  const [destination, setDestination] = useState('');
  const [note, setNote] = useState('');

  const req = useQuery({
    queryKey: ['requisition', id],
    queryFn: async () => check(await supabase
      .from('item_requisitions')
      .select('id, requisition_no, purpose, status, needed_by, reason, '
        + 'contracts(id, title), job_orders(id, job_no), contract_sites(name, address), '
        + 'stock_locations(name), profiles!item_requisitions_requested_by_fkey(full_name)')
      .eq('id', id!)
      .single()) as unknown as {
        id: string; requisition_no: string | null; purpose: string; status: string;
        needed_by: string | null; reason: string | null;
        contracts: { id: string; title: string } | null;
        job_orders: { id: string; job_no: string | null } | null;
        contract_sites: { name: string; address: string | null } | null;
        stock_locations: { name: string } | null;
        profiles: { full_name: string | null } | null;
      },
  });

  const lines = useQuery({
    queryKey: ['requisition-availability', id],
    queryFn: () => rpc<Availability[]>('requisition_availability', { p_requisition_id: id! }),
  });

  // pre-fill with what can actually go out today
  useEffect(() => {
    if (!lines.data) return;
    const next: Record<string, string> = {};
    for (const l of lines.data) {
      const owed = Math.max((l.quantity_approved ?? l.quantity_requested) - l.quantity_issued, 0);
      next[l.line_id] = String(Math.min(owed, Math.max(l.quantity_on_hand, 0)));
    }
    setQty(next);
  }, [lines.data]);

  useEffect(() => {
    if (!receivedBy && req.data?.contract_sites?.name) setDestination((d) => d || req.data!.contract_sites!.name);
  }, [req.data, receivedBy]);

  const issue = useAction(() => rpc<{ waybill_no: string; goods_issue_id: string; outstanding: number }>(
    'issue_requisition', {
      p_requisition_id: id!,
      p_lines: (lines.data ?? [])
        .filter((l) => Number(qty[l.line_id] ?? 0) > 0)
        .map((l) => ({ line_id: l.line_id, quantity: qty[l.line_id] })),
      p_received_by: receivedBy,
      p_vehicle_reg: vehicle || null,
      p_destination: destination || null,
      p_note: note || null,
    }), {
    success: (r) => `Waybill ${r.waybill_no} created`,
    onSuccess: (r) => navigate(`/store/waybills/${r.goods_issue_id}`),
  });

  const buy = useAction(() => rpc<{ created: boolean; purchase_quotation_id?: string; message: string }>(
    'purchase_quotation_from_requisition', { p_requisition_id: id! }), {
    success: (r) => r.message,
    onSuccess: (r) => { if (r.created && r.purchase_quotation_id) navigate(`/purchasing/quotations/${r.purchase_quotation_id}`); },
  });

  if (req.isPending || lines.isPending) return <Spinner />;
  if (req.error) return <p className="text-sm text-red-700">{(req.error as Error).message}</p>;

  const r = req.data!;
  const rows = lines.data ?? [];
  const going = rows.filter((l) => Number(qty[l.line_id] ?? 0) > 0).length;
  const anyShort = rows.some((l) => l.shortfall > 0);

  if (!['approved', 'part_issued'].includes(r.status)) {
    return (
      <div>
        <PageHeader back="/store" title="Nothing to issue here"
          subtitle={`${r.requisition_no ?? 'This request'} is ${r.status.replace('_', ' ')}, so nothing can go out against it.`} />
        <Link to={`/requisitions/${r.id}`}><Button>Open the request</Button></Link>
      </div>
    );
  }

  const what = r.purpose === 'contract' ? r.contracts?.title ?? 'A contract'
    : r.purpose === 'job_order' ? r.job_orders?.job_no ?? 'A job order'
      : r.reason ?? 'General store use';

  return (
    <div>
      <PageHeader back="/store"
        title={<>Issue <span className="font-mono">{r.requisition_no}</span></>}
        subtitle={<>For {what}{r.contract_sites ? ` · ${r.contract_sites.name}` : ''}
          {r.needed_by ? ` · needed by ${formatDate(r.needed_by)}` : ''}</>}
        actions={anyShort ? (
          <Button variant="secondary" icon={<ShoppingCart className="h-4 w-4" />} loading={buy.isPending}
            onClick={() => buy.mutate()}>Buy what is short</Button>
        ) : null} />

      <div className="space-y-4">
        <Card title="What is going out" bodyClassName="p-0">
          <table className="min-w-full text-sm">
            <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
              <tr>
                <th scope="col" className="px-3 py-2 font-medium">Item</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Still owed</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">In store</th>
                <th scope="col" className="w-32 px-3 py-2 text-right font-medium">Giving out</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {rows.map((l) => {
                const owed = Math.max((l.quantity_approved ?? l.quantity_requested) - l.quantity_issued, 0);
                const max = Math.min(owed, Math.max(l.quantity_on_hand, 0));
                return (
                  <tr key={l.line_id} className={owed === 0 ? 'text-stone-400' : undefined}>
                    <td className="px-3 py-2">
                      <span className="font-mono text-xs text-stone-500">{l.item_code}</span> {l.item_name}
                      <span className="ml-1 text-xs text-stone-500">({l.unit})</span>
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatNumber(owed)}</td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      <span className={l.quantity_on_hand < owed ? 'font-medium text-amber-700' : ''}>
                        {formatNumber(l.quantity_on_hand)}
                      </span>
                    </td>
                    <td className="px-3 py-2">
                      <Input aria-label={`Quantity of ${l.item_name} to give out`} type="number"
                        min="0" max={String(max)} step="0.001" className="text-right"
                        disabled={owed === 0}
                        value={qty[l.line_id] ?? ''}
                        onChange={(e) => setQty({ ...qty, [l.line_id]: e.target.value })} />
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </Card>

        <Card title="Who is collecting">
          <div className="grid gap-4 sm:grid-cols-2">
            <Input label="Collected by" required value={receivedBy}
              onChange={(e) => setReceivedBy(e.target.value)}
              placeholder="Name of the person signing for it"
              hint="This name goes on the waybill" />
            <Input label="Vehicle registration" value={vehicle}
              onChange={(e) => setVehicle(e.target.value)} placeholder="Optional" />
            <Input label="Going to" value={destination}
              onChange={(e) => setDestination(e.target.value)} placeholder="Site or address" />
            <Textarea label="Note" rows={2} value={note} onChange={(e) => setNote(e.target.value)}
              placeholder="Optional" />
          </div>
        </Card>

        <div className="flex flex-wrap gap-2">
          <Button icon={<Truck className="h-4 w-4" />} loading={issue.isPending}
            disabled={!going || !receivedBy.trim()} onClick={() => issue.mutate()}>
            Issue and print waybill
          </Button>
          {!going ? <span className="self-center text-sm text-stone-500">Enter a quantity to give out</span> : null}
          {going && !receivedBy.trim()
            ? <span className="self-center text-sm text-stone-500">Write down who is collecting it</span>
            : null}
        </div>
      </div>
    </div>
  );
}
