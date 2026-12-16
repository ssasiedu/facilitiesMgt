import { useEffect, useMemo, useState } from 'react';
import { Link, useNavigate, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Award, Plus, Trash2 } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, formatNumber, humanize, isoDate } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { useCostItems, useStockLocations, useSuppliers, toOptions } from '@/lib/lookups';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { Checkbox } from '@/components/ui/Checkbox';
import { Modal } from '@/components/ui/Modal';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface CompareRow {
  line_id: string; item_code: string; item_name: string; unit: string; quantity: number;
  supplier_quote_id: string; supplier_id: string; supplier_name: string;
  unit_price: number | null; available: boolean; line_total: number | null; is_cheapest: boolean;
  supplier_total: number; delivery_days: number | null; complete: boolean; awarded: boolean;
}

interface LineRow { key: string; cost_item_id: string; quantity: string; note: string }

const blankLine = (): LineRow => ({
  key: Math.random().toString(36).slice(2), cost_item_id: '', quantity: '', note: '',
});

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey'> = {
  draft: 'grey', quoting: 'amber', awarded: 'green', cancelled: 'grey',
};

/**
 * Getting prices from several suppliers and picking one.
 *
 * The comparison is a grid: one row per item, one column per supplier, with the best price on each
 * row marked. A supplier who cannot supply something at all shows as "none" rather than as a blank,
 * because a missing price and a refusal mean very different things when you are choosing.
 *
 * Awarding does not place the order on its own - it raises a purchase order, which still has to be
 * approved before anybody commits the company's money.
 */
