import { useEffect, useState } from 'react';
import { Link, useNavigate, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Ban, Plus, Send, Trash2 } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, formatNumber, humanize, isoDate } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { useCostItems, useStockLocations, toOptions } from '@/lib/lookups';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { Modal } from '@/components/ui/Modal';
import { Spinner } from '@/components/ui/Spinner';
import { AttachmentsPanel } from '@/components/ui/AttachmentsPanel';

interface LineRow { key: string; cost_item_id: string; quantity: string; cause: string; note: string }

const CAUSES = [
  { value: 'damaged', label: 'Damaged' },
  { value: 'expired', label: 'Past its date' },
  { value: 'spoiled', label: 'Spoiled' },
  { value: 'lost', label: 'Lost' },
  { value: 'stolen', label: 'Stolen' },
  { value: 'faulty_on_delivery', label: 'Faulty when delivered' },
  { value: 'other', label: 'Other' },
];

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey'> = {
  draft: 'grey', pending_approval: 'amber', approved: 'green', rejected: 'red', cancelled: 'grey',
};

const blankLine = (): LineRow => ({
  key: Math.random().toString(36).slice(2), cost_item_id: '', quantity: '', cause: 'damaged', note: '',
});

/**
 * Reporting damaged stock, with the photo that proves it.
 *
 * The write-off cannot be sent up without evidence and without a sentence saying what happened, and
 * nothing leaves the shelf until a manager approves it. Those two rules are enforced in the database,
 * not here - this screen simply explains them before the person hits the wall.
 *
 * Once it is approved the form turns into a read-only record, because an approved write-off has been
 * posted to the ledger.
 */
