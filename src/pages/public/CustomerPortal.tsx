import { useEffect, useState, type ReactNode } from 'react';
import { useQuery } from '@tanstack/react-query';
import { toast } from 'sonner';
import {
  AlertTriangle, ArrowLeft, FileText, LogOut, MessageSquarePlus, Receipt, Send, Star,
} from 'lucide-react';
import { cn } from '@/lib/cn';
import { formatDate, formatGHS, normalizePhone } from '@/lib/format';
import {
  PortalSignedOut, portalCall, portalToken, setPortalToken,
  type PortalInvoice, type PortalOverview, type PortalStatementLine, type PortalSurvey, type PortalTicket,
} from '@/lib/portal';
import { Button } from '@/components/ui/Button';
import { Input } from '@/components/ui/Input';
import { Select } from '@/components/ui/Select';
import { Textarea } from '@/components/ui/Textarea';
import { Badge } from '@/components/ui/Badge';
import { Spinner } from '@/components/ui/Spinner';
import { PublicShell } from './PublicShell';

type View = 'home' | 'invoices' | 'statement' | 'surveys' | 'support';

interface Company {
  name: string | null; logo_url: string | null; brand_color: string | null;
  phones: string | null; email: string | null;
}

const CATEGORIES = [
  { value: 'service_quality', label: 'The work was not up to standard' },
  { value: 'missed_visit', label: 'A visit was missed' },
  { value: 'billing', label: 'A question about a bill' },
  { value: 'request_quote', label: 'I would like a quote for something' },
  { value: 'complaint', label: 'A complaint' },
  { value: 'other', label: 'Something else' },
];

const STATUS_LABEL: Record<string, string> = {
  open: 'With us', in_progress: 'Being looked at', waiting_customer: 'Waiting on you',
  resolved: 'Sorted', closed: 'Closed',
};

/**
 * The customer portal: invoices, statement, surveys and a way to tell us something is wrong.
 *
 * Signing in is a code sent to the phone number the office already has - there is no password to
 * forget and no account to create, because every customer in here was put there by the office. A
 * customer whose number has changed has to ring up, which is the right answer: changing the number
 * on the record is exactly the thing an impostor would want to do.
 *
 * The whole portal is one screen with tabs rather than separate pages. Customers arrive from one
 * link in a text message, usually on a phone, and nobody bookmarks their way into a statement.
 */
export default function CustomerPortal() {
  const [token, setToken] = useState<string | null>(() => portalToken());
  const [view, setView] = useState<View>('home');

  const company = useQuery({
    queryKey: ['portal-company'],
    queryFn: () => portalCall<{ company: Company; enabled: boolean }>('company'),
    staleTime: 5 * 60 * 1000,
  });

  const signOut = async () => {
    try { await portalCall('sign-out'); } catch { /* the token is going either way */ }
    setPortalToken(null);
    setToken(null);
    setView('home');
  };

  /* Any call can discover the session has gone. Rather than each tab handling that, the error is
     caught once here and the person is put back on the sign-in screen with a word of explanation. */
  const onError = (e: unknown) => {
    if (e instanceof PortalSignedOut) {
      setToken(null);
      setView('home');
      toast.message(e.message);
      return true;
    }
    return false;
  };

  if (company.isPending) return <Spinner label="Opening…" />;

  const co = company.data?.company ?? null;

  if (company.data && !company.data.enabled) {
    return (
      <PublicShell company={co} title="Customer portal">
        <div className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-900">
          <p className="font-medium">The customer portal is closed at the moment</p>
          <p className="mt-1">
            Please call us on {co?.phones ?? 'the number on your invoice'} and we will help you
            directly.
          </p>
        </div>
      </PublicShell>
    );
  }

  if (!token) {
    return <SignIn company={co} onSignedIn={(t) => { setPortalToken(t); setToken(t); }} />;
  }

  return (
    <PublicShell company={co} title="Your account"
      footer={<>Signed in on this device only. <button type="button" onClick={() => void signOut()}
        className="underline">Sign out</button></>}>
      <nav className="mb-4 flex flex-wrap gap-1.5" aria-label="Portal sections">
        {([
          ['home', 'Overview'], ['invoices', 'Invoices'], ['statement', 'Statement'],
          ['surveys', 'Surveys'], ['support', 'Message us'],
        ] as [View, string][]).map(([v, label]) => (
          <button key={v} type="button" onClick={() => setView(v)}
            aria-current={view === v ? 'page' : undefined}
            className={cn('min-h-tap rounded-lg border px-3 text-sm font-medium transition',
              view === v
                ? 'border-brand-600 bg-brand-600 text-white'
                : 'border-stone-300 bg-white text-stone-700 hover:border-stone-400')}>
            {label}
          </button>
        ))}
      </nav>

      {view === 'home' ? <Home onJump={setView} onError={onError} /> : null}
      {view === 'invoices' ? <Invoices onError={onError} /> : null}
      {view === 'statement' ? <Statement onError={onError} /> : null}
      {view === 'surveys' ? <Surveys onError={onError} /> : null}
      {view === 'support' ? <Support onError={onError} /> : null}

      <div className="mt-6 border-t border-stone-100 pt-4">
        <Button variant="ghost" size="sm" icon={<LogOut className="h-4 w-4" />}
          onClick={() => void signOut()}>Sign out</Button>
      </div>
    </PublicShell>
  );
}