export default function PurchaseQuotationPage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const { roles } = useAuth();
  const creating = !id || id === 'new';
  const mayBuy = canEdit(roles, 'purchasing');

  const costItems = useCostItems();
  const locations = useStockLocations();
  const suppliers = useSuppliers();

  const [locationId, setLocationId] = useState('');
  const [neededBy, setNeededBy] = useState(isoDate(new Date(Date.now() + 7 * 864e5)));
  const [reason, setReason] = useState('');
  const [lines, setLines] = useState<LineRow[]>([blankLine(), blankLine()]);

  const [quoting, setQuoting] = useState(false);
  const [supplierId, setSupplierId] = useState('');
  const [deliveryDays, setDeliveryDays] = useState('');
  const [reference, setReference] = useState('');
  const [quoteNote, setQuoteNote] = useState('');
  const [prices, setPrices] = useState<Record<string, { price: string; available: boolean }>>({});
  const [awarding, setAwarding] = useState<CompareRow | null>(null);
  const [awardNote, setAwardNote] = useState('');

  const pq = useQuery({
    queryKey: ['purchase-quotation', id],
    enabled: !creating,
    queryFn: async () => check(await supabase
      .from('purchase_quotations')
      .select('*, stock_locations(name), item_requisitions(id, requisition_no), '
        + 'purchase_quotation_lines(id, line_no, cost_item_id, quantity, note, cost_items(code, name, unit_of_measure))')
      .eq('id', id!)
      .single()) as unknown as {
        id: string; pq_no: string | null; status: string; needed_by: string | null; reason: string | null;
        stock_location_id: string | null;
        stock_locations: { name: string } | null;
        item_requisitions: { id: string; requisition_no: string | null } | null;
        purchase_quotation_lines: {
          id: string; line_no: number; cost_item_id: string; quantity: number; note: string | null;
          cost_items: { code: string; name: string; unit_of_measure: string } | null;
        }[];
      },
  });

  const compare = useQuery({
    queryKey: ['compare-quotes', id],
    enabled: !creating,
    queryFn: () => rpc<CompareRow[]>('compare_supplier_quotes', { p_purchase_quotation_id: id! }),
  });

  useEffect(() => {
    if (!locationId && locations.data?.length) {
      setLocationId((locations.data.find((l) => l.is_default) ?? locations.data[0]).id);
    }
  }, [locations.data, locationId]);

  // the grid: one row per item, suppliers across
  const grid = useMemo(() => {
    const rows = compare.data ?? [];
    const items = new Map<string, { code: string; name: string; unit: string; quantity: number }>();
    const cols = new Map<string, { name: string; total: number; days: number | null; complete: boolean; awarded: boolean }>();
    const cell = new Map<string, CompareRow>();
    for (const r of rows) {
      if (!items.has(r.line_id)) {
        items.set(r.line_id, { code: r.item_code, name: r.item_name, unit: r.unit, quantity: r.quantity });
      }
      if (!cols.has(r.supplier_quote_id)) {
        cols.set(r.supplier_quote_id, {
          name: r.supplier_name, total: r.supplier_total, days: r.delivery_days,
          complete: r.complete, awarded: r.awarded,
        });
      }
      cell.set(`${r.line_id}:${r.supplier_quote_id}`, r);
    }
    return { items: [...items.entries()], cols: [...cols.entries()], cell };
  }, [compare.data]);

  const payload = () => ({
    id: creating ? null : id,
    stock_location_id: locationId || null,
    needed_by: neededBy || null,
    reason: reason || null,
    lines: lines
      .filter((l) => l.cost_item_id && Number(l.quantity) > 0)
      .map((l) => ({ cost_item_id: l.cost_item_id, quantity: l.quantity, note: l.note })),
  });

  const create = useAction(() => rpc<string>('save_purchase_quotation', { p: payload() }), {
    success: 'Saved. Now add what each supplier quoted.',
    onSuccess: (newId) => navigate(`/purchasing/quotations/${newId}`),
  });

  const recordQuote = useAction(() => rpc<string>('record_supplier_quote', {
    p: {
      purchase_quotation_id: id,
      supplier_id: supplierId,
      quoted_on: isoDate(),
      delivery_days: deliveryDays || null,
      reference: reference || null,
      note: quoteNote || null,
      prices: (pq.data?.purchase_quotation_lines ?? []).map((l) => ({
        purchase_quotation_line_id: l.id,
        unit_price: prices[l.id]?.price ?? '0',
        available: prices[l.id]?.available ?? true,
      })),
    },
  }), {
    success: 'Supplier price saved',
    onSuccess: () => {
      setQuoting(false); setSupplierId(''); setDeliveryDays(''); setReference(''); setQuoteNote('');
      setPrices({});
      void compare.refetch(); void pq.refetch();
    },
  });

  const award = useAction(() => rpc<{ po_no: string; purchase_order_id: string; message: string }>(
    'award_supplier_quote', { p_supplier_quote_id: awarding!.supplier_quote_id, p_note: awardNote || null }), {
    success: (r) => r.message,
    onSuccess: (r) => { setAwarding(null); setAwardNote(''); navigate(`/purchasing/orders/${r.purchase_order_id}`); },
  });

  if (!creating && pq.isPending) return <Spinner />;

  if (creating) {
    const filled = lines.filter((l) => l.cost_item_id && Number(l.quantity) > 0).length;
    return (
      <div>
        <PageHeader back="/purchasing" title="New purchase quotation"
          subtitle="List what needs buying, then enter what each supplier quotes" />
        <div className="space-y-4">
          <Card title="What is needed">
            <div className="grid gap-4 sm:grid-cols-2">
              <Select label="Buying into which store" required value={locationId}
                onChange={(e) => setLocationId(e.target.value)}
                options={toOptions(locations.data, (l) => l.name)} />
              <Input label="Needed by" type="date" value={neededBy}
                onChange={(e) => setNeededBy(e.target.value)} />
            </div>
            <div className="mt-4">
              <Textarea label="Why it is being bought" rows={2} value={reason}
                onChange={(e) => setReason(e.target.value)} placeholder="Optional" />
            </div>
          </Card>

          <Card title="Items" actions={
            <Button variant="secondary" size="sm" icon={<Plus className="h-4 w-4" />}
              onClick={() => setLines([...lines, blankLine()])}>Add a row</Button>
          } bodyClassName="p-0">
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Item</th>
                  <th scope="col" className="w-32 px-3 py-2 text-right font-medium">Quantity</th>
                  <th scope="col" className="px-3 py-2 font-medium">Note</th>
                  <th scope="col" className="w-12 px-3 py-2" aria-label="Remove" />
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {lines.map((l, i) => (
                  <tr key={l.key}>
                    <td className="px-3 py-2">
                      <Select aria-label={`Item on row ${i + 1}`} value={l.cost_item_id} placeholder="Choose an item"
                        onChange={(e) => {
                          const next = [...lines];
                          next[i] = { ...l, cost_item_id: e.target.value };
                          if (i === lines.length - 1 && e.target.value) next.push(blankLine());
                          setLines(next);
                        }}
                        options={(costItems.data ?? [])
                          .filter((c) => c.id === l.cost_item_id || !lines.some((o) => o.cost_item_id === c.id))
                          .map((c) => ({ value: c.id, label: `${c.code} · ${c.name}` }))} />
                    </td>
                    <td className="px-3 py-2">
                      <Input aria-label={`Quantity on row ${i + 1}`} type="number" min="0" step="0.001"
                        className="text-right" value={l.quantity}
                        onChange={(e) => {
                          const next = [...lines];
                          next[i] = { ...l, quantity: e.target.value };
                          setLines(next);
                        }} />
                    </td>
                    <td className="px-3 py-2">
                      <Input aria-label={`Note on row ${i + 1}`} value={l.note} placeholder="Optional"
                        onChange={(e) => {
                          const next = [...lines];
                          next[i] = { ...l, note: e.target.value };
                          setLines(next);
                        }} />
                    </td>
                    <td className="px-3 py-2">
                      {lines.length > 1 ? (
                        <Button variant="ghost" size="sm" aria-label={`Remove row ${i + 1}`}
                          onClick={() => setLines(lines.filter((x) => x.key !== l.key))}>
                          <Trash2 className="h-4 w-4" />
                        </Button>
                      ) : null}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </Card>

          <Button loading={create.isPending} disabled={!filled || !locationId}
            onClick={() => create.mutate()}>Save and start getting prices</Button>
        </div>
      </div>
    );
  }

  const q = pq.data!;
  const open = ['draft', 'quoting'].includes(q.status);

  return (
    <div>
      <PageHeader back="/purchasing"
        title={<span className="font-mono">{q.pq_no}</span>}
        subtitle={<>
          {q.purchase_quotation_lines.length} {q.purchase_quotation_lines.length === 1 ? 'item' : 'items'}
          {q.needed_by ? ` · needed by ${formatDate(q.needed_by)}` : ''}
          {q.item_requisitions?.requisition_no ? <> · for <Link to={`/requisitions/${q.item_requisitions.id}`}
            className="font-mono text-brand-700 hover:underline">{q.item_requisitions.requisition_no}</Link></> : null}
        </>}
        actions={<>
          <Badge tone={TONE[q.status] ?? 'grey'}>{humanize(q.status)}</Badge>
          {open && mayBuy ? (
            <Button icon={<Plus className="h-4 w-4" />} onClick={() => {
              setQuoting(true);
              setPrices(Object.fromEntries(q.purchase_quotation_lines.map((l) => [l.id, { price: '', available: true }])));
            }}>Add a supplier price</Button>
          ) : null}
        </>} />

      {q.reason ? <p className="mb-4 text-sm text-stone-600">{q.reason}</p> : null}

      {grid.cols.length === 0 ? (
        <Card bodyClassName="p-4">
          <EmptyState title="No supplier prices yet"
            message="Add what each supplier quoted for these items. Once there are two or more, the cheapest price on each item is marked for you."
            action={open && mayBuy ? (
              <Button icon={<Plus className="h-4 w-4" />} onClick={() => {
                setQuoting(true);
                setPrices(Object.fromEntries(q.purchase_quotation_lines.map((l) => [l.id, { price: '', available: true }])));
              }}>Add a supplier price</Button>
            ) : undefined} />
          <div className="mt-6">
            <h3 className="mb-2 text-sm font-semibold text-stone-800">Items to price</h3>
            <ul className="divide-y divide-stone-100 text-sm">
              {q.purchase_quotation_lines.map((l) => (
                <li key={l.id} className="flex justify-between py-2">
                  <span>
                    <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                    {l.cost_items?.name}
                  </span>
                  <span className="tabular-nums">{formatNumber(l.quantity)} {l.cost_items?.unit_of_measure}</span>
                </li>
              ))}
            </ul>
          </div>
        </Card>
      ) : (
        <Card title="Supplier comparison" bodyClassName="overflow-x-auto p-0">
          <table className="min-w-full text-sm">
            <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
              <tr>
                <th scope="col" className="px-3 py-2 font-medium">Item</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Qty</th>
                {grid.cols.map(([sqId, c]) => (
                  <th key={sqId} scope="col" className="px-3 py-2 text-right font-medium">
                    {c.name}
                    {c.awarded ? <Badge tone="green" className="ml-1">Awarded</Badge> : null}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {grid.items.map(([lineId, item]) => (
                <tr key={lineId}>
                  <td className="px-3 py-2">
                    <span className="font-mono text-xs text-stone-500">{item.code}</span> {item.name}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">
                    {formatNumber(item.quantity)} {item.unit}
                  </td>
                  {grid.cols.map(([sqId]) => {
                    const c = grid.cell.get(`${lineId}:${sqId}`);
                    if (!c || c.unit_price === null) {
                      return <td key={sqId} className="px-3 py-2 text-right text-stone-400">not priced</td>;
                    }
                    if (!c.available) {
                      return <td key={sqId} className="px-3 py-2 text-right text-stone-400">none</td>;
                    }
                    return (
                      <td key={sqId} className={`px-3 py-2 text-right tabular-nums ${c.is_cheapest ? 'bg-emerald-50 font-semibold text-emerald-800' : ''}`}>
                        {formatGHS(c.line_total ?? 0)}
                        <span className="block text-xs font-normal text-stone-500">
                          {formatGHS(c.unit_price)} each
                        </span>
                      </td>
                    );
                  })}
                </tr>
              ))}
            </tbody>
            <tfoot className="border-t-2 border-stone-200 bg-stone-50">
              <tr>
                <th scope="row" className="px-3 py-2 text-left font-semibold">Total</th>
                <td />
                {grid.cols.map(([sqId, c]) => (
                  <td key={sqId} className="px-3 py-2 text-right font-semibold tabular-nums">
                    {formatGHS(c.total)}
                    <span className="block text-xs font-normal text-stone-500">
                      {c.days !== null ? `${c.days} day${c.days === 1 ? '' : 's'}` : 'no lead time'}
                      {!c.complete ? ' · partial' : ''}
                    </span>
                  </td>
                ))}
              </tr>
              {open && mayBuy ? (
                <tr>
                  <td colSpan={2} className="px-3 py-2 text-xs text-stone-500">
                    Awarding raises a purchase order, which still needs approval.
                  </td>
                  {grid.cols.map(([sqId, c]) => {
                    const any = (compare.data ?? []).find((r) => r.supplier_quote_id === sqId);
                    return (
                      <td key={sqId} className="px-3 py-2 text-right">
                        <Button size="sm" variant={c.total === Math.min(...grid.cols.map(([, x]) => x.total)) ? 'primary' : 'secondary'}
                          icon={<Award className="h-4 w-4" />}
                          onClick={() => { if (any) { setAwarding(any); setAwardNote(''); } }}>
                          Award
                        </Button>
                      </td>
                    );
                  })}
                </tr>
              ) : null}
            </tfoot>
          </table>
        </Card>
      )}

      <Modal open={quoting} onClose={() => setQuoting(false)} size="lg"
        title="What did this supplier quote?"
        footer={<>
          <Button variant="secondary" onClick={() => setQuoting(false)}>Cancel</Button>
          <Button loading={recordQuote.isPending} disabled={!supplierId}
            onClick={() => recordQuote.mutate()}>Save the price</Button>
        </>}>
        <div className="grid gap-4 sm:grid-cols-2">
          <Select label="Supplier" required value={supplierId} placeholder="Choose a supplier"
            onChange={(e) => setSupplierId(e.target.value)}
            options={toOptions(suppliers.data, (s) => s.name)} />
          <Input label="Days to deliver" type="number" min="0" value={deliveryDays}
            onChange={(e) => setDeliveryDays(e.target.value)} placeholder="Optional" />
          <Input label="Their quote reference" value={reference}
            onChange={(e) => setReference(e.target.value)} placeholder="Optional" />
          <Input label="Note" value={quoteNote} onChange={(e) => setQuoteNote(e.target.value)}
            placeholder="Optional" />
        </div>

        <table className="mt-4 min-w-full text-sm">
          <thead className="text-left text-xs uppercase tracking-wide text-stone-500">
            <tr>
              <th scope="col" className="py-2 font-medium">Item</th>
              <th scope="col" className="py-2 text-right font-medium">Qty</th>
              <th scope="col" className="w-32 py-2 text-right font-medium">Unit price</th>
              <th scope="col" className="w-28 py-2 font-medium">Have it?</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-stone-100">
            {q.purchase_quotation_lines.map((l) => (
              <tr key={l.id}>
                <td className="py-2">
                  <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                  {l.cost_items?.name}
                </td>
                <td className="py-2 text-right tabular-nums">
                  {formatNumber(l.quantity)} {l.cost_items?.unit_of_measure}
                </td>
                <td className="py-2">
                  <Input aria-label={`Unit price for ${l.cost_items?.name}`} type="number" min="0" step="0.01"
                    className="text-right" disabled={prices[l.id]?.available === false}
                    value={prices[l.id]?.price ?? ''}
                    onChange={(e) => setPrices({
                      ...prices,
                      [l.id]: { price: e.target.value, available: prices[l.id]?.available ?? true },
                    })} />
                </td>
                <td className="py-2">
                  <Checkbox label="In stock" checked={prices[l.id]?.available ?? true}
                    onChange={(e) => setPrices({
                      ...prices,
                      [l.id]: { price: prices[l.id]?.price ?? '', available: e.target.checked },
                    })} />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
        <p className="mt-2 text-xs text-stone-500">
          Untick &ldquo;in stock&rdquo; for anything this supplier cannot supply, so the comparison
          shows it as unavailable rather than as a missing price.
        </p>
      </Modal>

      <Modal open={!!awarding} onClose={() => setAwarding(null)} size="sm"
        title={`Award to ${awarding?.supplier_name ?? 'this supplier'}?`}
        footer={<>
          <Button variant="secondary" onClick={() => setAwarding(null)}>Cancel</Button>
          <Button loading={award.isPending} onClick={() => award.mutate()}>Award and raise the order</Button>
        </>}>
        <p className="text-sm text-stone-700">
          This raises a purchase order for {formatGHS(awarding?.supplier_total ?? 0)}. It still has to
          be approved before you order anything. Any item this supplier cannot supply is left off, so
          you can buy it elsewhere.
        </p>
        <div className="mt-3">
          <Textarea label="Why this supplier" rows={2} value={awardNote}
            onChange={(e) => setAwardNote(e.target.value)}
            hint="Shown to whoever approves the order." />
        </div>
      </Modal>
    </div>
  );
}
