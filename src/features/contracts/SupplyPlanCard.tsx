import { useEffect, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { ClipboardList, Plus, Trash2 } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatNumber } from '@/lib/format';
import { useCostItems, toOptions } from '@/lib/lookups';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface PlanRow {
  id: string; cost_item_id: string; site_id: string | null;
  quantity_per_cycle: number; restock_days: number;
  last_supplied_on: string | null; next_restock_on: string | null; note: string | null; active: boolean;
  cost_items: { code: string; name: string; unit_of_measure: string } | null;
  contract_sites: { name: string } | null;
}

interface DueRow {
  plan_id: string; cost_item_id: string; item_code: string; item_name: string; unit: string;
  site_name: string | null; quantity_per_cycle: number; restock_days: number;
  last_supplied_on: string | null; due_on: string; days_to_go: number; quantity_on_hand: number;
}

interface EditRow {
  key: string; cost_item_id: string; site_id: string; quantity_per_cycle: string; restock_days: string; note: string;
}

const blankRow = (): EditRow => ({
  key: Math.random().toString(36).slice(2), cost_item_id: '', site_id: '',
  quantity_per_cycle: '', restock_days: '30', note: '',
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

  const plan = useQuery({
    queryKey: ['supply-plan', contractId],
    queryFn: async () => check(await supabase
      .from('contract_supply_plan')
      .select('id, cost_item_id, site_id, quantity_per_cycle, restock_days, last_supplied_on, '
        + 'next_restock_on, note, active, cost_items(code, name, unit_of_measure), contract_sites(name)')
      .eq('contract_id', contractId)
      .eq('active', true)
      .order('created_at')) as unknown as PlanRow[],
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
      key: p.id, cost_item_id: p.cost_item_id, site_id: p.site_id ?? '',
      quantity_per_cycle: String(p.quantity_per_cycle), restock_days: String(p.restock_days),
      note: p.note ?? '',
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
        note: r.note,
      })),
  }), {
    success: (n) => `${n} ${n === 1 ? 'item' : 'items'} on the supply plan`,
    onSuccess: () => { setEditing(false); void plan.refetch(); void due.refetch(); },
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
          <Button variant="secondary" size="sm" onClick={() => setEditing(true)}>
            {plan.data?.length ? 'Edit the plan' : 'Set up the plan'}
          </Button>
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
                <tr key={p.id}>
                  <td className="px-3 py-2">
                    <span className="font-mono text-xs text-stone-500">{p.cost_items?.code}</span>{' '}
                    {p.cost_items?.name}
                    {p.contract_sites ? <span className="block text-xs text-stone-500">{p.contract_sites.name}</span> : null}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">
                    {formatNumber(p.quantity_per_cycle)} {p.cost_items?.unit_of_measure}
                  </td>
                  <td className="px-3 py-2 text-right tabular-nums">{p.restock_days} days</td>
                  <td className="whitespace-nowrap px-3 py-2 text-stone-600">
                    {p.last_supplied_on ? formatDate(p.last_supplied_on) : 'Never'}
                  </td>
                  <td className="whitespace-nowrap px-3 py-2">
                    {p.next_restock_on ? formatDate(p.next_restock_on) : <span className="text-amber-700">Due now</span>}
                  </td>
                  <td className="px-3 py-2 text-stone-600">{p.note ?? ''}</td>
                </tr>
              ))}
            </tbody>
          </table>
        ) : (
          <EmptyState title="No supply plan yet"
            message="List what this contract gets and how many days each item lasts. The system then works out what is due and turns it into a requisition for you."
            action={canEditPlan
              ? <Button onClick={() => setEditing(true)} icon={<Plus className="h-4 w-4" />}>Set up the plan</Button>
              : undefined} />
        )}
      </Card>
    </div>
  );
}