/* ------------------------------------------------------------------ signing in ------------- */

function SignIn({ company, onSignedIn }: { company: Company | null; onSignedIn: (t: string) => void }) {
  const [step, setStep] = useState<'phone' | 'code'>('phone');
  const [phone, setPhone] = useState('');
  const [code, setCode] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [resendIn, setResendIn] = useState(0);

  // a countdown is friendlier than a refusal when somebody taps "send again" straight away
  useEffect(() => {
    if (resendIn <= 0) return;
    const t = setTimeout(() => setResendIn(resendIn - 1), 1000);
    return () => clearTimeout(t);
  }, [resendIn]);

  const normalised = normalizePhone(phone);

  const request = async () => {
    setError('');
    if (!normalised) { setError('Enter the phone number we have for you, like 024 412 3456.'); return; }
    setBusy(true);
    try {
      await portalCall<{ sent: boolean; minutes: number }>('request-code', { phone: normalised });
      setStep('code');
      setResendIn(45);
    } catch (e) {
      setError((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const verify = async () => {
    setError('');
    setBusy(true);
    try {
      const r = await portalCall<{ token: string }>('verify-code', { phone: normalised, code });
      onSignedIn(r.token);
    } catch (e) {
      setError((e as Error).message);
      setCode('');
    } finally {
      setBusy(false);
    }
  };

  return (
    <PublicShell company={company} title="Your account"
      footer={<>Trouble signing in? Call us on {company?.phones ?? 'the number on your invoice'}.</>}>
      {step === 'phone' ? (
        <form onSubmit={(e) => { e.preventDefault(); void request(); }}>
          <h1 className="text-lg font-semibold text-stone-900">See your invoices and statement</h1>
          <p className="mt-1 text-sm text-stone-600">
            Enter the phone number we have for you and we will text you a six-digit code. There is no
            password to remember.
          </p>
          <div className="mt-4">
            <Input label="Phone number" type="tel" inputMode="tel" autoComplete="tel" required
              value={phone} onChange={(e) => setPhone(e.target.value)}
              placeholder="024 412 3456" error={error || undefined}
              hint="The number on your account with us" />
          </div>
          <Button type="submit" size="lg" className="mt-4 w-full" loading={busy} disabled={!phone.trim()}>
            Text me a code
          </Button>
        </form>
      ) : (
        <form onSubmit={(e) => { e.preventDefault(); void verify(); }}>
          <button type="button" onClick={() => { setStep('phone'); setError(''); setCode(''); }}
            className="mb-3 inline-flex items-center text-sm text-stone-500 hover:text-stone-800">
            <ArrowLeft className="h-4 w-4" />Use a different number
          </button>
          <h1 className="text-lg font-semibold text-stone-900">Enter the code</h1>
          <p className="mt-1 text-sm text-stone-600">
            If that number is on your account with us, a six-digit code is on its way. It lasts ten
            minutes.
          </p>
          <div className="mt-4">
            <Input label="Six-digit code" inputMode="numeric" autoComplete="one-time-code"
              maxLength={6} required value={code}
              onChange={(e) => setCode(e.target.value.replace(/\D/g, ''))}
              placeholder="000000" error={error || undefined}
              className="text-center" />
          </div>
          <Button type="submit" size="lg" className="mt-4 w-full" loading={busy} disabled={code.length !== 6}>
            Sign in
          </Button>
          <div className="mt-3 text-center text-sm text-stone-500">
            {resendIn > 0
              ? <span>You can ask for another code in {resendIn}s</span>
              : <button type="button" className="underline" onClick={() => void request()}>
                  Send the code again
                </button>}
          </div>
          <p className="mt-4 rounded-lg bg-stone-50 p-3 text-xs text-stone-600">
            We will never ring you and ask for this code. If somebody does, it is not us.
          </p>
        </form>
      )}
    </PublicShell>
  );
}

/* ------------------------------------------------------------------- the sections ---------- */

type ErrorHandler = (e: unknown) => boolean;

/** Shared loading and failure handling, so each section below is only its own content. */
function Section<T>({ queryKey, action, body, onError, children }: {
  queryKey: unknown[]; action: string; body?: Record<string, unknown>;
  onError: ErrorHandler; children: (data: T) => ReactNode;
}) {
  const q = useQuery({
    queryKey,
    queryFn: () => portalCall<T>(action, body),
    retry: false,
  });

  useEffect(() => { if (q.error) onError(q.error); }, [q.error, onError]);

  if (q.isPending) return <Spinner />;
  if (q.error) {
    return (
      <div role="alert" className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-900">
        {(q.error as Error).message}
      </div>
    );
  }
  return <>{children(q.data as T)}</>;
}

function Home({ onJump, onError }: { onJump: (v: View) => void; onError: ErrorHandler }) {
  return (
    <Section<PortalOverview> queryKey={['portal', 'overview']} action="overview" onError={onError}>
      {(o) => (
        <div>
          <h1 className="text-lg font-semibold text-stone-900">
            Hello{o.customer_name ? `, ${o.customer_name}` : ''}
          </h1>

          <div className="mt-4 grid gap-3 sm:grid-cols-2">
            <div className={cn('rounded-xl border p-4',
              o.overdue > 0 ? 'border-red-200 bg-red-50' : 'border-stone-200 bg-stone-50')}>
              <p className="text-sm text-stone-600">Balance owing</p>
              <p className="mt-1 text-2xl font-semibold tabular-nums">{formatGHS(o.balance)}</p>
              {o.overdue > 0 ? (
                <p className="mt-1 flex items-center gap-1 text-sm font-medium text-red-700">
                  <AlertTriangle className="h-4 w-4" />{formatGHS(o.overdue)} of this is past its due date
                </p>
              ) : o.balance > 0 ? (
                <p className="mt-1 text-sm text-stone-600">Nothing overdue</p>
              ) : (
                <p className="mt-1 text-sm text-emerald-700">You are all paid up. Thank you.</p>
              )}
            </div>

            <div className="rounded-xl border border-stone-200 bg-stone-50 p-4">
              <p className="text-sm text-stone-600">Open invoices</p>
              <p className="mt-1 text-2xl font-semibold tabular-nums">{o.open_invoices}</p>
              <button type="button" onClick={() => onJump('invoices')}
                className="mt-1 text-sm text-brand-700 underline">See them</button>
            </div>
          </div>

          <div className="mt-4 space-y-2">
            {o.surveys_waiting > 0 ? (
              <button type="button" onClick={() => onJump('surveys')}
                className="flex w-full items-center gap-3 rounded-xl border border-stone-200 bg-white p-3 text-left hover:border-stone-300">
                <Star className="h-5 w-5 shrink-0 text-amber-500" />
                <span className="text-sm">
                  <span className="font-medium">
                    {o.surveys_waiting} {o.surveys_waiting === 1 ? 'survey is' : 'surveys are'} waiting
                  </span>
                  <span className="block text-stone-600">Tell us how we did - it takes a minute</span>
                </span>
              </button>
            ) : null}

            <button type="button" onClick={() => onJump('support')}
              className="flex w-full items-center gap-3 rounded-xl border border-stone-200 bg-white p-3 text-left hover:border-stone-300">
              <MessageSquarePlus className="h-5 w-5 shrink-0 text-brand-600" />
              <span className="text-sm">
                <span className="font-medium">Tell us something</span>
                <span className="block text-stone-600">
                  {o.open_tickets > 0
                    ? `You have ${o.open_tickets} ${o.open_tickets === 1 ? 'message' : 'messages'} open with us`
                    : 'A missed visit, a question about a bill, or anything else'}
                </span>
              </span>
            </button>
          </div>
        </div>
      )}
    </Section>
  );
}

function Invoices({ onError }: { onError: ErrorHandler }) {
  return (
    <Section<{ invoices: PortalInvoice[] }> queryKey={['portal', 'invoices']} action="invoices" onError={onError}>
      {({ invoices }) => invoices.length ? (
        <ul className="space-y-2">
          {invoices.map((i) => (
            <li key={i.id} className={cn('rounded-xl border p-3',
              i.overdue ? 'border-red-200 bg-red-50' : 'border-stone-200')}>
              <div className="flex flex-wrap items-start justify-between gap-2">
                <div className="min-w-0">
                  <p className="font-mono text-sm font-medium">{i.invoice_no}</p>
                  <p className="text-sm text-stone-600">{formatDate(i.issue_date)}</p>
                  {i.description ? <p className="mt-1 text-sm text-stone-700">{i.description}</p> : null}
                </div>
                <div className="text-right">
                  <p className="font-semibold tabular-nums">{formatGHS(i.balance)}</p>
                  <p className="text-xs text-stone-500">
                    {i.balance > 0 ? `of ${formatGHS(i.total)}` : 'paid'}
                  </p>
                  {i.overdue ? <Badge tone="red">Overdue</Badge> : null}
                </div>
              </div>
              {i.public_token ? (
                <a href={`/p/invoice/${i.public_token}`} target="_blank" rel="noreferrer"
                  className="mt-2 inline-flex items-center gap-1 text-sm text-brand-700 underline">
                  <FileText className="h-4 w-4" />Open the invoice
                </a>
              ) : null}
            </li>
          ))}
        </ul>
      ) : (
        <p className="text-sm text-stone-600">You have no invoices with us yet.</p>
      )}
    </Section>
  );
}

function Statement({ onError }: { onError: ErrorHandler }) {
  return (
    <Section<{ from: string; to: string; lines: PortalStatementLine[] }>
      queryKey={['portal', 'statement']} action="statement" onError={onError}>
      {(s) => (
        <div>
          <p className="mb-3 text-sm text-stone-600">
            {formatDate(s.from)} to {formatDate(s.to)}
          </p>
          {s.lines.length ? (
            <div className="-mx-4 overflow-x-auto sm:mx-0">
              <table className="min-w-full text-sm">
                <thead className="text-left text-xs uppercase tracking-wide text-stone-500">
                  <tr>
                    <th scope="col" className="px-3 py-2 font-medium">Date</th>
                    <th scope="col" className="px-3 py-2 font-medium">What</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Charged</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Paid</th>
                    <th scope="col" className="px-3 py-2 text-right font-medium">Balance</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-stone-100">
                  {s.lines.map((l, i) => (
                    <tr key={`${l.doc_no ?? l.doc_type}-${i}`}>
                      <td className="whitespace-nowrap px-3 py-2">{formatDate(l.txn_date)}</td>
                      <td className="px-3 py-2">
                        <span className="font-mono text-xs text-stone-500">{l.doc_no}</span>
                        {l.description ? <span className="block text-stone-700">{l.description}</span> : null}
                      </td>
                      <td className="px-3 py-2 text-right tabular-nums">
                        {Number(l.debit) ? formatGHS(l.debit) : ''}
                      </td>
                      <td className="px-3 py-2 text-right tabular-nums">
                        {Number(l.credit) ? formatGHS(l.credit) : ''}
                      </td>
                      <td className="px-3 py-2 text-right font-medium tabular-nums">{formatGHS(l.balance)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          ) : (
            <p className="text-sm text-stone-600">Nothing on your account in this period.</p>
          )}
        </div>
      )}
    </Section>
  );
}

function Surveys({ onError }: { onError: ErrorHandler }) {
  return (
    <Section<{ surveys: PortalSurvey[] }> queryKey={['portal', 'surveys']} action="surveys" onError={onError}>
      {({ surveys }) => surveys.length ? (
        <ul className="space-y-2">
          {surveys.map((s) => (
            <li key={s.token} className="rounded-xl border border-stone-200 p-3">
              <p className="font-medium">{s.survey_title}</p>
              <p className="text-sm text-stone-600">
                Sent {formatDate(s.sent_at)}
                {s.job_no ? ` · job ${s.job_no}` : ''}
                {s.invoice_no ? ` · invoice ${s.invoice_no}` : ''}
              </p>
              <a href={`/p/survey/${s.token}`} target="_blank" rel="noreferrer"
                className="mt-2 inline-flex items-center gap-1 text-sm text-brand-700 underline">
                <Star className="h-4 w-4" />Answer it now
              </a>
            </li>
          ))}
        </ul>
      ) : (
        <p className="text-sm text-stone-600">
          Nothing to answer right now. We send a short survey after a job is done.
        </p>
      )}
    </Section>
  );
}

function Support({ onError }: { onError: ErrorHandler }) {
  const [writing, setWriting] = useState(false);
  const [subject, setSubject] = useState('');
  const [category, setCategory] = useState('service_quality');
  const [body, setBody] = useState('');
  const [busy, setBusy] = useState(false);
  const [reply, setReply] = useState<Record<string, string>>({});
  const [nonce, setNonce] = useState(0);

  const send = async () => {
    setBusy(true);
    try {
      const r = await portalCall<{ ticket_no: string }>('create-ticket', { subject, body, category });
      toast.success(`Sent. Your reference is ${r.ticket_no}.`);
      setWriting(false); setSubject(''); setBody(''); setCategory('service_quality');
      setNonce((n) => n + 1);
    } catch (e) {
      if (!onError(e)) toast.error((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const sendReply = async (ticketId: string) => {
    setBusy(true);
    try {
      await portalCall('reply-ticket', { ticket_id: ticketId, body: reply[ticketId] ?? '' });
      setReply({ ...reply, [ticketId]: '' });
      toast.success('Sent');
      setNonce((n) => n + 1);
    } catch (e) {
      if (!onError(e)) toast.error((e as Error).message);
    } finally {
      setBusy(false);
    }
  };

  if (writing) {
    return (
      <form onSubmit={(e) => { e.preventDefault(); void send(); }}>
        <h2 className="text-base font-semibold text-stone-900">Tell us what has happened</h2>
        <div className="mt-3 space-y-3">
          <Select label="What is it about" value={category} options={CATEGORIES}
            onChange={(e) => setCategory(e.target.value)} />
          <Input label="Subject" required value={subject} maxLength={120}
            onChange={(e) => setSubject(e.target.value)}
            placeholder="Bins not emptied at the back gate" />
          <Textarea label="What happened" rows={5} required value={body}
            onChange={(e) => setBody(e.target.value)}
            hint="Dates and places help us sort it out faster."
            placeholder="The bins at the back gate were not emptied on Tuesday or Wednesday." />
        </div>
        <div className="mt-4 flex gap-2">
          <Button type="submit" icon={<Send className="h-4 w-4" />} loading={busy}
            disabled={!subject.trim() || body.trim().length < 10}>Send it</Button>
          <Button variant="secondary" onClick={() => setWriting(false)}>Cancel</Button>
        </div>
      </form>
    );
  }

  return (
    <div>
      <Button icon={<MessageSquarePlus className="h-4 w-4" />} onClick={() => setWriting(true)}>
        Write to us
      </Button>

      <div className="mt-4">
        <Section<{ tickets: PortalTicket[] }> queryKey={['portal', 'tickets', nonce]} action="tickets" onError={onError}>
          {({ tickets }) => tickets.length ? (
            <ul className="space-y-3">
              {tickets.map((t) => (
                <li key={t.id} className="rounded-xl border border-stone-200 p-3">
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div className="min-w-0">
                      <p className="font-medium">{t.subject}</p>
                      <p className="text-xs text-stone-500">
                        <span className="font-mono">{t.ticket_no}</span> · {formatDate(t.created_at)}
                      </p>
                    </div>
                    <Badge tone={t.status === 'resolved' || t.status === 'closed' ? 'green'
                      : t.status === 'waiting_customer' ? 'amber' : 'blue'}>
                      {STATUS_LABEL[t.status] ?? t.status}
                    </Badge>
                  </div>

                  <ol className="mt-3 space-y-2">
                    {t.messages.map((m, i) => (
                      <li key={i} className={cn('rounded-lg p-2 text-sm',
                        m.from_customer ? 'bg-stone-100' : 'bg-brand-50')}>
                        <p className="text-xs text-stone-500">
                          {m.from_customer ? 'You' : m.author ?? 'Our team'} · {formatDate(m.created_at)}
                        </p>
                        <p className="mt-0.5 whitespace-pre-wrap text-stone-800">{m.body}</p>
                      </li>
                    ))}
                  </ol>

                  {t.status !== 'closed' ? (
                    <div className="mt-2">
                      <Textarea aria-label={`Reply on ${t.ticket_no ?? 'this message'}`} rows={2}
                        placeholder="Write back…"
                        value={reply[t.id] ?? ''}
                        onChange={(e) => setReply({ ...reply, [t.id]: e.target.value })} />
                      <Button size="sm" className="mt-1" loading={busy}
                        disabled={!(reply[t.id] ?? '').trim()}
                        onClick={() => void sendReply(t.id)}>Send</Button>
                    </div>
                  ) : null}
                </li>
              ))}
            </ul>
          ) : (
            <p className="flex items-start gap-2 text-sm text-stone-600">
              <Receipt className="mt-0.5 h-4 w-4 shrink-0 text-stone-400" />
              You have not written to us yet. Anything you send here reaches the office straight away.
            </p>
          )}
        </Section>
      </div>
    </div>
  );
}
