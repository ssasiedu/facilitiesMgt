import { useQuery } from '@tanstack/react-query';
import { Printer } from 'lucide-react';
import { rpc, useAction } from '@/lib/rpc';
import { formatDateTime, humanize } from '@/lib/format';
import { useSettings } from '@/lib/settings';
import { companyFromSettings } from '@/lib/pdf/company';
import { openPdf } from '@/lib/pdf/download';
import { SurveyResponsePdf, type SurveyResponseDoc } from '@/lib/pdf/SurveyResponsePdf';
import { Modal } from '@/components/ui/Modal';
import { Button } from '@/components/ui/Button';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';

/**
 * What one customer actually answered, question by question.
 *
 * The reports show averages, which tell you there is a problem but never what it is. This shows the
 * answers behind a single response, including the questions the customer skipped - those are often
 * the interesting ones - and prints, because a complaint is easier to act on when the supervisor can
 * hold the page.
 */
export function SurveyResponseModal({ responseId, onClose }: {
  responseId: string | null; onClose: () => void;
}) {
  const settings = useSettings();

  const detail = useQuery({
    queryKey: ['survey-response-detail', responseId],
    enabled: !!responseId,
    queryFn: () => rpc<SurveyResponseDoc>('survey_response_detail', { p_response_id: responseId! }),
  });

  const print = useAction(async () => {
    if (!detail.data || !settings) return;
    await openPdf(<SurveyResponsePdf company={companyFromSettings(settings)} response={detail.data} />);
  });

  const d = detail.data;

  return (
    <Modal open={!!responseId} onClose={onClose} size="lg"
      title={d ? `${d.survey_name} — ${d.customer_name ?? 'a customer'}` : 'Survey response'}
      footer={<>
        <Button variant="secondary" onClick={onClose}>Close</Button>
        <Button icon={<Printer className="h-4 w-4" />} loading={print.isPending}
          disabled={!d || !settings} onClick={() => print.mutate()}>Print it</Button>
      </>}>
      {detail.isPending ? <Spinner /> : null}
      {detail.error ? <p className="text-sm text-red-700">{(detail.error as Error).message}</p> : null}

      {d ? (
        <div className="space-y-4">
          <dl className="grid grid-cols-2 gap-x-6 gap-y-2 text-sm sm:grid-cols-3">
            <div><dt className="text-stone-500">Answered</dt><dd>{formatDateTime(d.submitted_at)}</dd></div>
            {d.job_no ? <div><dt className="text-stone-500">Job</dt><dd className="font-mono text-xs">{d.job_no}</dd></div> : null}
            {d.invoice_no ? <div><dt className="text-stone-500">Invoice</dt><dd className="font-mono text-xs">{d.invoice_no}</dd></div> : null}
            {d.service_name ? <div><dt className="text-stone-500">Service</dt><dd>{d.service_name}</dd></div> : null}
            {d.officer_name ? <div><dt className="text-stone-500">Officer</dt><dd>{d.officer_name}</dd></div> : null}
            {d.driver_name ? <div><dt className="text-stone-500">Driver</dt><dd>{d.driver_name}</dd></div> : null}
            {d.truck_reg ? <div><dt className="text-stone-500">Truck</dt><dd>{d.truck_reg}</dd></div> : null}
          </dl>

          <div className="flex flex-wrap gap-2">
            {d.csat !== null ? (
              <Badge tone={Number(d.csat) >= 4 ? 'green' : Number(d.csat) >= 3 ? 'amber' : 'red'}>
                Rating {Number(d.csat).toFixed(2)} out of 5
              </Badge>
            ) : null}
            {d.nps_score !== null ? (
              <Badge tone={d.nps_score >= 9 ? 'green' : d.nps_score >= 7 ? 'amber' : 'red'}>
                Would recommend: {d.nps_score} out of 10
              </Badge>
            ) : null}
          </div>

          <ol className="divide-y divide-stone-100">
            {d.answers.map((a, i) => (
              <li key={i} className="py-3">
                <p className="text-sm font-medium text-stone-800">{a.question_text}</p>
                <p className="mt-0.5 text-xs text-stone-500">
                  {humanize(a.question_type)}
                  {a.metric_key ? ` · ${humanize(a.metric_key)}` : ''}
                </p>
                <p className={`mt-1 ${a.answer_text ? 'text-stone-900' : 'text-stone-400'}`}>
                  {a.answer_text ?? 'Not answered'}
                </p>
              </li>
            ))}
          </ol>

          {d.comments ? (
            <div className="rounded-lg bg-stone-50 p-3">
              <p className="text-xs uppercase tracking-wide text-stone-500">In their own words</p>
              <p className="mt-1 whitespace-pre-wrap text-sm text-stone-800">{d.comments}</p>
            </div>
          ) : null}
        </div>
      ) : null}
    </Modal>
  );
}
