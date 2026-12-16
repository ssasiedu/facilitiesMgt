import { useQuery } from '@tanstack/react-query';
import { Users } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check } from '@/lib/rpc';
import { formatGHS } from '@/lib/format';
import { useServices, useZones, toOptions } from '@/lib/lookups';
import { Card } from '@/components/ui/Card';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Checkbox } from '@/components/ui/Checkbox';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';
import { useAudiencePreview, type Audience } from './audience';

const SOURCES = [
  { value: 'call_in', label: 'Called in' },
  { value: 'walk_in', label: 'Walked in' },
  { value: 'sales_field', label: 'Sales visit' },
  { value: 'zonal_officer', label: 'Zonal officer' },
  { value: 'referral', label: 'Referral' },
  { value: 'website', label: 'Website' },
];

/**
 * Picking who a message or a survey goes to.
 *
 * The count sits beside the filter and moves as it is changed, because a bulk send is the one place
 * in this system where getting it wrong is expensive and cannot be taken back. And it shows what is
 * being left out, not just what is included: "412 match, 180 will get it" is the number somebody
 * needs to see before pressing send, otherwise they will assume it went to everyone.
 */
export function AudienceBuilder({ value, onChange, marketing, channel }: {
  value: Audience;
  onChange: (a: Audience) => void;
  marketing: boolean;
  channel: 'sms' | 'email' | 'both';
}) {
  const zones = useZones();
  const services = useServices();
  const preview = useAudiencePreview(value, marketing);

  const tags = useQuery({
    queryKey: ['customer-tags'],
    queryFn: async () => {
      const rows = check(await supabase.from('customers').select('tags').limit(1000)) as { tags: string[] }[];
      return [...new Set(rows.flatMap((r) => r.tags ?? []))].sort();
    },
  });

  const set = (patch: Partial<Audience>) => {
    const next = { ...value, ...patch };
    // an empty value means "do not narrow by this", so it is removed rather than sent as null
    for (const k of Object.keys(next) as (keyof Audience)[]) {
      const v = next[k];
      if (v === undefined || v === '' || v === false || (Array.isArray(v) && v.length === 0)) delete next[k];
    }
    onChange(next);
  };

  const p = preview.data;
  const reachable = channel === 'email' ? p?.email_reachable
    : channel === 'both' ? Math.max(p?.sms_reachable ?? 0, p?.email_reachable ?? 0)
      : p?.sms_reachable;

  return (
    <div className="grid gap-4 lg:grid-cols-3">
      <Card title="Who it goes to" className="lg:col-span-2">
        <div className="grid gap-4 sm:grid-cols-2">
          <Select label="Zone" value={value.zone_ids?.[0] ?? ''} placeholder="Every zone"
            onChange={(e) => set({ zone_ids: e.target.value ? [e.target.value] : [] })}
            options={toOptions(zones.data, (z) => z.name)} />

          <Select label="Customer type" value={value.customer_type ?? ''} placeholder="Both"
            onChange={(e) => set({ customer_type: e.target.value })}
            options={[
              { value: 'individual', label: 'Individuals' },
              { value: 'company', label: 'Companies' },
            ]} />

          <Select label="Has used this service" value={value.service_ids?.[0] ?? ''}
            placeholder="Any service"
            onChange={(e) => set({ service_ids: e.target.value ? [e.target.value] : [] })}
            options={toOptions(services.data, (s) => s.name)} />

          <Select label="How they came to us" value={value.sources?.[0] ?? ''} placeholder="Any way"
            onChange={(e) => set({ sources: e.target.value ? [e.target.value] : [] })}
            options={SOURCES} />

          {tags.data?.length ? (
            <Select label="Carrying the tag" value={value.tags?.[0] ?? ''} placeholder="Any or none"
              onChange={(e) => set({ tags: e.target.value ? [e.target.value] : [] })}
              options={tags.data.map((t) => ({ value: t, label: t }))} />
          ) : null}

          <Select label="Contract" value={value.has_contract === undefined ? '' : String(value.has_contract)}
            placeholder="Contract or not"
            onChange={(e) => set({
              has_contract: e.target.value === '' ? undefined : e.target.value === 'true',
            })}
            options={[
              { value: 'true', label: 'On a live contract' },
              { value: 'false', label: 'No live contract' },
            ]} />

          <Input label="Registered from" type="date" value={value.registered_from ?? ''}
            onChange={(e) => set({ registered_from: e.target.value })} />
          <Input label="Registered to" type="date" value={value.registered_to ?? ''}
            onChange={(e) => set({ registered_to: e.target.value })} />
        </div>

        <div className="mt-3 flex flex-wrap gap-4">
          <Checkbox label="Only customers who owe us something" checked={!!value.with_balance}
            onChange={(e) => set({ with_balance: e.target.checked })} />
          <Checkbox label="Only customers with something overdue" checked={!!value.only_overdue}
            onChange={(e) => set({ only_overdue: e.target.checked })} />
        </div>

        {Object.keys(value).length === 0 ? (
          <p className="mt-3 text-sm text-amber-800">
            No filter set, so this goes to every customer on the books.
          </p>
        ) : null}
      </Card>

      <Card title="How many">
        {preview.isPending ? <Spinner /> : null}
        {preview.error ? <p className="text-sm text-red-700">{(preview.error as Error).message}</p> : null}

        {p ? (
          <div className="space-y-3 text-sm">
            <div>
              <p className="flex items-center gap-1 text-stone-500">
                <Users className="h-4 w-4" />Match the filter
              </p>
              <p className="text-2xl font-semibold tabular-nums">{p.matched}</p>
            </div>

            <div>
              <p className="text-stone-500">Will actually get it</p>
              <p className={`text-2xl font-semibold tabular-nums ${reachable === 0 ? 'text-red-700' : ''}`}>
                {reachable ?? 0}
              </p>
              {channel === 'both' ? (
                <p className="text-xs text-stone-500">
                  {p.sms_reachable} by text, {p.email_reachable} by email
                </p>
              ) : null}
            </div>

            {p.matched > (reachable ?? 0) ? (
              <div className="rounded-lg bg-stone-50 p-2">
                <p className="font-medium text-stone-700">Left out</p>
                <ul className="mt-1 space-y-0.5 text-stone-600">
                  {channel !== 'email' && p.no_phone > 0 ? <li>{p.no_phone} have no phone number</li> : null}
                  {channel !== 'sms' && p.no_email > 0 ? <li>{p.no_email} have no email address</li> : null}
                  {channel !== 'email' && p.opted_out_of_sms > 0
                    ? <li>{p.opted_out_of_sms} asked not to be texted</li> : null}
                  {marketing && p.no_marketing_consent > 0
                    ? <li>{p.no_marketing_consent} have not agreed to marketing</li> : null}
                </ul>
              </div>
            ) : null}

            {value.with_balance || value.only_overdue ? (
              <p className="text-stone-600">
                They owe {formatGHS(p.total_owed)} between them
              </p>
            ) : null}

            {p.sample.length ? (
              <div>
                <p className="text-stone-500">First few</p>
                <ul className="mt-1 space-y-1">
                  {p.sample.slice(0, 8).map((c) => (
                    <li key={c.customer_id} className="flex items-center justify-between gap-2">
                      <span className="truncate">{c.name}</span>
                      {channel !== 'email' && !c.sms_opt_in ? <Badge tone="grey">No texts</Badge> : null}
                      {marketing && c.marketing_consent === false ? <Badge tone="grey">No consent</Badge> : null}
                    </li>
                  ))}
                </ul>
                {p.matched > 8 ? <p className="mt-1 text-xs text-stone-500">and {p.matched - 8} more</p> : null}
              </div>
            ) : null}
          </div>
        ) : null}
      </Card>
    </div>
  );
}
