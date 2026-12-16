import { useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/lib/supabaseClient';
import { check, useAction } from '@/lib/rpc';
import { humanize } from '@/lib/format';
import { Card } from '@/components/ui/Card';
import { Select } from '@/components/ui/Select';
import { Checkbox } from '@/components/ui/Checkbox';
import { Spinner } from '@/components/ui/Spinner';

/** Every kind of document that can be sent for approval, in the order people meet them. */
const DOC_TYPES: { value: string; label: string; note: string }[] = [
  { value: 'estimate', label: 'Estimates', note: 'Sent when the margin is below the threshold' },
  { value: 'job_order', label: 'Job orders', note: 'Sent when a job is submitted for scheduling' },
  { value: 'contract', label: 'Contracts', note: 'Sent before a contract starts billing' },
  { value: 'supplier_bill', label: 'Supplier bills', note: 'Sent before a bill is posted to the ledger' },
  { value: 'expense', label: 'Expenses', note: 'Sent before an expense is posted' },
  { value: 'item_requisition', label: 'Item requisitions', note: 'Sent when stock is requested' },
  { value: 'damaged_goods', label: 'Damaged goods', note: 'Sent before stock is written off' },
  { value: 'purchase_order', label: 'Purchase orders', note: 'Sent before buying from a supplier' },
];

interface Route { id: string; doc_type: string; approver_profile_id: string; notify_sms: boolean; active: boolean }
interface Approver { id: string; full_name: string | null; phone: string | null }

/**
 * Who approves what.
 *
 * Only managers appear in the lists: an approver who cannot carry out the approval would leave
 * the document stuck in their inbox, refusing every time they pressed the button. The database
 * refuses such a route too, so this is a convenience rather than the rule itself.
 */
export function ApprovalRoutesCard() {
  const qc = useQueryClient();

  const routes = useQuery({
    queryKey: ['approval_routes'],
    queryFn: async () => check(await supabase.from('approval_routes')
      .select('id, doc_type, approver_profile_id, notify_sms, active')) as Route[],
  });

  const approvers = useQuery({
    queryKey: ['approval_routes', 'approvers'],
    queryFn: async () => {
      const rows = check(await supabase.from('user_roles')
        .select('profile:profiles!user_roles_profile_id_fkey(id, full_name, phone), role_code')
        .in('role_code', ['manager', 'super_admin'])) as unknown as { profile: Approver | null }[];
      const seen = new Map<string, Approver>();
      for (const r of rows) if (r.profile) seen.set(r.profile.id, r.profile);
      return [...seen.values()].sort((a, b) => (a.full_name ?? '').localeCompare(b.full_name ?? ''));
    },
  });

  const refresh = () => void qc.invalidateQueries({ queryKey: ['approval_routes'] });

  const setApprover = useAction(
    async ({ docType, profileId }: { docType: string; profileId: string }) => {
      const existing = (routes.data ?? []).find((r) => r.doc_type === docType);
      if (!profileId) {
        if (existing) check(await supabase.from('approval_routes').delete().eq('id', existing.id));
        return;
      }
      if (existing) check(await supabase.from('approval_routes').update({ approver_profile_id: profileId }).eq('id', existing.id));
      else check(await supabase.from('approval_routes').insert({ doc_type: docType, approver_profile_id: profileId }));
    },
    { success: 'Approver set', onSuccess: refresh },
  );

  const setSms = useAction(
    async ({ id, on }: { id: string; on: boolean }) =>
      check(await supabase.from('approval_routes').update({ notify_sms: on }).eq('id', id)),
    { onSuccess: refresh },
  );

  const options = (approvers.data ?? []).map((a) => ({
    value: a.id,
    label: a.full_name ?? 'Unnamed',
    disabled: !a.phone,
  }));

  return (
    <Card className="mt-4" title="Who approves what">
      <p className="text-sm text-stone-600">
        Each kind of document goes to one manager. They are sent a text and find it under Approvals.
        Leave one unset and every manager is told instead, so nothing is ever submitted into silence.
      </p>

      {routes.isPending || approvers.isPending ? <div className="mt-4"><Spinner /></div> : (
        <div className="mt-4 divide-y divide-stone-100">
          {DOC_TYPES.map((d) => {
            const route = (routes.data ?? []).find((r) => r.doc_type === d.value);
            return (
              <div key={d.value} className="flex flex-wrap items-end gap-3 py-3">
                <div className="min-w-44 flex-1">
                  <div className="text-sm font-medium text-stone-800">{d.label}</div>
                  <div className="text-xs text-stone-500">{d.note}</div>
                </div>
                <Select className="w-56" aria-label={`Approver for ${d.label}`} placeholder="Every manager"
                  value={route?.approver_profile_id ?? ''} options={options}
                  onChange={(e) => setApprover.mutate({ docType: d.value, profileId: e.target.value })} />
                <div className="w-28">
                  {route ? (
                    <Checkbox label="Text them" checked={route.notify_sms}
                      onChange={(e) => setSms.mutate({ id: route.id, on: e.target.checked })} />
                  ) : null}
                </div>
              </div>
            );
          })}
        </div>
      )}

      {options.some((o) => o.disabled) ? (
        <p className="mt-3 rounded-lg bg-amber-50 p-2.5 text-xs text-amber-900">
          A manager with no phone number on their profile cannot be texted, so they are greyed out.
          Add a number under {humanize('users')} and they become selectable.
        </p>
      ) : null}
    </Card>
  );
}
