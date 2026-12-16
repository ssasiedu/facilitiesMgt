import { Text, View } from '@react-pdf/renderer';
import { date, Header, money, s, Shell, Table, type CompanyInfo } from './PdfKit';
import { formatNumber } from '../format';

export interface WaybillDoc {
  waybill_no: string;
  issue_date: string;
  requisition_no: string | null;
  store_name: string | null;
  issued_by: string | null;
  received_by: string | null;
  vehicle_reg: string | null;
  destination: string | null;
  note: string | null;
  what_for: string | null;
  site_name: string | null;
  total_cost: number;
  lines: { code: string; name: string; unit: string; quantity: number; unit_cost: number; amount: number }[];
}

/**
 * The paper that travels with the goods.
 *
 * It is signed twice on purpose: once by the person taking the items out of the store and once by
 * whoever receives them at the other end. That is what turns a stock movement in the system into
 * something the company can stand behind if a site later says a delivery never arrived.
 */
export function WaybillPdf({ company, waybill }: { company: CompanyInfo; waybill: WaybillDoc }) {
  const field = (label: string, value: string | null | undefined) => (
    <View style={{ width: '50%', marginBottom: 6 }}>
      <Text style={[s.muted, s.small]}>{label}</Text>
      <Text>{value || '—'}</Text>
    </View>
  );

  return (
    <Shell company={company} title={`Waybill ${waybill.waybill_no}`}>
      <Header company={company} title="WAYBILL" number={waybill.waybill_no}
        meta={[
          ['Date', date(waybill.issue_date)],
          ['Requisition', waybill.requisition_no ?? '—'],
          ['From store', waybill.store_name ?? '—'],
        ]} />

      <View style={{ flexDirection: 'row', flexWrap: 'wrap', marginBottom: 10 }}>
        {field('Issued for', waybill.what_for)}
        {field('Site', waybill.site_name)}
        {field('Collected by', waybill.received_by)}
        {field('Vehicle', waybill.vehicle_reg)}
        {field('Going to', waybill.destination)}
        {field('Issued by', waybill.issued_by)}
      </View>

      <Table brand={company.brand_color} rows={waybill.lines} columns={[
        { label: 'Code', width: '15%', value: (l) => l.code },
        { label: 'Item', width: '40%', value: (l) => l.name },
        { label: 'Unit', width: '12%', value: (l) => l.unit },
        { label: 'Qty', width: '13%', align: 'right', value: (l) => formatNumber(l.quantity) },
        { label: 'Value', width: '20%', align: 'right', value: (l) => money(l.amount) },
      ]} />

      <View style={[s.between, { marginTop: 8 }]}>
        <Text style={s.muted}>
          {waybill.lines.length} {waybill.lines.length === 1 ? 'item' : 'items'}
        </Text>
        <Text style={s.h2}>Total value {money(waybill.total_cost)}</Text>
      </View>

      {waybill.note ? (
        <View style={[s.box, { marginTop: 12 }]}>
          <Text style={s.h2}>Note</Text>
          <Text>{waybill.note}</Text>
        </View>
      ) : null}

      <View style={[s.box, { marginTop: 12 }]}>
        <Text style={s.small}>
          The person named above has received the items listed, in the quantities shown and in good
          condition unless noted. Any shortage or damage must be reported to the store on the day of
          delivery.
        </Text>
      </View>

      <View style={[s.between, { marginTop: 26 }]}>
        <Text>Released by (store): _______________________</Text>
        <Text>Date: ______________</Text>
      </View>
      <View style={[s.between, { marginTop: 18 }]}>
        <Text>Received by: _______________________</Text>
        <Text>Signature: _______________________</Text>
      </View>
    </Shell>
  );
}
