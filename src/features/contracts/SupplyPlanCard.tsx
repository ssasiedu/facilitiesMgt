import { useEffect, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { ClipboardList, FileDown, Plus, Trash2 } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatNumber, isoDate } from '@/lib/format';
import { useCostItems, toOptions } from '@/lib/lookups';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface PlanRow {
  plan_id: string; cost_item_id: string; item_code: string; item_name: string; unit: string;
  site_id: string | null; site_name: string | null;
  quantity_per_cycle: number; restock_days: number; last_supplied_on: string | null;
  due_on: string; days_to_go: number; never_supplied: boolean;
  quantity_on_hand: number; note: string | null; active: boolean;
}

interface DueRow {
  plan_id: string; cost_item_id: string; item_code: string; item_name: string; unit: string;
  site_name: string | null; quantity_per_cycle: number; restock_days: number;
  last_supplied_on: string | null; due_on: string; days_to_go: number; quantity_on_hand: number;
}

interface EditRow {
  key: string; cost_item_id: string; site_id: string; quantity_per_cycle: string;
  restock_days: string; last_supplied_on: string; note: string;
}

const blankRow = (): EditRow => ({
  key: Math.random().toString(36).slice(2), cost_item_id: '', site_id: '',
  quantity_per_cycle: '', restock_days: '30', last_supplied_on: '', note: '',
});

/**
 * What this contract is supposed to be supplied with, and when the next delivery falls due.
 *
 * A plan line is "20 litres of bleach, restock after 30 days". The clock runs from the day goods
 * actually reached the site, not from a date somebody typed, so the due dates stay honest even when
 * a delivery runs late.
 *
 * The button turns everything that is due into a draft requisition rather than ordering anything:
 * the officer still checks the quantities and sends it for approval, which keeps one person's
 * judgement in the loop between a calendar and the store.
 */
