import { useState } from 'react';
import { Link, useNavigate, useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Ban, Pencil, Send, ShoppingCart, Truck } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, formatNumber, humanize } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { canEdit } from '@/lib/permissions';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Modal } from '@/components/ui/Modal';
import { Textarea } from '@/components/ui/Textarea';
import { Spinner } from '@/components/ui/Spinner';

interface Availability {
  line_id: string; cost_item_id: string; item_code: string; item_name: string; unit: string;
  quantity_requested: number; quantity_approved: number | null; quantity_issued: number;
  quantity_on_hand: number; shortfall: number;
}

interface Waybill {
  id: string; waybill_no: string | null; issue_date: string; received_by: string | null;
  vehicle_reg: string | null; destination: string | null; total_cost: number;
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  draft: 'grey', pending_approval: 'amber', approved: 'blue',
  part_issued: 'blue', issued: 'green', rejected: 'red', cancelled: 'grey',
};

/**
 * One request, and what has happened to it.
 *
 * The question this page exists to answer is "where has my request got to?" - so the approval
 * status, what has been handed over and what is still owed all sit on the same screen as the items.
 */
export default function RequisitionDetailPage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const { roles, profile } = useAuth();
  const [cancelling, setCancelling] = useState(false);
  const [reason, setReason] = useState('');

  const req = useQuery({
    queryKey: ['requisition', id],
    queryFn: async () => check(await supabase
      .from('item_requisitions')
      .select('*, contracts(id, title, contract_no), job_orders(id, job_no), '
        + 'contract_sites(name), stock_locations(name), '
        + 'profiles!item_requisitions_requested_by_fkey(full_name)')
      .eq('id', id!)
      .single()) as unknown as {
        id: string; requisition_no: string | null; purpose: string; status: string; status_reason: string | null;
        needed_by: string | null; reason: string | null; created_at: string; submitted_at: string | null;
        approved_at: string | null; issued_at: string | null; requested_by: string | null;
        contracts: { id: string; title: string; contract_no: string | null } | null;
        job_orders: { id: string; job_no: string | null } | null;
        contract_sites: { name: string } | null;
        stock_locations: { name: string } | null;
        profiles: { full_name: string | null } | null;
      },
  });

  const lines = useQuery({
    queryKey: ['requisition-availability', id],
    queryFn: () => rpc<Availability[]>('requisition_availability', { p_requisition_id: id! }),
  });

  const waybills = useQuery({
    queryKey: ['requisition-waybills', id],
    queryFn: async () => check(await supabase.from('goods_issues')
      .select('id, waybill_no, issue_date, received_by, vehicle_reg, destination, total_cost')
      .eq('requisition_id', id!).order('issue_date', { ascending: false })) as Waybill[],
  });

  const approval = useQuery({
    queryKey: ['approval-status', 'item_requisition', id],
    queryFn: () => rpc<{ status: string; approver_name: string | null; decided_at: string | null; reason: string | null }[]>(
      'approval_status', { p_doc_type: 'item_requisition', p_doc_id: id! }),
  });

  const refresh = () => { void req.refetch(); void lines.refetch(); void waybills.refetch(); void approval.refetch(); };

  const submit = useAction(() => rpc<string>('submit_requisition', { p_requisition_id: id! }), {
    success: (no) => `${no} sent for approval`, onSuccess: refresh,
  });

  const cancel = useAction(() => rpc('cancel_requisition', { p_requisition_id: id!, p_reason: reason }), {
    success: 'Cancelled', onSuccess: () => { setCancelling(false); setReason(''); refresh(); },
  });

  const buy = useAction(() => rpc<{ created: boolean; purchase_quotation_id?: string; message: string }>(
    'purchase_quotation_from_requisition', { p_requisition_id: id! }), {
    success: (r) => r.message,
    onSuccess: (r) => { if (r.created && r.purchase_quotation_id) navigate(`/purchasing/quotations/${r.purchase_quotation_id}`); },
  });

  if (req.isPending) return <Spinner />;
  if (req.error) return <p className="text-sm text-red-700">{(req.error as Error).message}</p>;

  const r = req.data!;
  const a = approval.data?.[0];
  const mine = profile?.id && r.requested_by === profile.id;
  const mayEdit = ['draft', 'rejected'].includes(r.status) && (mine || canEdit(roles, 'requisitions'));
  const mayIssue = canEdit(roles, 'store') && ['approved', 'part_issued'].includes(r.status);
  const mayBuy = canEdit(roles, 'purchasing') && ['approved', 'part_issued'].includes(r.status)
    && (lines.data ?? []).some((l) => l.shortfall > 0);
  const outstanding = (lines.data ?? []).reduce(
    (t, l) => t + Math.max((l.quantity_approved ?? l.quantity_requested) - l.quantity_issued, 0), 0);

  const what = r.purpose === 'contract'
    ? (r.contracts ? <Link to={`/contracts/${r.contracts.id}`} className="text-brand-700 hover:underline">{r.contracts.title}</Link> : 'A contract')
    : r.purpose === 'job_order'
      ? (r.job_orders ? <Link to={`/jobs/${r.job_orders.id}`} className="text-brand-700 hover:underline">{r.job_orders.job_no}</Link> : 'A job order')
      : (r.reason ?? 'General store use');

  return (
    <div>
      <PageHeader back="/requisitions"
        title={<span className="font-mono">{r.requisition_no ?? 'Draft request'}</span>}
        subtitle={<span>For {what}{r.contract_sites ? ` · ${r.contract_sites.name}` : ''}</span>}
        actions={<>
          <Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge>
          {mayEdit ? (
            <Link to={`/requisitions/${r.id}/edit`}>
              <Button variant="secondary" icon={<Pencil className="h-4 w-4" />}>Edit</Button>
            </Link>
          ) : null}
          {mayEdit ? (
            <Button icon={<Send className="h-4 w-4" />} loading={submit.isPending}
              onClick={() => submit.mutate()}>Send for approval</Button>
          ) : null}
          {mayIssue ? (
            <Link to={`/store/issue/${r.id}`}>
              <Button icon={<Truck className="h-4 w-4" />}>Issue items</Button>
            </Link>
          ) : null}
          {mayBuy ? (
            <Button variant="secondary" icon={<ShoppingCart className="h-4 w-4" />} loading={buy.isPending}
              onClick={() => buy.mutate()}>Buy what is short</Button>
          ) : null}
          {!['issued', 'cancelled'].includes(r.status) && (mine || canEdit(roles, 'requisitions')) ? (
            <Button variant="ghost" icon={<Ban className="h-4 w-4" />}
              onClick={() => { setCancelling(true); setReason(''); }}>Cancel</Button>
          ) : null}
        </>} />

      {r.status === 'rejected' && r.status_reason ? (
        <Card className="mb-4">
          <p className="text-sm"><span className="font-medium text-red-700">Sent back:</span> {r.status_reason}</p>
          <p className="mt-1 text-xs text-stone-500">Edit the request and send it again.</p>
        </Card>
      ) : null}

      {r.status === 'cancelled' && r.status_reason ? (
        <Card className="mb-4">
          <p className="text-sm"><span className="font-medium">Cancelled:</span> {r.status_reason}</p>
        </Card>
      ) : null}

      <div className="grid gap-4 lg:grid-cols-3">
        <div className="space-y-4 lg:col-span-2">
          <Card title="Items" bodyClassName="p-0">
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Item</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Asked for</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Approved</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Given out</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">In store</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {(lines.data ?? []).map((l) => (
                  <tr key={l.line_id}>
                    <td className="px-3 py-2">
                      <span className="font-mono text-xs text-stone-500">{l.item_code}</span>{' '}
                      {l.item_name}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatNumber(l.quantity_requested)} {l.unit}</td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      {l.quantity_approved === null
                        ? <span className="text-stone-400">—</span>
                        : <span className={l.quantity_approved < l.quantity_requested ? 'font-medium text-amber-700' : ''}>
                            {formatNumber(l.quantity_approved)}
                          </span>}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatNumber(l.quantity_issued)}</td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      <span className={l.shortfall > 0 ? 'font-medium text-amber-700' : 'text-stone-600'}>
                        {formatNumber(l.quantity_on_hand)}
                      </span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            {outstanding > 0 && ['approved', 'part_issued'].includes(r.status) ? (
              <p className="border-t border-stone-100 px-3 py-2 text-sm text-stone-600">
                {formatNumber(outstanding)} still to be handed over.
              </p>
            ) : null}
          </Card>

          {waybills.data?.length ? (
            <Card title="Handed over" bodyClassName="p-0">
              <table className="min-w-full text-sm">
                <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                  <tr>
                    <th scope="col" className="px-3 py-2 font-medium">Waybill</th>
                    <th scope="col" className="px-3 py-2 font-medium">Date</th>
                    <th scope="col" className="px-3 py-2 font-medium">Collected by</th>
                    <th scope="col" className="px-3 py-2 font-medium">Vehicle</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Value</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-stone-100">
                  {waybills.data.map((w) => (
                    <tr key={w.id}>
                      <td className="px-3 py-2">
                        <Link to={`/store/waybills/${w.id}`} className="font-mono text-xs text-brand-700 hover:underline">
                          {w.waybill_no}
                        </Link>
                      </td>
                      <td className="whitespace-nowrap px-3 py-2">{formatDate(w.issue_date)}</td>
                      <td className="px-3 py-2">{w.received_by ?? '—'}</td>
                      <td className="px-3 py-2">{w.vehicle_reg ?? '—'}</td>
                      <td className="px-3 py-2 text-right tabular-nums">{formatGHS(w.total_cost)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Card>
          ) : null}
        </div>

        <Card title="Progress">
          <dl className="space-y-3 text-sm">
            <div>
              <dt className="text-stone-500">Raised by</dt>
              <dd>{r.profiles?.full_name ?? '—'} on {formatDate(r.created_at)}</dd>
            </div>
            <div>
              <dt className="text-stone-500">Needed by</dt>
              <dd>{r.needed_by ? formatDate(r.needed_by) : 'Not stated'}</dd>
            </div>
            <div>
              <dt className="text-stone-500">From which store</dt>
              <dd>{r.stock_locations?.name ?? '—'}</dd>
            </div>
            <div>
              <dt className="text-stone-500">Approval</dt>
              <dd>
                {a
                  ? <>
                      <Badge tone={TONE[a.status] ?? 'grey'}>{humanize(a.status)}</Badge>
                      <span className="ml-2 text-stone-600">
                        {a.status === 'pending'
                          ? `with ${a.approver_name ?? 'a manager'}`
                          : a.decided_at ? `on ${formatDate(a.decided_at)}` : ''}
                      </span>
                      {a.reason ? <p className="mt-1 text-stone-600">{a.reason}</p> : null}
                    </>
                  : <span className="text-stone-500">Not sent yet</span>}
              </dd>
            </div>
            {r.issued_at ? (
              <div>
                <dt className="text-stone-500">Fully handed over</dt>
                <dd>{formatDate(r.issued_at)}</dd>
              </div>
            ) : null}
            {r.reason ? (
              <div>
                <dt className="text-stone-500">Reason given</dt>
                <dd className="text-stone-700">{r.reason}</dd>
              </div>
            ) : null}
          </dl>
        </Card>
      </div>

      <Modal open={cancelling} onClose={() => setCancelling(false)} size="sm"
        title={`Cancel ${r.requisition_no ?? 'this request'}?`}
        footer={<>
          <Button variant="secondary" onClick={() => setCancelling(false)}>Keep it</Button>
          <Button variant="danger" loading={cancel.isPending} disabled={!reason.trim()}
            onClick={() => cancel.mutate()}>Cancel the request</Button>
        </>}>
        <Textarea label="Why is it being cancelled?" rows={3} required value={reason}
          onChange={(e) => setReason(e.target.value)}
          hint="Anything already handed over stays on its waybill." />
      </Modal>
    </div>
  );
}
