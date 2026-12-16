import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Send } from 'lucide-react';
import { supabase } from '@/lib/supabaseClient';
import { check, rpc, useAction } from '@/lib/rpc';
import { toOptions } from '@/lib/lookups';
import { PageHeader } from '@/components/ui/PageHeader';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Select } from '@/components/ui/Select';
import { Modal } from '@/components/ui/Modal';
import { Spinner } from '@/components/ui/Spinner';
import { AudienceBuilder } from '../campaigns/AudienceBuilder';
import { useAudiencePreview, type Audience } from '../campaigns/audience';

/**
 * Sending a survey to a chosen group rather than waiting for a job to finish.
 *
 * Surveys normally go out automatically after a job or a payment. This is for the other case: asking
 * a particular set of customers what they think - everyone on a contract, everyone in a zone, the
 * customers who used a service that has just changed.
 *
 * A survey invitation is not marketing, so it does not need marketing consent - it asks an existing
 * customer about work already done for them. It does still respect "do not text me", because that
 * has no exceptions. Anyone already holding a live invitation to the same survey is skipped, since
 * two links to one survey produces one answer and one confused customer.
 */
export default function SendSurveyPage() {
  const [surveyId, setSurveyId] = useState('');
  const [audience, setAudience] = useState<Audience>({});
  const [confirming, setConfirming] = useState(false);

  const surveys = useQuery({
    queryKey: ['surveys-active'],
    queryFn: async () => check(await supabase.from('surveys')
      .select('id, name, is_default')
      .eq('active', true).is('archived_at', null)
      .order('name')) as { id: string; name: string; is_default: boolean }[],
  });

  // a survey invitation is never marketing, so the preview is asked for the non-marketing numbers
  const preview = useAudiencePreview(audience, false);

  const send = useAction(() => rpc<{ message: string }>('send_survey_to_audience', {
    p_survey_id: surveyId,
    p_filter: audience,
    p_expected_count: preview.data?.matched ?? null,
  }), {
    success: (r) => r.message,
    onSuccess: () => { setConfirming(false); setAudience({}); },
  });

  const survey = surveys.data?.find((s) => s.id === surveyId);

  return (
    <div>
      <PageHeader title="Send a survey to a group" back="/surveys/reports"
        subtitle="For asking a particular set of customers, rather than waiting for a job to finish" />

      <div className="space-y-4">
        <Card title="Which survey">
          {surveys.isPending ? <Spinner /> : null}
          <Select label="Survey" required value={surveyId} placeholder="Choose a survey"
            onChange={(e) => setSurveyId(e.target.value)}
            options={toOptions(surveys.data, (s) => s.name + (s.is_default ? ' (default)' : ''))} />
          {!surveys.isPending && !surveys.data?.length ? (
            <p className="mt-2 text-sm text-amber-800">
              There are no active surveys. Set one up under Surveys first.
            </p>
          ) : null}
        </Card>

        <AudienceBuilder value={audience} onChange={setAudience} marketing={false} channel="sms" />

        <div className="flex flex-wrap gap-2">
          <Button icon={<Send className="h-4 w-4" />}
            disabled={!surveyId || !preview.data || preview.data.sms_reachable === 0}
            onClick={() => setConfirming(true)}>
            Send the invitations
          </Button>
          {preview.data && preview.data.sms_reachable === 0 ? (
            <span className="self-center text-sm text-stone-500">
              Nobody in this group can be texted
            </span>
          ) : null}
        </div>
      </div>

      <Modal open={confirming} onClose={() => setConfirming(false)} size="sm"
        title={`Send "${survey?.name ?? 'this survey'}"?`}
        footer={<>
          <Button variant="secondary" onClick={() => setConfirming(false)}>Not yet</Button>
          <Button loading={send.isPending} onClick={() => send.mutate()}>Send them</Button>
        </>}>
        <p className="text-sm">
          <span className="font-semibold">{preview.data?.sms_reachable ?? 0}</span> customers will be
          texted a link to this survey, of the {preview.data?.matched ?? 0} who match.
        </p>
        {preview.data && preview.data.opted_out_of_sms > 0 ? (
          <p className="mt-2 text-sm text-stone-600">
            {preview.data.opted_out_of_sms} asked not to be texted and are left out.
          </p>
        ) : null}
        <p className="mt-2 text-sm text-stone-600">
          Anyone already holding a live invitation to this survey is skipped, so nobody gets two
          links.
        </p>
      </Modal>
    </div>
  );
}