export default function DamageFormPage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const { roles, profile } = useAuth();
  const editing = !!id && id !== 'new';

  const costItems = useCostItems();
  const locations = useStockLocations();

  const [locationId, setLocationId] = useState('');
  const [discovered, setDiscovered] = useState(isoDate());
  const [circumstances, setCircumstances] = useState('');
  const [lines, setLines] = useState<LineRow[]>([blankLine(), blankLine()]);
  const [cancelling, setCancelling] = useState(false);
  const [reason, setReason] = useState('');
  const [savedId, setSavedId] = useState<string | null>(null);

  const report = useQuery({
    queryKey: ['damage-report', id],
    enabled: editing,
    queryFn: async () => check(await supabase
      .from('damage_reports')
      .select('*, stock_locations(name), profiles!damage_reports_reported_by_fkey(full_name), '
        + 'damage_report_lines(id, line_no, cost_item_id, quantity, unit_cost, amount, cause, note, cost_items(code, name, unit_of_measure))')
      .eq('id', id!)
      .single()) as unknown as {
        id: string; damage_no: string | null; status: string; status_reason: string | null;
        report_date: string; discovered_on: string | null; circumstances: string | null;
        stock_location_id: string; total_cost: number; reported_by: string | null;
        approved_at: string | null;
        stock_locations: { name: string } | null;
        profiles: { full_name: string | null } | null;
        damage_report_lines: {
          id: string; line_no: number; cost_item_id: string; quantity: number; unit_cost: number;
          amount: number; cause: string; note: string | null;
          cost_items: { code: string; name: string; unit_of_measure: string } | null;
        }[];
      },
  });

  const evidence = useQuery({
    queryKey: ['damage-evidence', id ?? savedId],
    enabled: !!(editing || savedId),
    queryFn: () => rpc<number>('damage_evidence_count', { p_damage_report_id: (id ?? savedId)! }),
  });

  useEffect(() => {
    const r = report.data;
    if (!r) return;
    setLocationId(r.stock_location_id);
    setDiscovered(r.discovered_on ?? r.report_date);
    setCircumstances(r.circumstances ?? '');
    const rows = [...r.damage_report_lines].sort((a, b) => a.line_no - b.line_no).map((l) => ({
      key: l.id, cost_item_id: l.cost_item_id, quantity: String(l.quantity),
      cause: l.cause, note: l.note ?? '',
    }));
    setLines(rows.length ? [...rows, blankLine()] : [blankLine(), blankLine()]);
  }, [report.data]);

  useEffect(() => {
    if (!locationId && locations.data?.length) {
      setLocationId((locations.data.find((l) => l.is_default) ?? locations.data[0]).id);
    }
  }, [locations.data, locationId]);

  // what the store holds, so the person can see what they are allowed to write off
  const levels = useQuery({
    queryKey: ['stock-levels', locationId],
    enabled: !!locationId,
    queryFn: async () => check(await supabase.from('stock_levels')
      .select('cost_item_id, quantity').eq('location_id', locationId)) as
      { cost_item_id: string; quantity: number }[],
  });
  const onHand = (itemId: string) => levels.data?.find((l) => l.cost_item_id === itemId)?.quantity ?? 0;

  const payload = () => ({
    id: editing ? id : savedId,
    stock_location_id: locationId || null,
    discovered_on: discovered || null,
    circumstances: circumstances || null,
    lines: lines
      .filter((l) => l.cost_item_id && Number(l.quantity) > 0)
      .map((l) => ({ cost_item_id: l.cost_item_id, quantity: l.quantity, cause: l.cause, note: l.note })),
  });

  const save = useAction(() => rpc<string>('save_damage_report', { p: payload() }), {
    success: 'Saved. Now attach a photo as evidence.',
    onSuccess: (newId) => {
      setSavedId(newId);
      if (!editing) navigate(`/store/damage/${newId}`);
      else { void report.refetch(); void evidence.refetch(); }
    },
  });

  const submit = useAction(() => rpc<string>('submit_damage_report', { p_damage_report_id: (id ?? savedId)! }), {
    success: (no) => `${no} sent for approval`,
    onSuccess: () => { void report.refetch(); },
  });

  const cancel = useAction(() => rpc('cancel_damage_report', {
    p_damage_report_id: id!, p_reason: reason,
  }), {
    success: 'Cancelled', onSuccess: () => { setCancelling(false); setReason(''); void report.refetch(); },
  });

  if (editing && report.isPending) return <Spinner />;

  const r = report.data;
  const readOnly = !!r && !['draft', 'rejected'].includes(r.status);
  const mine = profile?.id && r?.reported_by === profile.id;
  const mayCancel = !!r && !['approved', 'cancelled'].includes(r.status) && (mine || canEdit(roles, 'store'));

  const filled = lines.filter((l) => l.cost_item_id && Number(l.quantity) > 0).length;
  const value = lines.reduce((t, l) => {
    const item = costItems.data?.find((c) => c.id === l.cost_item_id);
    return t + (item && Number(l.quantity) > 0 ? Number(l.quantity) * Number(item.unit_cost) : 0);
  }, 0);

  // a saved report in draft can be submitted once there is a photo on it
  const canSubmit = !!r && ['draft', 'rejected'].includes(r.status)
    && (evidence.data ?? 0) > 0 && !!circumstances.trim() && filled > 0;

  return (
    <div>
      <PageHeader back="/store/damage"
        title={r?.damage_no ? <span className="font-mono">{r.damage_no}</span> : 'Report damaged items'}
        subtitle={readOnly
          ? `Reported by ${r?.profiles?.full_name ?? 'someone'} on ${formatDate(r!.report_date)}`
          : 'Nothing leaves the shelf until a manager approves this'}
        actions={<>
          {r ? <Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge> : null}
          {mayCancel ? (
            <Button variant="ghost" icon={<Ban className="h-4 w-4" />}
              onClick={() => { setCancelling(true); setReason(''); }}>Cancel</Button>
          ) : null}
        </>} />

      {r?.status === 'rejected' && r.status_reason ? (
        <Card className="mb-4">
          <p className="text-sm"><span className="font-medium text-red-700">Sent back:</span> {r.status_reason}</p>
        </Card>
      ) : null}

      {r?.status === 'approved' ? (
        <Card className="mb-4">
          <p className="text-sm">
            Approved on {formatDate(r.approved_at)}. {formatGHS(r.total_cost)} of stock has left the
            store and been posted to the ledger, so this record can no longer be changed.
          </p>
        </Card>
      ) : null}

      <div className="grid gap-4 lg:grid-cols-3">
        <div className="space-y-4 lg:col-span-2">
          <Card title="What happened">
            <div className="grid gap-4 sm:grid-cols-2">
              <Select label="Which store" required value={locationId} disabled={readOnly}
                onChange={(e) => setLocationId(e.target.value)}
                options={toOptions(locations.data, (l) => l.name)} />
              <Input label="When it was found" type="date" value={discovered} disabled={readOnly}
                onChange={(e) => setDiscovered(e.target.value)} />
            </div>
            <div className="mt-4">
              <Textarea label="How it happened" rows={3} required value={circumstances} disabled={readOnly}
                onChange={(e) => setCircumstances(e.target.value)}
                hint="The manager approving this may not have been there, so describe it plainly." />
            </div>
          </Card>

          <Card title="Items" actions={!readOnly ? (
            <Button variant="secondary" size="sm" icon={<Plus className="h-4 w-4" />}
              onClick={() => setLines([...lines, blankLine()])}>Add a row</Button>
          ) : null} bodyClassName="p-0">
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Item</th>
                  <th scope="col" className="w-28 px-3 py-2 text-right font-medium">Quantity</th>
                  <th scope="col" className="w-24 px-3 py-2 text-right font-medium">In store</th>
                  <th scope="col" className="w-44 px-3 py-2 font-medium">Why</th>
                  <th scope="col" className="px-3 py-2 font-medium">Note</th>
                  {!readOnly ? <th scope="col" className="w-12 px-3 py-2" aria-label="Remove" /> : null}
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {readOnly && r ? r.damage_report_lines.map((l) => (
                  <tr key={l.id}>
                    <td className="px-3 py-2">
                      <span className="font-mono text-xs text-stone-500">{l.cost_items?.code}</span>{' '}
                      {l.cost_items?.name}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      {formatNumber(l.quantity)} {l.cost_items?.unit_of_measure}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums text-stone-400">—</td>
                    <td className="px-3 py-2">{humanize(l.cause)}</td>
                    <td className="px-3 py-2 text-stone-600">{l.note ?? ''}</td>
                  </tr>
                )) : lines.map((l, i) => {
                  const item = costItems.data?.find((c) => c.id === l.cost_item_id);
                  const have = l.cost_item_id ? onHand(l.cost_item_id) : null;
                  const over = have !== null && Number(l.quantity) > have;
                  return (
                    <tr key={l.key}>
                      <td className="px-3 py-2">
                        <Select aria-label={`Item on row ${i + 1}`} value={l.cost_item_id}
                          placeholder="Choose an item"
                          onChange={(e) => {
                            const next = [...lines];
                            next[i] = { ...l, cost_item_id: e.target.value };
                            if (i === lines.length - 1 && e.target.value) next.push(blankLine());
                            setLines(next);
                          }}
                          options={(costItems.data ?? []).map((c) => ({ value: c.id, label: `${c.code} · ${c.name}` }))} />
                      </td>
                      <td className="px-3 py-2">
                        <Input aria-label={`Quantity on row ${i + 1}`} type="number" min="0" step="0.001"
                          className="text-right" value={l.quantity}
                          error={over ? 'More than the store has' : undefined}
                          onChange={(e) => {
                            const next = [...lines];
                            next[i] = { ...l, quantity: e.target.value };
                            setLines(next);
                          }} />
                        {item ? <p className="mt-1 text-xs text-stone-500">{item.unit_of_measure}</p> : null}
                      </td>
                      <td className="px-3 py-2 text-right tabular-nums text-stone-600">
                        {have === null ? '—' : formatNumber(have)}
                      </td>
                      <td className="px-3 py-2">
                        <Select aria-label={`Reason on row ${i + 1}`} value={l.cause}
                          onChange={(e) => {
                            const next = [...lines];
                            next[i] = { ...l, cause: e.target.value };
                            setLines(next);
                          }} options={CAUSES} />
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
                  );
                })}
              </tbody>
            </table>
            <p className="border-t border-stone-100 px-3 py-2 text-sm">
              <span className="text-stone-500">Value at catalogue cost:</span>{' '}
              <span className="font-semibold tabular-nums">
                {formatGHS(readOnly && r ? r.total_cost : value)}
              </span>
            </p>
          </Card>
        </div>

        <div className="space-y-4">
          <Card title={`Evidence${evidence.data ? ` (${evidence.data})` : ''}`}>
            {editing || savedId ? (
              <>
                <AttachmentsPanel entityType="damage_report" entityId={(id ?? savedId)!}
                  bucket="task-evidence" folder={`damage/${id ?? savedId}`} canUpload={!readOnly} />
                {!readOnly && (evidence.data ?? 0) === 0 ? (
                  <p className="mt-3 text-sm text-amber-800">
                    At least one photo is needed before this can go for approval.
                  </p>
                ) : null}
              </>
            ) : (
              <p className="text-sm text-stone-500">
                Save the report first, then attach the photos.
              </p>
            )}
          </Card>

          {!readOnly ? (
            <Card title="Next">
              <div className="space-y-2">
                <Button variant="secondary" className="w-full" loading={save.isPending}
                  disabled={!filled || !locationId} onClick={() => save.mutate()}>
                  {editing || savedId ? 'Save changes' : 'Save and add photos'}
                </Button>
                <Button className="w-full" icon={<Send className="h-4 w-4" />} loading={submit.isPending}
                  disabled={!canSubmit} onClick={() => submit.mutate()}>
                  Send for approval
                </Button>
                {!canSubmit && (editing || savedId) ? (
                  <p className="text-xs text-stone-500">
                    {!filled ? 'Add at least one item. '
                      : !circumstances.trim() ? 'Say how it happened. '
                        : (evidence.data ?? 0) === 0 ? 'Attach a photo as evidence. ' : ''}
                    Save any changes first.
                  </p>
                ) : null}
              </div>
            </Card>
          ) : null}

          {readOnly && r?.status === 'approved' ? (
            <Card title="Where it went">
              <p className="text-sm text-stone-600">
                The items came off the stock balance at {r.stock_locations?.name ?? 'the store'} and
                the cost was posted to Consumables.
              </p>
              <Link to="/supplies/stock" className="mt-2 inline-block text-sm text-brand-700 hover:underline">
                Open stock levels
              </Link>
            </Card>
          ) : null}
        </div>
      </div>

      <Modal open={cancelling} onClose={() => setCancelling(false)} size="sm"
        title={`Cancel ${r?.damage_no ?? 'this report'}?`}
        footer={<>
          <Button variant="secondary" onClick={() => setCancelling(false)}>Keep it</Button>
          <Button variant="danger" loading={cancel.isPending} disabled={!reason.trim()}
            onClick={() => cancel.mutate()}>Cancel the report</Button>
        </>}>
        <Textarea label="Why is it being cancelled?" rows={3} required value={reason}
          onChange={(e) => setReason(e.target.value)}
          hint="Use this when the items turned up, or the report was raised in error." />
      </Modal>
    </div>
  );
}
