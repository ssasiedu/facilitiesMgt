import { useState } from 'react';
import { Download, FileUp } from 'lucide-react';
import { toast } from 'sonner';
import { Modal } from './Modal';
import { Button } from './Button';
import { Badge } from './Badge';
import { readSpreadsheet, exportCsv } from '@/lib/export';
import { rpc } from '@/lib/rpc';
import type { RpcName } from '@/types/database';

export interface ImportSpec {
  /** What is being imported, for the dialog title: "trucks", "drivers and crew". */
  noun: string;
  /** The database function that writes the rows. It reports one result per row. */
  rpcName: RpcName;
  /** Column names for the template, in the order they should appear. */
  columns: readonly string[];
  /** Columns the row cannot be saved without, checked here so the file can be fixed first. */
  required?: readonly string[];
  /** How a row is named in the preview, so a failure can be found in the spreadsheet. */
  label: (row: Record<string, string>) => string;
  /** A second column in the preview: a phone, a code, whatever identifies the row. */
  detail?: (row: Record<string, string>) => string;
  /** Notes shown above the picker: which columns matter, what the accepted values are. */
  hint?: string;
}

interface PreviewRow { row: number; data: Record<string, string>; errors: string[] }
interface RowResult { row: number; ok: boolean; error?: string }

/**
 * Loads master data from a CSV or Excel file.
 *
 * The file is checked here for the things a spreadsheet gets wrong often and cheaply — a missing
 * required cell, a completely empty row — so those are fixed before anything is written. Everything
 * else is left to the database, which is the only place that knows whether a code is already taken
 * or a value is one the column accepts, and which reports each row separately: one bad row does
 * not stop the rest, and each failure comes back saying which cell to fix.
 */
export function ImportModal({ open, onClose, spec, onDone }: {
  open: boolean;
  onClose: () => void;
  spec: ImportSpec;
  onDone?: () => void;
}) {
  const [rows, setRows] = useState<PreviewRow[]>([]);
  const [result, setResult] = useState<RowResult[] | null>(null);
  const [busy, setBusy] = useState(false);

  const valid = rows.filter((r) => !r.errors.length);
  const done = result !== null;

  const close = () => { setRows([]); setResult(null); onClose(); };

  function check(raw: Record<string, string>): string[] {
    const missing = (spec.required ?? []).filter((c) => !String(raw[c] ?? '').trim());
    return missing.length ? [`${missing.join(', ')} is empty`] : [];
  }

  const run = async () => {
    setBusy(true);
    try {
      const out: RowResult[] = [];
      // Sent in batches so a large file does not go up as one request that can time out.
      for (let i = 0; i < valid.length; i += 200) {
        const slice = valid.slice(i, i + 200);
        const chunk = await rpc<RowResult[]>(spec.rpcName, { p_rows: slice.map((r) => r.data) });
        out.push(...chunk.map((c) => ({ ...c, row: slice[c.row - 1]?.row ?? c.row })));
      }
      setResult(out);
      const ok = out.filter((o) => o.ok).length;
      if (ok) toast.success(`${ok} ${spec.noun} imported`);
      if (ok < out.length) toast.error(`${out.length - ok} row(s) could not be imported — see the list`);
      if (ok) onDone?.();
    } catch (e) {
      toast.error((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  return (
    <Modal open={open} onClose={close} title={`Import ${spec.noun}`} size="xl"
      footer={<>
        <Button variant="secondary" icon={<Download className="h-4 w-4" />}
          onClick={() => exportCsv([{}], spec.columns.map((c) => ({ header: c, value: () => '' })), `${spec.rpcName.replace('import_', '')}-import-template`)}>
          Download template
        </Button>
        {done
          ? <Button onClick={close}>Done</Button>
          : <Button disabled={!valid.length} loading={busy} onClick={() => void run()}>
              Import {valid.length} row{valid.length === 1 ? '' : 's'}
            </Button>}
      </>}>
      <div className="space-y-4">
        <div className="rounded-lg bg-stone-50 p-3 text-xs text-stone-600">
          <p>Start from the template: its first row is the column names, and the order does not matter as long as the names match.</p>
          {spec.hint ? <p className="mt-1.5">{spec.hint}</p> : null}
          <p className="mt-1.5">Nothing is written until you press Import, and each row is saved on its own — a row that fails leaves the others untouched.</p>
        </div>

        {!done ? (
          <label className="flex cursor-pointer flex-col items-center justify-center gap-2 rounded-xl border-2 border-dashed border-stone-300 p-6 text-sm text-stone-600 hover:border-brand-500">
            <FileUp className="h-6 w-6" />
            {rows.length ? 'Choose a different file' : 'Choose a CSV or Excel file'}
            <input type="file" className="hidden" accept=".csv,.xlsx,.xls" onChange={async (e) => {
              const f = e.target.files?.[0];
              e.target.value = '';
              if (!f) return;
              try {
                const data = await readSpreadsheet(f);
                // A spreadsheet usually carries a few blank rows under the real ones.
                const filled = data.filter((d) => Object.values(d).some((v) => String(v ?? '').trim()));
                setResult(null);
                setRows(filled.slice(0, 5000).map((d, i) => ({ row: i + 2, data: d, errors: check(d) })));
                if (data.length > 5000) toast.error('Only the first 5,000 rows were read. Split the file and import the rest after.');
              } catch (err) {
                toast.error((err as Error).message);
              }
            }} />
          </label>
        ) : null}

        {rows.length ? (
          <div>
            <div className="mb-2 flex flex-wrap gap-2 text-sm">
              {done ? <>
                <Badge tone="green">{result.filter((r) => r.ok).length} imported</Badge>
                {result.some((r) => !r.ok) ? <Badge tone="red">{result.filter((r) => !r.ok).length} failed</Badge> : null}
              </> : <>
                <Badge tone="green">{valid.length} ready</Badge>
                {rows.length - valid.length ? <Badge tone="red">{rows.length - valid.length} to fix first</Badge> : null}
              </>}
            </div>
            <div className="max-h-80 overflow-auto rounded-lg border border-stone-200">
              <table className="min-w-full text-xs">
                <thead className="sticky top-0 bg-stone-50 text-left">
                  <tr>
                    <th scope="col" className="px-2 py-1 font-medium">Row</th>
                    <th scope="col" className="px-2 py-1 font-medium">Name</th>
                    <th scope="col" className="px-2 py-1 font-medium">Detail</th>
                    <th scope="col" className="px-2 py-1 font-medium">Result</th>
                  </tr>
                </thead>
                <tbody>
                  {rows.map((r) => {
                    const res = result?.find((x) => x.row === r.row);
                    return (
                      <tr key={r.row} className="border-t border-stone-100">
                        <td className="px-2 py-1 tabular-nums text-stone-500">{r.row}</td>
                        <td className="px-2 py-1">{spec.label(r.data) || <span className="text-stone-400">—</span>}</td>
                        <td className="px-2 py-1 text-stone-600">{spec.detail?.(r.data) ?? ''}</td>
                        <td className="px-2 py-1">
                          {r.errors.length ? <span className="text-red-700">{r.errors.join('; ')}</span>
                            : res ? (res.ok ? <span className="text-emerald-700">Imported</span> : <span className="text-red-700">{res.error}</span>)
                            : <span className="text-stone-500">Ready</span>}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
            {done ? (
              <p className="mt-2 text-xs text-stone-500">
                The rows marked Imported are saved. Fix the failures in your file and import that file again —
                only the rows you send are written, so the ones already in are not duplicated unless their codes repeat.
              </p>
            ) : null}
          </div>
        ) : null}
      </div>
    </Modal>
  );
}
