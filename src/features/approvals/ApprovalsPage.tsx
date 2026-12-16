import { useState } from 'react';
import { Link } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { Check, X } from 'lucide-react';
import { rpc, useAction } from '@/lib/rpc';
import { formatDate, formatGHS, humanize } from '@/lib/format';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Modal } from '@/components/ui/Modal';
import { Textarea } from '@/components/ui/Textarea';
import { Tabs } from '@/components/ui/Tabs';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';

interface ApprovalRow {
  id: string; doc_type: string; doc_id: string; doc_no: string | null; summary: string | null;
  amount: number | null; link: string | null; requested_by_name: string | null;
  requested_at: string; status: string; decided_by_name: string | null;
  decided_at: string | null; reason: string | null;
}

interface MyRequestRow {
  id: string; doc_type: string; doc_no: string | null; summary: string | null; amount: number | null;
  link: string | null; status: string; approver_name: string | null;
  requested_at: string; decided_at: string | null; reason: string | null;
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey'> = {
  approved: 'green', rejected: 'red', pending: 'amber', cancelled: 'grey',
};

/**
 * Everything waiting on this person's decision, in one place.
 *
 * A document that needs approval used to notify every manager and then sit on its own screen,
 * so nobody owned it and the person who raised it could not tell whether it had been seen. Here
 * the routed approver sees their own queue, and the Raised by me tab answers the other half of
 * that question for everybody else.
 */
