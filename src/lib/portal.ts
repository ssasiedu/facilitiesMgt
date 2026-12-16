import { supabase } from './supabaseClient';

/**
 * The customer portal's client. Every call goes to one Edge Function, which is the only thing that
 * touches the database on a customer's behalf.
 *
 * The session token lives in this browser's localStorage and nowhere else - the server keeps only a
 * hash of it, so a copy of the database is not a way into anybody's account. It is kept per origin
 * under one key, which also means signing out really does end it on this device.
 */
const KEY = 'fm.portal.token';

export function portalToken(): string | null {
  try {
    return localStorage.getItem(KEY);
  } catch {
    return null;   // private browsing with storage blocked: the person signs in each visit
  }
}

export function setPortalToken(token: string | null): void {
  try {
    if (token) localStorage.setItem(KEY, token);
    else localStorage.removeItem(KEY);
  } catch {
    /* nothing to do: the session simply will not survive a reload */
  }
}

/** Raised when the session has gone, so a page knows to show the sign-in screen again. */
export class PortalSignedOut extends Error {}

/**
 * Call the portal function. The token is attached automatically, and a dead session clears itself
 * and throws PortalSignedOut rather than leaving the page showing an error it cannot recover from.
 */
export async function portalCall<T>(action: string, body: Record<string, unknown> = {}): Promise<T> {
  const token = portalToken();
  const { data, error } = await supabase.functions.invoke('portal', {
    body: { action, token, ...body },
  });

  if (!error) return data as T;

  let message = error.message;
  let status = 0;
  const ctx: unknown = (error as { context?: unknown }).context;
  let raw = '';

  if (typeof Response !== 'undefined' && ctx instanceof Response) {
    status = ctx.status;
    raw = await ctx.clone().text().catch(() => '');
  } else if (typeof ctx === 'string') {
    raw = ctx;
  }
  if (raw) {
    try { message = (JSON.parse(raw) as { error?: string }).error ?? raw; } catch { message = raw; }
  }

  if (status === 401 || /sign in again|switched off/i.test(message)) {
    setPortalToken(null);
    throw new PortalSignedOut(message || 'Please sign in again.');
  }
  throw new Error(message);
}

export interface PortalOverview {
  customer_name: string | null;
  customer_code: string | null;
  balance: number;
  overdue: number;
  open_invoices: number;
  surveys_waiting: number;
  open_tickets: number;
}

export interface PortalInvoice {
  id: string; invoice_no: string | null; status: string;
  issue_date: string; due_date: string | null;
  total: number; amount_paid: number; balance: number;
  public_token: string | null; overdue: boolean; description: string;
}

export interface PortalStatementLine {
  txn_date: string; doc_type: string; doc_no: string | null; description: string | null;
  debit: number; credit: number; balance: number;
}

export interface PortalSurvey {
  token: string; survey_title: string; sent_at: string; expires_at: string;
  status: string; job_no: string | null; invoice_no: string | null;
}

export interface PortalTicketMessage {
  body: string; from_customer: boolean; created_at: string; author: string | null;
}

export interface PortalTicket {
  id: string; ticket_no: string | null; subject: string; category: string;
  status: string; created_at: string; updated_at: string;
  messages: PortalTicketMessage[];
}
