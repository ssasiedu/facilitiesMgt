import { Text, View } from '@react-pdf/renderer';
import { date, Header, money, s, Shell, Table, type CompanyInfo } from './PdfKit';
import { formatNumber } from '../format';

export interface GoodsReceiptDoc {
  grn_no: string;
  receipt_date: string;
  po_no: string | null;
  supplier_name: string;
  store_name: string | null;
  supplier_waybill_no: string | null;
  delivered_by: string | null;
  received_by: string | null;
  note: string | null;
  total_cost: number;
  lines: {
    code: string; name: string; unit: string;
    quantity_ordered: number; quantity: number; unit_cost: number; amount: number; note: string | null;
  }[];
}

/**
 * The goods receive note: what a supplier actually delivered, against what was ordered.
 *
 * Both quantities are printed side by side so a short delivery is visible on the paper itself,
 * rather than being something the accounts office discovers when the invoice does not match.
 */
export function GoodsReceiptPdf({ company, grn }: { company: CompanyInfo; grn: GoodsReceiptDoc }) {
  const field = (label: string, value: string | null | undefined) => (
    <View style={{ width: '50%', marginBottom: 6 }}>
      <Text style={[s.muted, s.small]}>{label}</Text>
      <Text>{value || '—'}</Text>
    </View>
  );

  const short = grn.lines.some((l) => l.quantity < l.quantity_ordered);

  return (
    <Shell company={company} title={`Goods receive note ${grn.grn_no}`}>
      <Header company={company} title="GOODS RECEIVE NOTE" number={grn.grn_no}
        meta={[
          ['Date', date(grn.receipt_date)],
          ['Purchase order', grn.po_no ?? '—'],
          ['Into store', grn.store_name ?? '—'],
        ]} />

      <View style={{ flexDirection: 'row', flexWrap: 'wrap', marginBottom: 10 }}>
        {field('Supplier', grn.supplier_name)}
        {field("Supplier's waybill", grn.supplier_waybill_no)}
        {field('Delivered by', grn.delivered_by)}
        {field('Received by', grn.received_by)}
      </View>

      <Table brand={company.brand_color} rows={grn.lines} columns={[
        { label: 'Code', width: '13%', value: (l) => l.code },
        { label: 'Item', width: '32%', value: (l) => l.name },
        { label: 'Unit', width: '10%', value: (l) => l.unit },
        { label: 'Ordered', width: '13%', align: 'right', value: (l) => formatNumber(l.quantity_ordered) },
        { label: 'Received', width: '13%', align: 'right', value: (l) => formatNumber(l.quantity) },
        { label: 'Value', width: '19%', align: 'right', value: (l) => money(l.amount) },
      ]} />

      <View style={[s.between, { marginTop: 8 }]}>
        <Text style={s.muted}>
          {grn.lines.length} {grn.lines.length === 1 ? 'line' : 'lines'}
          {short ? ' · short delivery' : ''}
        </Text>
        <Text style={s.h2}>Total {money(grn.total_cost)}</Text>
      </View>

      {grn.note ? (
        <View style={[s.box, { marginTop: 12 }]}>
          <Text style={s.h2}>Note</Text>
          <Text>{grn.note}</Text>
        </View>
      ) : null}

      <View style={[s.box, { marginTop: 12 }]}>
        <Text style={s.small}>
          Goods received into store in the quantities shown. Quantities received are counted at the
          store and take precedence over the supplier&apos;s delivery note. This note is not an
          acceptance of the supplier&apos;s invoice.
        </Text>
      </View>

      <View style={[s.between, { marginTop: 26 }]}>
        <Text>Received by (store): _______________________</Text>
        <Text>Date: ______________</Text>
      </View>
      <View style={[s.between, { marginTop: 18 }]}>
        <Text>Checked by: _______________________</Text>
        <Text>Signature: _______________________</Text>
      </View>
    </Shell>
  );
}
