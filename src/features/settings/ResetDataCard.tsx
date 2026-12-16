import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { AlertTriangle, Trash2 } from 'lucide-react';
import { rpc, useAction } from '@/lib/rpc';
import { Card } from '@/components/ui/Card';
import { Button } from '@/components/ui/Button';
import { Input } from '@/components/ui/Input';
import { Modal } from '@/components/ui/Modal';
import { Spinner } from '@/components/ui/Spinner';

interface Preview {
  customers: number; job_orders: number; invoices: number; payments: number;
  contracts: number; journal_entries: number; employees: number; trucks: number;
  survey_responses: number; support_tickets: number;
  users_kept: number; services_kept: number; cost_items_kept: number; accounts_kept: number;
}

const PHRASE = 'DELETE ALL DATA';

/**
 * Clearing the pilot data out before the real transactions start.
 *
 * This lives on the export page on purpose. The one thing that makes an irreversible action safe is
 * having a copy first, so the button is next to the backup and will not enable until a backup has
 * been taken in this sitting. That is a nudge rather than a guarantee - somebody could reload the
 * page - but it puts the export in front of the person at the moment they need it, which a warning
 * sentence does not.
 *
 * The real guards are in the database: only a Super Admin may call it, the phrase has to be typed
 * exactly, and it refuses outright if clearing would cascade into something that should be kept.
 */
export function ResetDataCard({ exported }: { exported: boolean }) {
  const [open, setOpen] = useState(false);
  const [typed, setTyped] = useState('');

  const preview = useQuery({
    queryKey: ['reset-preview'],
    enabled: open,
    queryFn: () => rpc<Preview>('reset_preview', {}),
  });

  const reset = useAction(() => rpc<{ message: string }>('reset_transaction_data', { p_confirm: typed }), {
    success: (r) => r.message,
    onSuccess: () => {
      setOpen(false);
      setTyped('');
      // everything on screen is now stale, and so is every cached query
      window.location.reload();
    },
  });

  const p = preview.data;
  const totalGoing = p
    ? p.customers + p.job_orders + p.invoices + p.payments + p.contracts + p.journal_entries
      + p.employees + p.trucks + p.survey_responses + p.support_tickets
    : 0;

  return (
    <>
      <Card className="mt-4 border-red-200"
        title={<span className="flex items-center gap-2 text-red-800">
          <AlertTriangle className="h-4 w-4" />Start afresh
        </span>}>
        <p className="text-sm text-stone-700">
          Clears the practice data from the pilot so the real transactions start from a clean system.
          Customers, jobs, invoices, payments, contracts, journals, stock, messages and surveys all
          go. Logins, company settings, the chart of accounts, tax rates, the service and cost
          catalogues, message templates and survey designs all stay, and document numbering starts
          again from one.
        </p>
        <p className="mt-2 text-sm font-medium text-red-800">
          This cannot be undone. Take a full backup first.
        </p>
        <div className="mt-3 flex flex-wrap items-center gap-2">
          <Button variant="danger" icon={<Trash2 className="h-4 w-4" />} disabled={!exported}
            onClick={() => { setOpen(true); setTyped(''); }}>
            Clear the system
          </Button>
          {!exported ? (
            <span className="text-sm text-stone-600">
              Take the full backup above first, then this button turns on.
            </span>
          ) : null}
        </div>
      </Card>

      <Modal open={open} onClose={() => setOpen(false)} size="md"
        title="Clear the whole system?"
        footer={<>
          <Button variant="secondary" onClick={() => setOpen(false)}>Keep everything</Button>
          <Button variant="danger" loading={reset.isPending} disabled={typed !== PHRASE}
            onClick={() => reset.mutate()}>Clear it</Button>
        </>}>
        {preview.isPending ? <Spinner /> : null}
        {preview.error ? <p className="text-sm text-red-700">{(preview.error as Error).message}</p> : null}

        {p ? (
          <div className="space-y-4 text-sm">
            <div>
              <p className="font-medium text-red-800">
                About to be deleted — {totalGoing.toLocaleString()} records
              </p>
              <ul className="mt-1 grid grid-cols-2 gap-x-6 text-stone-700">
                <li>{p.customers} customers</li>
                <li>{p.job_orders} job orders</li>
                <li>{p.invoices} invoices</li>
                <li>{p.payments} payments</li>
                <li>{p.contracts} contracts</li>
                <li>{p.journal_entries} journal entries</li>
                <li>{p.employees} employees</li>
                <li>{p.trucks} trucks</li>
                <li>{p.survey_responses} survey responses</li>
                <li>{p.support_tickets} customer messages</li>
              </ul>
              <p className="mt-1 text-xs text-stone-500">
                Plus everything attached to them, and anything else not listed as kept below.
              </p>
            </div>

            <div>
              <p className="font-medium text-emerald-800">Staying</p>
              <ul className="mt-1 grid grid-cols-2 gap-x-6 text-stone-700">
                <li>{p.users_kept} logins and their roles</li>
                <li>{p.accounts_kept} accounts in the chart</li>
                <li>{p.services_kept} services</li>
                <li>{p.cost_items_kept} catalogue items</li>
                <li>Company settings and tax rates</li>
                <li>Message templates and surveys</li>
              </ul>
            </div>

            <div>
              <Input label={`Type ${PHRASE} to confirm`} value={typed}
                onChange={(e) => setTyped(e.target.value)}
                placeholder={PHRASE} autoComplete="off"
                hint="Typed exactly, in capitals. This is the last step." />
            </div>
          </div>
        ) : null}
      </Modal>
    </>
  );
}