export function SupplyPlanCard({ contractId, canEditPlan, status }: {
  contractId: string; canEditPlan: boolean; status: string;
}) {
  const navigate = useNavigate();
  const costItems = useCostItems();
  const [editing, setEditing] = useState(false);
  const [rows, setRows] = useState<EditRow[]>([blankRow()]);

  /* Read through the function rather than the table: it works out the due date the same way the
     nightly reminder does, and it does so for a draft contract too - which is exactly when somebody
     is sitting here filling the plan in. */
  const plan = useQuery({
    queryKey: ['supply-plan', contractId],
    queryFn: () => rpc<PlanRow[]>('contract_supply_plan_rows', { p_contract_id: contractId }),
  });

  const due = useQuery({
    queryKey: ['restock-due', contractId],
    queryFn: async () => check(await supabase
      .from('v_contract_restock_due')
      .select('*')
      .eq('contract_id', contractId)) as unknown as DueRow[],
  });

  const sites = useQuery({
    queryKey: ['contract-sites', contractId],
    queryFn: async () => check(await supabase.from('contract_sites').select('id, name')
      .eq('contract_id', contractId).order('name')) as { id: string; name: string }[],
  });

  useEffect(() => {
    if (!editing || !plan.data) return;
    const existing = plan.data.map((p) => ({
      key: p.plan_id, cost_item_id: p.cost_item_id, site_id: p.site_id ?? '',
      quantity_per_cycle: String(p.quantity_per_cycle), restock_days: String(p.restock_days),
      last_supplied_on: p.last_supplied_on ?? '', note: p.note ?? '',
    }));
    setRows(existing.length ? [...existing, blankRow()] : [blankRow()]);
  }, [editing, plan.data]);

  const save = useAction(() => rpc<number>('save_contract_supply_plan', {
    p_contract_id: contractId,
    p_lines: rows
      .filter((r) => r.cost_item_id && Number(r.quantity_per_cycle) > 0 && Number(r.restock_days) > 0)
      .map((r) => ({
        cost_item_id: r.cost_item_id,
        site_id: r.site_id || null,
        quantity_per_cycle: r.quantity_per_cycle,
        restock_days: r.restock_days,
        last_supplied_on: r.last_supplied_on || null,
        note: r.note,
      })),
  }), {
    success: (n) => `${n} ${n === 1 ? 'item' : 'items'} on the supply plan`,
    onSuccess: () => { setEditing(false); void plan.refetch(); void due.refetch(); },
  });

  /* The consumables were already listed and costed on the estimate this contract came from.
     Copying them beats retyping a list nobody retypes accurately. */
  const fromEstimate = useAction(() => rpc<{ added: number; skipped: number; message: string }>(
    'supply_plan_from_estimate', { p_contract_id: contractId, p_restock_days: 30 }), {
    success: (r) => r.message,
    onSuccess: (r) => {
      void plan.refetch();
      void due.refetch();
      // land straight in the editor when there is something new to set intervals on
      if (r.added > 0) setEditing(true);
    },
  });

  const raise = useAction((daysAhead: number) => rpc<{
    created: boolean; requisition_id?: string; lines: number; message: string;
  }>('requisition_from_contract', { p_contract_id: contractId, p_days_ahead: daysAhead }), {
    success: (r) => r.message,
    onSuccess: (r) => { if (r.created && r.requisition_id) navigate(`/requisitions/${r.requisition_id}/edit`); },
  });

  const overdue = (due.data ?? []).filter((d) => d.days_to_go <= 0);
  const soon = (due.data ?? []).filter((d) => d.days_to_go > 0 && d.days_to_go <= 7);

  if (plan.isPending) return <Spinner />;

  if (editing) {
    return (
      <Card title="Supply plan" actions={
        <Button variant="secondary" size="sm" icon={<Plus className="h-4 w-4" />}
          onClick={() => setRows([...rows, blankRow()])}>Add a row</Button>
      } bodyClassName="p-0">
        <table className="min-w-full text-sm">
          <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
            <tr>
              <th scope="col" className="px-3 py-2 font-medium">Item</th>
              <th scope="col" className="w-28 px-3 py-2 text-right font-medium">Quantity</th>
              <th scope="col" className="w-32 px-3 py-2 text-right font-medium">Restock after</th>
              <th scope="col" className="w-40 px-3 py-2 font-medium">Last supplied</th>
              {sites.data?.length ? <th scope="col" className="w-40 px-3 py-2 font-medium">Site</th> : null}
              <th scope="col" className="px-3 py-2 font-medium">Note</th>
              <th scope="col" className="w-12 px-3 py-2" aria-label="Remove" />
            </tr>
          </thead>
          <tbody className="divide-y divide-stone-100">
            {rows.map((r, i) => {
              const item = costItems.data?.find((c) => c.id === r.cost_item_id);
              return (
                <tr key={r.key}>
                  <td className="px-3 py-2">
                    <Select aria-label={`Item on row ${i + 1}`} value={r.cost_item_id} placeholder="Choose an item"
                      onChange={(e) => {
                        const next = [...rows];
                        next[i] = { ...r, cost_item_id: e.target.value };
                        if (i === rows.length - 1 && e.target.value) next.push(blankRow());
                        setRows(next);
                      }}
                      options={(costItems.data ?? []).map((c) => ({ value: c.id, label: `${c.code} · ${c.name}` }))} />
                  </td>
                  <td className="px-3 py-2">
                    <Input aria-label={`Quantity on row ${i + 1}`} type="number" min="0" step="0.001"
                      className="text-right" value={r.quantity_per_cycle}
                      onChange={(e) => {
                        const next = [...rows];
                        next[i] = { ...r, quantity_per_cycle: e.target.value };
                        setRows(next);
                      }} />
                    {item ? <p className="mt-1 text-xs text-stone-500">{item.unit_of_measure}</p> : null}
                  </td>
                  <td className="px-3 py-2">
                    <Input aria-label={`Restock days on row ${i + 1}`} type="number" min="1" max="3650"
                      className="text-right" value={r.restock_days}
                      onChange={(e) => {
                        const next = [...rows];
                        next[i] = { ...r, restock_days: e.target.value };
                        setRows(next);
                      }} />
                    <p className="mt-1 text-xs text-stone-500">days</p>
                  </td>
                  <td className="px-3 py-2">
                    <Input aria-label={`Last supplied on row ${i + 1}`} type="date" max={isoDate()}
                      value={r.last_supplied_on}
                      onChange={(e) => {
                        const next = [...rows];
                        next[i] = { ...r, last_supplied_on: e.target.value };
                        setRows(next);
                      }} />
                    <p className="mt-1 text-xs text-stone-500">
                      {r.last_supplied_on ? 'counts from here' : 'due from contract start'}
                    </p>
                  </td>
                  {sites.data?.length ? (
                    <td className="px-3 py-2">
                      <Select aria-label={`Site on row ${i + 1}`} value={r.site_id} placeholder="Any site"
                        onChange={(e) => {
                          const next = [...rows];
                          next[i] = { ...r, site_id: e.target.value };
                          setRows(next);
                        }} options={toOptions(sites.data, (s) => s.name)} />
                    </td>
                  ) : null}
                  <td className="px-3 py-2">
                    <Input aria-label={`Note on row ${i + 1}`} value={r.note} placeholder="Optional"
                      onChange={(e) => {
                        const next = [...rows];
                        next[i] = { ...r, note: e.target.value };
                        setRows(next);
                      }} />
                  </td>
                  <td className="px-3 py-2">
                    {rows.length > 1 ? (
                      <Button variant="ghost" size="sm" aria-label={`Remove row ${i + 1}`}
                        onClick={() => setRows(rows.filter((x) => x.key !== r.key))}>
                        <Trash2 className="h-4 w-4" />
                      </Button>
                    ) : null}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
        <div className="flex flex-wrap items-center gap-2 border-t border-stone-100 px-3 py-3">
          <Button loading={save.isPending} onClick={() => save.mutate()}>Save the plan</Button>
          <Button variant="secondary" onClick={() => setEditing(false)}>Cancel</Button>
          <span className="text-xs text-stone-500">
            Set <strong>Last supplied</strong> to when the site last had the item, and the interval
            counts from there. Leave it empty only if they have genuinely had none, which falls due
            from the contract start date. A real delivery moves it on by itself.
            An item you take off the plan stops falling due but keeps its supply history.
          </span>
        </div>
      </Card>
    );
  }

  return (
    <div className="space-y-4">
      {overdue.length || soon.length ? (
        <Card title="Needing restock" actions={
          status === 'active' ? (
            <>
              <Button size="sm" icon={<ClipboardList className="h-4 w-4" />} loading={raise.isPending}
                onClick={() => raise.mutate(0)}>
                Raise a requisition{overdue.length ? ` (${overdue.length})` : ''}
              </Button>
              {soon.length ? (
                <Button size="sm" variant="secondary" loading={raise.isPending}
                  onClick={() => raise.mutate(7)}>Include the next 7 days</Button>
              ) : null}
            </>
          ) : null
        } bodyClassName="p-0">
          <table className="min-w-full text-sm">
            <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
              <tr>
                <th scope="col" className="px-3 py-2 font-medium">Item</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Due quantity</th>
                <th scope="col" className="px-3 py-2 font-medium">Due</th>
                <th scope="col" className="px-3 py-2 font-medium">Last supplied</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">In store</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {[...overdue, ...soon].map((d) => (
                <tr key={d.plan_id}>
                  <td className="px-3 py-2">
                    <span className="font-mono text-xs text-stone-500">{d.item_code}</span> {d.item_name}
                    {d.site_name ? <span className="block text-xs text-stone-500">{d.site_name}</span> : null}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">
                    {formatNumber(d.quantity_per_cycle)} {d.unit}
                  </td>
                  <td className="whitespace-nowrap px-3 py-2">
                    {d.days_to_go < 0
                      ? <Badge tone="red">{-d.days_to_go} days overdue</Badge>
                      : d.days_to_go === 0
                        ? <Badge tone="amber">Today</Badge>
                        : <span className="text-stone-600">{formatDate(d.due_on)}</span>}
                  </td>
                  <td className="whitespace-nowrap px-3 py-2 text-stone-600">
                    {d.last_supplied_on ? formatDate(d.last_supplied_on) : 'Never'}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">
                    <span className={d.quantity_on_hand < d.quantity_per_cycle ? 'text-amber-700' : 'text-stone-600'}>
                      {formatNumber(d.quantity_on_hand)}
                    </span>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </Card>
      ) : null}

      <Card title="Supply plan" actions={
        canEditPlan ? (
          <>
            <Button variant="secondary" size="sm" icon={<FileDown className="h-4 w-4" />}
              loading={fromEstimate.isPending} onClick={() => fromEstimate.mutate()}>
              Fill from the estimate
            </Button>
            {plan.data?.length && status === 'active' ? (
              <Button size="sm" icon={<ClipboardList className="h-4 w-4" />} loading={raise.isPending}
                onClick={() => raise.mutate(7)}>Raise a requisition</Button>
            ) : null}
            <Button variant="secondary" size="sm" onClick={() => setEditing(true)}>
              {plan.data?.length ? 'Edit the plan' : 'Set up the plan'}
            </Button>
          </>
        ) : null
      } bodyClassName={plan.data?.length ? 'p-0' : undefined}>
        {plan.data?.length ? (
          <table className="min-w-full text-sm">
            <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
              <tr>
                <th scope="col" className="px-3 py-2 font-medium">Item</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Each time</th>
                <th scope="col" className="px-3 py-2 text-right font-medium">Every</th>
                <th scope="col" className="px-3 py-2 font-medium">Last supplied</th>
                <th scope="col" className="px-3 py-2 font-medium">Next due</th>
                <th scope="col" className="px-3 py-2 font-medium">Note</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-stone-100">
              {plan.data.map((p) => (
                <tr key={p.plan_id}>
                  <td className="px-3 py-2">
                    <span className="font-mono text-xs text-stone-500">{p.item_code}</span>{' '}
                    {p.item_name}
                    {p.site_name ? <span className="block text-xs text-stone-500">{p.site_name}</span> : null}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">
                    {formatNumber(p.quantity_per_cycle)} {p.unit}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">{p.restock_days} days</td>
                  <td className="whitespace-nowrap px-3 py-2 text-stone-600">
                    {p.last_supplied_on ? formatDate(p.last_supplied_on) : (
                      <span title="Nothing recorded, so the first delivery falls due on the day the contract starts">
                        Not recorded
                      </span>
                    )}
                  </td>
                  {/* The date, then why it is that date - a bare "Due now" against a 300 day
                      interval reads as a fault rather than as "we have never sent them one". */}
                  <td className="whitespace-nowrap px-3 py-2">
                    {p.days_to_go < 0
                      ? <Badge tone="red">{formatDate(p.due_on)}</Badge>
                      : p.days_to_go === 0
                        ? <Badge tone="amber">Today</Badge>
                        : <span className="text-stone-700">{formatDate(p.due_on)}</span>}
                    {p.never_supplied ? (
                      <span className="block text-xs text-stone-500">
                        first delivery, from the contract start
                      </span>
                    ) : null}
                  </td>
                  <td className="px-3 py-2 text-stone-600">{p.note ?? ''}</td>
                </tr>
              ))}
            </tbody>
          </table>
        ) : (
          <EmptyState title="No supply plan yet"
            message="List what this contract gets and how many days each item lasts. The system then works out what is due and turns it into a requisition for you."
            action={canEditPlan ? (
              <div className="flex flex-wrap justify-center gap-2">
                <Button icon={<FileDown className="h-4 w-4" />} loading={fromEstimate.isPending}
                  onClick={() => fromEstimate.mutate()}>Fill from the estimate</Button>
                <Button variant="secondary" icon={<Plus className="h-4 w-4" />}
                  onClick={() => setEditing(true)}>Add them by hand</Button>
              </div>
            ) : undefined} />
        )}
      </Card>
    </div>
  );
}
