import { useEffect, useState } from 'react';
import { Link, useNavigate, useParams, useSearchParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Plus, Send, Trash2 } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatNumber, isoDate } from '@/lib/format';
import { useCostItems, useStockLocations, toOptions } from '@/lib/lookups';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { AsyncPicker } from '@/components/ui/AsyncPicker';
import { Spinner } from '@/components/ui/Spinner';

interface LineRow {
  key: string;
  cost_item_id: string;
  quantity_requested: string;
  note: string;
}

interface Availability {
  line_id: string; cost_item_id: string; item_code: string; item_name: string; unit: string;
  quantity_requested: number; quantity_approved: number | null; quantity_issued: number;
  quantity_on_hand: number; shortfall: number;
}

const blankLine = (): LineRow => ({
  key: Math.random().toString(36).slice(2), cost_item_id: '', quantity_requested: '', note: '',
});

/**
 * Raising a request for items: one form, as many items as the site needs.
 *
 * This is the list view asked for in change 6. Everything - the header and every line - is sent to
 * save_requisition in a single call, so five items is one save rather than five, and the whole
 * thing either lands or it does not.
 *
 * The on-hand column is here rather than on the approver's screen because this is where it changes
 * what somebody does: an officer who can see there are only two drums left can ask for two now and
 * flag the rest, instead of a manager approving five and the store having to explain itself.
 */
