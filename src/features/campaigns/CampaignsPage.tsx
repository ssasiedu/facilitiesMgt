import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Megaphone, Plus, Send, Trash2 } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { formatDateTime, humanize, smsSegments } from '@/lib/format';
import { useAuth } from '@/lib/auth';
import { hasAny } from '@/lib/permissions';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { Modal } from '@/components/ui/Modal';
import { Spinner } from '@/components/ui/Spinner';
import { EmptyState } from '@/components/ui/EmptyState';
import { AudienceBuilder } from './AudienceBuilder';
import { useAudiencePreview, type Audience } from './audience';

interface Row {
  id: string; campaign_no: string | null; name: string; channel: string; is_marketing: boolean;
  status: string; body: string; subject: string | null; audience: Audience;
  matched_count: number | null; queued_count: number | null; skipped_count: number | null;
  sent_at: string | null; created_at: string;
  profiles: { full_name: string | null } | null;
}

const TONE: Record<string, 'green' | 'red' | 'amber' | 'grey' | 'blue'> = {
  draft: 'grey', sending: 'amber', sent: 'green', cancelled: 'grey',
};

/**
 * Sending one message to many customers.
 *
 * The shape of this screen follows the risk: writing a campaign is cheap and reversible, sending it
 * is neither. So drafting is easy, and the send button sits behind the audience count, a reminder of
 * who is being left out, and - for anything marked as marketing - a note that it only reaches people
 * who agreed to hear from us. The count the person saw is passed back to the database with the send,
 * which refuses if the audience has moved since.
 */
