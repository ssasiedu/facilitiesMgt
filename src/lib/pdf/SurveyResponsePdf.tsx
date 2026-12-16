import { Text, View } from '@react-pdf/renderer';
import { Header, s, Shell, type CompanyInfo } from './PdfKit';
import { formatDateTime } from '../format';

export interface SurveyResponseAnswer {
  position: number;
  question_text: string;
  question_type: string;
  metric_key: string | null;
  answer_text: string | null;
  rating: number | null;
  choice: string | null;
  bool_value: boolean | null;
  text_value: string | null;
}

export interface SurveyResponseDoc {
  id: string;
  survey_name: string;
  submitted_at: string;
  customer_name: string | null;
  customer_code: string | null;
  job_no: string | null;
  invoice_no: string | null;
  service_name: string | null;
  officer_name: string | null;
  driver_name: string | null;
  truck_reg: string | null;
  csat: number | null;
  overall_score: number | null;
  nps_score: number | null;
  comments: string | null;
  answers: SurveyResponseAnswer[];
}

/**
 * One customer's answers, printed.
 *
 * Laid out question above answer rather than as a table, because the questions are sentences and a
 * narrow column would wrap them into something nobody reads. Unanswered questions are printed too,
 * and marked as such, so the page shows the whole survey rather than a tidied version of it.
 */
export function SurveyResponsePdf({ company, response }: {
  company: CompanyInfo; response: SurveyResponseDoc;
}) {
  const field = (label: string, value: string | null | undefined) => (
    <View style={{ width: '33%', marginBottom: 6 }}>
      <Text style={[s.muted, s.small]}>{label}</Text>
      <Text>{value || '—'}</Text>
    </View>
  );

  return (
    <Shell company={company} title={`Survey response ${response.survey_name}`}>
      <Header company={company} title="SURVEY RESPONSE"
        meta={[
          ['Survey', response.survey_name],
          ['Answered', formatDateTime(response.submitted_at)],
          ['Customer', response.customer_name ?? '—'],
        ]} />

      <View style={{ flexDirection: 'row', flexWrap: 'wrap', marginBottom: 10 }}>
        {field('Customer code', response.customer_code)}
        {field('Job', response.job_no)}
        {field('Invoice', response.invoice_no)}
        {field('Service', response.service_name)}
        {field('Officer', response.officer_name)}
        {field('Driver', response.driver_name)}
        {field('Truck', response.truck_reg)}
        {field('Rating', response.csat !== null ? `${Number(response.csat).toFixed(2)} out of 5` : null)}
        {field('Would recommend', response.nps_score !== null ? `${response.nps_score} out of 10` : null)}
      </View>

      <View style={[s.box, { marginBottom: 10 }]}>
        <Text style={s.h2}>Answers</Text>
        {response.answers.map((a, i) => (
          <View key={i} style={{ marginTop: 8 }} wrap={false}>
            <Text style={{ fontWeight: 'bold' }}>{i + 1}. {a.question_text}</Text>
            <Text style={a.answer_text ? undefined : s.muted}>
              {a.answer_text ?? 'Not answered'}
            </Text>
          </View>
        ))}
        {response.answers.length === 0 ? <Text style={s.muted}>No questions on this survey.</Text> : null}
      </View>

      {response.comments ? (
        <View style={s.box}>
          <Text style={s.h2}>In their own words</Text>
          <Text>{response.comments}</Text>
        </View>
      ) : null}

      <View style={[s.between, { marginTop: 24 }]}>
        <Text style={s.small}>Reviewed by: _______________________</Text>
        <Text style={s.small}>Action taken: _______________________</Text>
      </View>
    </Shell>
  );
}