export default function ApprovalsPage() {
  const [tab, setTab] = useState<'pending' | 'decided' | 'mine'>('pending');
  const [rejecting, setRejecting] = useState<ApprovalRow | null>(null);
  const [reason, setReason] = useState('');

  const inbox = useQuery({
    queryKey: ['approvals', tab],
    enabled: tab !== 'mine',
    queryFn: () => rpc<ApprovalRow[]>('my_approvals', { p_status: tab === 'pending' ? 'pending' : 'approved' }),
  });

  const decided = useQuery({
    queryKey: ['approvals', 'rejected'],
    enabled: tab === 'decided',
    queryFn: () => rpc<ApprovalRow[]>('my_approvals', { p_status: 'rejected' }),
  });

  const mine = useQuery({
    queryKey: ['approvals', 'mine'],
    enabled: tab === 'mine',
    queryFn: () => rpc<MyRequestRow[]>('my_requests', {}),
  });

  const refreshAll = () => {
    void inbox.refetch();
    void decided.refetch();
    void mine.refetch();
  };

  const approve = useAction((id: string) => rpc('decide_approval', { p_request_id: id, p_approve: true }), {
    success: 'Approved', onSuccess: refreshAll,
  });

  const reject = useAction(
    () => rpc('decide_approval', { p_request_id: rejecting!.id, p_approve: false, p_reason: reason }),
    { success: 'Rejected, and the person who raised it has been told',
      onSuccess: () => { setRejecting(null); setReason(''); refreshAll(); } },
  );

  // The two decided lists are fetched separately, so they are shown together here.
  const decidedRows = [...(inbox.data ?? []), ...(decided.data ?? [])]
    .sort((a, b) => (a.decided_at ?? '') < (b.decided_at ?? '') ? 1 : -1);

  const pending = tab === 'pending' ? (inbox.data ?? []) : [];
  const loading = tab === 'mine' ? mine.isPending : inbox.isPending;

  return (
    <div>
      <PageHeader title="Approvals"
        subtitle="What is waiting on you, and what you have asked others to decide" />

      <Tabs<'pending' | 'decided' | 'mine'> value={tab} onChange={setTab} tabs={[
        { value: 'pending', label: `Waiting on me${pending.length ? ` (${pending.length})` : ''}` },
        { value: 'decided', label: 'Already decided' },
        { value: 'mine', label: 'Raised by me' },
      ]} />

      <div className="mt-4">
        {loading ? <Spinner /> : null}

        {!loading && tab === 'pending' ? (
          pending.length ? (
            <div className="space-y-3">
              {pending.map((r) => (
                <Card key={r.id}>
                  <div className="flex flex-wrap items-start justify-between gap-3 p-4">
                    <div className="min-w-0">
                      <div className="flex flex-wrap items-center gap-2">
                        <Badge tone="grey">{humanize(r.doc_type)}</Badge>
                        {r.link
                          ? <Link to={r.link} className="font-mono text-sm text-brand-700 hover:underline">{r.doc_no}</Link>
                          : <span className="font-mono text-sm">{r.doc_no}</span>}
                        {r.amount !== null ? <span className="font-semibold tabular-nums">{formatGHS(r.amount)}</span> : null}
                      </div>
                      {r.summary ? <p className="mt-1 text-sm text-stone-700">{r.summary}</p> : null}
                      <p className="mt-1 text-xs text-stone-500">
                        Raised by {r.requested_by_name ?? 'someone'} on {formatDate(r.requested_at)}
                      </p>
                    </div>
                    <div className="flex shrink-0 gap-2">
                      <Button variant="secondary" icon={<X className="h-4 w-4" />}
                        onClick={() => { setRejecting(r); setReason(''); }}>Reject</Button>
                      <Button icon={<Check className="h-4 w-4" />} loading={approve.isPending}
                        onClick={() => approve.mutate(r.id)}>Approve</Button>
                    </div>
                  </div>
                </Card>
              ))}
            </div>
          ) : <EmptyState title="Nothing waiting on you"
                message="When a document is sent for your approval it appears here, and you are sent a text." />
        ) : null}

        {!loading && tab === 'decided' ? (
          decidedRows.length ? (
            <Card bodyClassName="p-0">
              <table className="min-w-full text-sm">
                <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                  <tr>
                    <th scope="col" className="px-3 py-2 font-medium">Decided</th>
                    <th scope="col" className="px-3 py-2 font-medium">Document</th>
                    <th scope="col" className="px-3 py-2 font-medium">Raised by</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Amount</th>
                    <th scope="col" className="px-3 py-2 font-medium">Outcome</th>
                    <th scope="col" className="px-3 py-2 font-medium">Reason</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-stone-100">
                  {decidedRows.map((r) => (
                    <tr key={r.id}>
                      <td className="whitespace-nowrap px-3 py-2">{r.decided_at ? formatDate(r.decided_at) : '—'}</td>
                      <td className="px-3 py-2">
                        <span className="font-mono text-xs">{r.doc_no}</span>
                        <span className="ml-1 text-xs text-stone-500">{humanize(r.doc_type)}</span>
                      </td>
                      <td className="px-3 py-2">{r.requested_by_name ?? '—'}</td>
                      <td className="px-3 py-2 text-right tabular-nums">{r.amount !== null ? formatGHS(r.amount) : '—'}</td>
                      <td className="px-3 py-2"><Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge></td>
                      <td className="px-3 py-2 text-stone-600">{r.reason ?? ''}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Card>
          ) : <EmptyState title="Nothing decided yet" message="Approvals you have dealt with appear here." />
        ) : null}

        {!loading && tab === 'mine' ? (
          mine.data?.length ? (
            <Card bodyClassName="p-0">
              <table className="min-w-full text-sm">
                <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                  <tr>
                    <th scope="col" className="px-3 py-2 font-medium">Raised</th>
                    <th scope="col" className="px-3 py-2 font-medium">Document</th>
                    <th scope="col" className="px-3 py-2 font-medium">With</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Amount</th>
                    <th scope="col" className="px-3 py-2 font-medium">Status</th>
                    <th scope="col" className="px-3 py-2 font-medium">Reason given</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-stone-100">
                  {mine.data.map((r) => (
                    <tr key={r.id}>
                      <td className="whitespace-nowrap px-3 py-2">{formatDate(r.requested_at)}</td>
                      <td className="px-3 py-2">
                        {r.link
                          ? <Link to={r.link} className="font-mono text-xs text-brand-700 hover:underline">{r.doc_no}</Link>
                          : <span className="font-mono text-xs">{r.doc_no}</span>}
                        <span className="ml-1 text-xs text-stone-500">{humanize(r.doc_type)}</span>
                      </td>
                      <td className="px-3 py-2">{r.approver_name ?? <span className="text-amber-700">Nobody set</span>}</td>
                      <td className="px-3 py-2 text-right tabular-nums">{r.amount !== null ? formatGHS(r.amount) : '—'}</td>
                      <td className="px-3 py-2"><Badge tone={TONE[r.status] ?? 'grey'}>{humanize(r.status)}</Badge></td>
                      <td className="px-3 py-2 text-stone-600">{r.reason ?? ''}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Card>
          ) : <EmptyState title="You have not sent anything for approval"
                message="Submit an estimate, contract or bill and its progress shows here." />
        ) : null}
      </div>

      <Modal open={!!rejecting} onClose={() => setRejecting(null)} size="sm"
        title={`Reject ${rejecting?.doc_no ?? 'this'}?`}
        footer={<>
          <Button variant="secondary" onClick={() => setRejecting(null)}>Cancel</Button>
          <Button loading={reject.isPending} disabled={!reason.trim()} onClick={() => reject.mutate()}>
            Reject
          </Button>
        </>}>
        <Textarea label="Why are you rejecting it?" rows={4} required value={reason}
          onChange={(e) => setReason(e.target.value)}
          hint="This is sent to the person who raised it, so say what needs to change." />
      </Modal>
    </div>
  );
}