export default function CampaignsPage() {
  const { roles } = useAuth();
  const canSend = hasAny(roles, 'manager');
  const canDraft = hasAny(roles, 'manager', 'sales_exec', 'ops_officer');

  const [editing, setEditing] = useState<Row | 'new' | null>(null);
  const [name, setName] = useState('');
  const [channel, setChannel] = useState<'sms' | 'email' | 'both'>('sms');
  const [marketing, setMarketing] = useState(true);
  const [subject, setSubject] = useState('');
  const [body, setBody] = useState('');
  const [audience, setAudience] = useState<Audience>({});
  const [sending, setSending] = useState<Row | null>(null);

  const list = useQuery({
    queryKey: ['campaigns'],
    queryFn: async () => check(await supabase
      .from('campaigns')
      .select('id, campaign_no, name, channel, is_marketing, status, body, subject, audience, '
        + 'matched_count, queued_count, skipped_count, sent_at, created_at, '
        + 'profiles!campaigns_created_by_fkey(full_name)')
      .order('created_at', { ascending: false })
      .limit(100)) as unknown as Row[],
  });

  const sendPreview = useAudiencePreview(sending?.audience ?? {}, sending?.is_marketing ?? false);

  const open = (row: Row | 'new') => {
    if (row === 'new') {
      setName(''); setChannel('sms'); setMarketing(true); setSubject(''); setBody(''); setAudience({});
    } else {
      setName(row.name); setChannel(row.channel as 'sms' | 'email' | 'both');
      setMarketing(row.is_marketing); setSubject(row.subject ?? '');
      setBody(row.body); setAudience(row.audience ?? {});
    }
    setEditing(row);
  };

  const save = useAction(() => rpc<string>('save_campaign', {
    p: {
      id: editing && editing !== 'new' ? editing.id : null,
      name, channel, is_marketing: marketing,
      subject: subject || null, body, audience,
    },
  }), {
    success: 'Saved as a draft', onSuccess: () => { setEditing(null); void list.refetch(); },
  });

  const send = useAction(() => rpc<{ message: string }>('send_campaign', {
    p_campaign_id: sending!.id,
    p_expected_count: sendPreview.data?.matched ?? null,
  }), {
    success: (r) => r.message,
    onSuccess: () => { setSending(null); void list.refetch(); },
  });

  const cancel = useAction((id: string) => rpc('cancel_campaign', { p_campaign_id: id }), {
    success: 'Cancelled', onSuccess: () => void list.refetch(),
  });

  const seg = smsSegments(body || '');

  if (editing) {
    const isNew = editing === 'new';
    return (
      <div>
        <PageHeader title={isNew ? 'New campaign' : editing.name} back="/campaigns"
          subtitle="Write it, check who it reaches, then send it" />

        <div className="space-y-4">
          <Card title="The message">
            <div className="grid gap-4 sm:grid-cols-3">
              <Input label="Name" required value={name} onChange={(e) => setName(e.target.value)}
                placeholder="December price notice" hint="For your own reference" />
              <Select label="Send by" value={channel}
                onChange={(e) => setChannel(e.target.value as 'sms' | 'email' | 'both')}
                options={[
                  { value: 'sms', label: 'Text message' },
                  { value: 'email', label: 'Email' },
                  { value: 'both', label: 'Both' },
                ]} />
              <Select label="What kind of message" value={marketing ? 'marketing' : 'service'}
                onChange={(e) => setMarketing(e.target.value === 'marketing')}
                options={[
                  { value: 'service', label: 'Service notice' },
                  { value: 'marketing', label: 'Offer or marketing' },
                ]} />
            </div>

            <p className="mt-2 text-sm text-stone-600">
              {marketing
                ? 'An offer only reaches customers who agreed to hear from us.'
                : 'A service notice reaches customers who have not asked us to stop texting them. Use this for things they need to know, not for offers.'}
            </p>

            {channel !== 'sms' ? (
              <div className="mt-4">
                <Input label="Email subject" value={subject} onChange={(e) => setSubject(e.target.value)}
                  placeholder="A message from us" />
              </div>
            ) : null}

            <div className="mt-4">
              <Textarea label="Message" rows={5} required value={body}
                onChange={(e) => setBody(e.target.value)}
                hint="Use {customer_name} and {company_name} to fill in each customer's own details."
                placeholder="Dear {customer_name}, our rates change from 1 January. {company_name}" />
              {channel !== 'email' ? (
                <p className="mt-1 text-xs text-stone-500">
                  {seg.characters} characters · {seg.segments} text message{seg.segments === 1 ? '' : 's'} each
                  {seg.unicode ? ' · uses special characters, which shortens each message' : ''}
                </p>
              ) : null}
            </div>
          </Card>

          <AudienceBuilder value={audience} onChange={setAudience} marketing={marketing} channel={channel} />

          <div className="flex flex-wrap gap-2">
            <Button loading={save.isPending} disabled={!name.trim() || !body.trim()}
              onClick={() => save.mutate()}>Save as draft</Button>
            <Button variant="secondary" onClick={() => setEditing(null)}>Back</Button>
            <span className="self-center text-sm text-stone-500">
              Saving does not send anything. You send it from the list.
            </span>
          </div>
        </div>
      </div>
    );
  }

  return (
    <div>
      <PageHeader title="Campaigns" subtitle="Messages sent to a group of customers"
        actions={canDraft
          ? <Button icon={<Plus className="h-4 w-4" />} onClick={() => open('new')}>New campaign</Button>
          : null} />

      {list.isPending ? <Spinner /> : null}
      {list.error ? <p className="text-sm text-red-700">{(list.error as Error).message}</p> : null}

      {!list.isPending && !list.error ? (
        list.data?.length ? (
          <Card bodyClassName="p-0">
            <table className="min-w-full text-sm">
              <thead className="bg-stone-50 text-left text-xs uppercase tracking-wide text-stone-500">
                <tr>
                  <th scope="col" className="px-3 py-2 font-medium">Campaign</th>
                  <th scope="col" className="px-3 py-2 font-medium">By</th>
                  <th scope="col" className="px-3 py-2 font-medium">Kind</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Sent</th>
                  <th scope="col" className="px-3 py-2 text-right font-medium">Skipped</th>
                  <th scope="col" className="px-3 py-2 font-medium">When</th>
                  <th scope="col" className="px-3 py-2 font-medium">Status</th>
                  <th scope="col" className="px-3 py-2" aria-label="Actions" />
                </tr>
              </thead>
              <tbody className="divide-y divide-stone-100">
                {list.data.map((c) => (
                  <tr key={c.id} className="hover:bg-stone-50">
                    <td className="px-3 py-2">
                      <button type="button" onClick={() => open(c)}
                        className="text-left font-medium text-brand-700 hover:underline">
                        {c.name}
                      </button>
                      <p className="font-mono text-xs text-stone-500">{c.campaign_no}</p>
                    </td>
                    <td className="px-3 py-2">{humanize(c.channel)}</td>
                    <td className="px-3 py-2">
                      {c.is_marketing ? <Badge tone="amber">Marketing</Badge> : <Badge tone="blue">Notice</Badge>}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{c.queued_count ?? '—'}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{c.skipped_count ?? '—'}</td>
                    <td className="whitespace-nowrap px-3 py-2 text-stone-600">
                      {c.sent_at ? formatDateTime(c.sent_at) : formatDateTime(c.created_at)}
                    </td>
                    <td className="px-3 py-2"><Badge tone={TONE[c.status] ?? 'grey'}>{humanize(c.status)}</Badge></td>
                    <td className="px-3 py-2 text-right">
                      {c.status === 'draft' && canSend ? (
                        <Button size="sm" icon={<Send className="h-4 w-4" />}
                          onClick={() => setSending(c)}>Send</Button>
                      ) : null}
                      {c.status === 'draft' && canDraft ? (
                        <Button size="sm" variant="ghost" aria-label={`Cancel ${c.name}`}
                          loading={cancel.isPending} onClick={() => cancel.mutate(c.id)}>
                          <Trash2 className="h-4 w-4" />
                        </Button>
                      ) : null}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </Card>
        ) : (
          <EmptyState title="No campaigns yet"
            message="A campaign sends one message to a group of customers - everyone in a zone, everyone who owes money, everyone on a contract."
            action={canDraft
              ? <Button icon={<Megaphone className="h-4 w-4" />} onClick={() => open('new')}>
                  Write the first one
                </Button>
              : undefined} />
        )
      ) : null}

      <Modal open={!!sending} onClose={() => setSending(null)} size="md"
        title={`Send "${sending?.name ?? ''}"?`}
        footer={<>
          <Button variant="secondary" onClick={() => setSending(null)}>Not yet</Button>
          <Button loading={send.isPending} disabled={!sendPreview.data || sendPreview.data.matched === 0}
            onClick={() => send.mutate()}>Send it now</Button>
        </>}>
        {sendPreview.isPending ? <Spinner /> : null}
        {sendPreview.data ? (
          <div className="space-y-3 text-sm">
            <p>
              This goes to{' '}
              <span className="font-semibold">
                {sending?.channel === 'email' ? sendPreview.data.email_reachable : sendPreview.data.sms_reachable}
              </span>{' '}
              of the {sendPreview.data.matched} customers who match.
            </p>

            {sendPreview.data.matched > (sending?.channel === 'email'
              ? sendPreview.data.email_reachable : sendPreview.data.sms_reachable) ? (
              <div className="rounded-lg bg-stone-50 p-3">
                <p className="font-medium">Not getting it</p>
                <ul className="mt-1 space-y-0.5 text-stone-600">
                  {sendPreview.data.no_phone > 0 && sending?.channel !== 'email'
                    ? <li>{sendPreview.data.no_phone} have no phone number</li> : null}
                  {sendPreview.data.opted_out_of_sms > 0 && sending?.channel !== 'email'
                    ? <li>{sendPreview.data.opted_out_of_sms} asked not to be texted</li> : null}
                  {sending?.is_marketing && sendPreview.data.no_marketing_consent > 0
                    ? <li>{sendPreview.data.no_marketing_consent} have not agreed to marketing</li> : null}
                </ul>
              </div>
            ) : null}

            <p className="rounded-lg bg-amber-50 p-3 text-amber-900">
              Messages cannot be recalled once they go out, and each text is charged.
            </p>

            <div>
              <p className="text-stone-500">What they will read</p>
              <p className="mt-1 whitespace-pre-wrap rounded-lg border border-stone-200 p-2">
                {(sending?.body ?? '').replace(/\{customer_name\}/g, 'Ama Mensah')
                  .replace(/\{company_name\}/g, 'us')}
              </p>
            </div>
          </div>
        ) : null}
      </Modal>
    </div>
  );
}