export default function RequisitionFormPage() {
  const { id } = useParams<{ id: string }>();
  const [params] = useSearchParams();
  const navigate = useNavigate();
  const editing = !!id && id !== 'new';

  const costItems = useCostItems();
  const locations = useStockLocations();

  const [purpose, setPurpose] = useState<'contract' | 'job_order' | 'general'>(
    (params.get('purpose') as 'contract' | 'job_order' | 'general') ?? 'contract');
  const [contractId, setContractId] = useState<string | null>(params.get('contract') ?? null);
  const [contractLabel, setContractLabel] = useState<string | null>(null);
  const [jobOrderId, setJobOrderId] = useState<string | null>(null);
  const [jobLabel, setJobLabel] = useState<string | null>(null);
  const [siteId, setSiteId] = useState('');
  const [locationId, setLocationId] = useState('');
  const [neededBy, setNeededBy] = useState(isoDate(new Date(Date.now() + 3 * 864e5)));
  const [reason, setReason] = useState('');
  const [lines, setLines] = useState<LineRow[]>([blankLine(), blankLine(), blankLine()]);

  // an existing draft is loaded into the same form, so editing and raising look identical
  const existing = useQuery({
    queryKey: ['requisition', id],
    enabled: editing,
    queryFn: async () => check(await supabase
      .from('item_requisitions')
      .select('*, contracts(title), job_orders(job_no), requisition_lines(*)')
      .eq('id', id!)
      .single()) as unknown as {
        purpose: 'contract' | 'job_order' | 'general'; contract_id: string | null; job_order_id: string | null;
        site_id: string | null; stock_location_id: string | null; needed_by: string | null; reason: string | null;
        status: string; contracts: { title: string } | null; job_orders: { job_no: string | null } | null;
        requisition_lines: { id: string; cost_item_id: string; quantity_requested: number; note: string | null; line_no: number }[];
      },
  });

  useEffect(() => {
    const r = existing.data;
    if (!r) return;
    setPurpose(r.purpose);
    setContractId(r.contract_id);
    setContractLabel(r.contracts?.title ?? null);
    setJobOrderId(r.job_order_id);
    setJobLabel(r.job_orders?.job_no ?? null);
    setSiteId(r.site_id ?? '');
    setLocationId(r.stock_location_id ?? '');
    setNeededBy(r.needed_by ?? '');
    setReason(r.reason ?? '');
    const rows = [...r.requisition_lines].sort((a, b) => a.line_no - b.line_no).map((l) => ({
      key: l.id, cost_item_id: l.cost_item_id,
      quantity_requested: String(l.quantity_requested), note: l.note ?? '',
    }));
    setLines(rows.length ? [...rows, blankLine()] : [blankLine(), blankLine(), blankLine()]);
  }, [existing.data]);

  // a default store so the officer does not have to choose one on the common path
  useEffect(() => {
    if (!locationId && locations.data?.length) {
      setLocationId((locations.data.find((l) => l.is_default) ?? locations.data[0]).id);
    }
  }, [locations.data, locationId]);

  const sites = useQuery({
    queryKey: ['contract-sites', contractId],
    enabled: !!contractId,
    queryFn: async () => check(await supabase.from('contract_sites').select('id, name')
      .eq('contract_id', contractId!).order('name')) as { id: string; name: string }[],
  });

  const availability = useQuery({
    queryKey: ['requisition-availability', id],
    enabled: editing,
    queryFn: () => rpc<Availability[]>('requisition_availability', { p_requisition_id: id! }),
  });

  const onHand = (costItemId: string) =>
    availability.data?.find((a) => a.cost_item_id === costItemId)?.quantity_on_hand ?? null;

  const payload = () => ({
    id: editing ? id : null,
    purpose,
    contract_id: purpose === 'contract' ? contractId : null,
    job_order_id: purpose === 'job_order' ? jobOrderId : null,
    site_id: purpose === 'contract' && siteId ? siteId : null,
    stock_location_id: locationId || null,
    needed_by: neededBy || null,
    reason: reason || null,
    lines: lines
      .filter((l) => l.cost_item_id && Number(l.quantity_requested) > 0)
      .map((l) => ({ cost_item_id: l.cost_item_id, quantity_requested: l.quantity_requested, note: l.note })),
  });

  const save = useAction(() => rpc<string>('save_requisition', { p: payload() }), {
    success: 'Saved as a draft',
    onSuccess: (newId) => { if (!editing) navigate(`/requisitions/${newId}`); else void availability.refetch(); },
  });

  const submit = useAction(async () => {
    const savedId = await rpc<string>('save_requisition', { p: payload() });
    return rpc<string>('submit_requisition', { p_requisition_id: savedId });
  }, {
    success: (no) => `${no} sent for approval`,
    onSuccess: () => navigate('/requisitions'),
  });

  const filled = lines.filter((l) => l.cost_item_id && Number(l.quantity_requested) > 0).length;
  const targetMissing = (purpose === 'contract' && !contractId) || (purpose === 'job_order' && !jobOrderId);
  const locked = editing && existing.data && !['draft', 'rejected'].includes(existing.data.status);

  if (editing && existing.isPending) return <Spinner />;

  if (locked) {
    return (
      <div>
        <PageHeader title="This request cannot be changed" back={`/requisitions/${id}`}
          subtitle="It has already been sent for approval. Open it to see where it has got to." />
        <Link to={`/requisitions/${id}`}><Button>Open the request</Button></Link>
      </div>
    );
  }

  return (
    <div>
      <PageHeader title={editing ? 'Edit request' : 'New item request'} back="/requisitions"
        subtitle="List everything the site or job needs. It goes to a manager, then to the store." />

      <div className="space-y-4">
        <Card title="What is it for">
          <div className="grid gap-4 sm:grid-cols-2">
            <Select label="This is for" required value={purpose}
              onChange={(e) => setPurpose(e.target.value as 'contract' | 'job_order' | 'general')}
              options={[
                { value: 'contract', label: 'A contract site' },
                { value: 'job_order', label: 'A one-off job' },
                { value: 'general', label: 'General store use' },
              ]} />

            {purpose === 'contract' ? (
              <AsyncPicker label="Contract" required queryKey="contracts-active"
                value={contractId} valueLabel={contractLabel}
                onChange={(v, item) => { setContractId(v); setContractLabel(item?.label ?? null); setSiteId(''); }}
                search={async (q) => {
                  const rows = check(await supabase.from('contracts')
                    .select('id, contract_no, title')
                    .eq('status', 'active').is('archived_at', null)
                    .ilike('title', `%${q}%`).order('title').limit(20)) as
                    { id: string; contract_no: string | null; title: string }[];
                  return rows.map((r) => ({ id: r.id, label: r.title, sub: r.contract_no }));
                }} />
            ) : null}

            {purpose === 'job_order' ? (
              <AsyncPicker label="Job order" required queryKey="jobs-open"
                value={jobOrderId} valueLabel={jobLabel}
                onChange={(v, item) => { setJobOrderId(v); setJobLabel(item?.label ?? null); }}
                search={async (q) => {
                  const rows = check(await supabase.from('job_orders')
                    .select('id, job_no, description')
                    .in('status', ['approved', 'scheduled', 'in_progress'])
                    .ilike('job_no', `%${q}%`).order('job_no', { ascending: false }).limit(20)) as
                    { id: string; job_no: string | null; description: string | null }[];
                  return rows.map((r) => ({ id: r.id, label: r.job_no ?? 'Job', sub: r.description }));
                }} />
            ) : null}

            {purpose === 'contract' && contractId && sites.data?.length ? (
              <Select label="Site" value={siteId} onChange={(e) => setSiteId(e.target.value)}
                placeholder="Any site on the contract"
                options={toOptions(sites.data, (r) => r.name)} />
            ) : null}

            <Select label="Take from which store" required value={locationId}
              onChange={(e) => setLocationId(e.target.value)}
              options={toOptions(locations.data, (r) => r.name)} />

            <Input label="Needed by" type="date" value={neededBy} onChange={(e) => setNeededBy(e.target.value)}
              hint="The manager and the store keeper both see this" />
          </div>

          <div className="mt-4">
            <Textarea label="Why these items are needed" rows={2} value={reason}
              onChange={(e) => setReason(e.target.value)}
              required={purpose === 'general'}
              hint={purpose === 'general'
                ? 'A general request has no contract or job to explain it, so say what it is for.'
                : 'Optional. Helpful when the quantities are unusual.'} />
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
                <th scope="col" className="w-28 px-3 py-2 text-right font-medium">Quantity</th>
                <th scope="col" className="w-28 px-3 py-2 text-right font-medium">In store</th>
                <th scope="col" className="px-3 py-2 font-medium">Note</th>
                <th scope="col" className="w-12 px-3 py-2" aria-label="Remove" />
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {lines.map((l, i) => {
                const item = costItems.data?.find((c) => c.id === l.cost_item_id);
                const have = l.cost_item_id ? onHand(l.cost_item_id) : null;
                const short = have !== null && Number(l.quantity_requested) > have;
                return (
                  <tr key={l.key}>
                    <td className="px-3 py-2">
                      <Select aria-label={`Item on row ${i + 1}`} value={l.cost_item_id}
                        placeholder="Choose an item"
                        onChange={(e) => {
                          const next = [...lines];
                          next[i] = { ...l, cost_item_id: e.target.value };
                          // typing into the last row opens another, so the list never runs out
                          if (i === lines.length - 1 && e.target.value) next.push(blankLine());
                          setLines(next);
                        }}
                        options={(costItems.data ?? [])
                          .filter((c) => c.id === l.cost_item_id
                            || !lines.some((o) => o.cost_item_id === c.id))
                          .map((c) => ({ value: c.id, label: `${c.code} · ${c.name}` }))} />
                    </td>
                    <td className="px-3 py-2">
                      <Input aria-label={`Quantity on row ${i + 1}`} type="number" min="0" step="0.001"
                        className="text-right"
                        value={l.quantity_requested}
                        onChange={(e) => {
                          const next = [...lines];
                          next[i] = { ...l, quantity_requested: e.target.value };
                          setLines(next);
                        }} />
                      {item ? <p className="mt-1 text-xs text-stone-500">{item.unit_of_measure}</p> : null}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      {have === null ? <span className="text-stone-400">—</span> : (
                        <span className={short ? 'font-medium text-amber-700' : 'text-stone-600'}>
                          {formatNumber(have)}
                        </span>
                      )}
                    </td>
                    <td className="px-3 py-2">
                      <Input aria-label={`Note on row ${i + 1}`} value={l.note}
                        placeholder="Optional"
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
                );
              })}
            </tbody>
          </table>
        </Card>

        {editing && availability.data?.some((a) => a.shortfall > 0) ? (
          <p className="text-sm text-amber-800">
            Some of this is not in the store right now. You can still send it: the store keeper will
            issue what there is and buy the rest.
          </p>
        ) : null}

        <div className="flex flex-wrap gap-2">
          <Button variant="secondary" loading={save.isPending}
            disabled={!filled || targetMissing} onClick={() => save.mutate()}>
            Save as draft
          </Button>
          <Button icon={<Send className="h-4 w-4" />} loading={submit.isPending}
            disabled={!filled || targetMissing} onClick={() => submit.mutate()}>
            Send for approval
          </Button>
          {!filled ? <span className="self-center text-sm text-stone-500">Add at least one item</span> : null}
          {targetMissing
            ? <span className="self-center text-sm text-stone-500">
                Choose the {purpose === 'contract' ? 'contract' : 'job order'} this is for
              </span>
            : null}
        </div>
      </div>
    </div>
  );
}
