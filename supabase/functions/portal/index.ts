// portal: the customer portal's only way in. Invoices, statements, surveys and support messages,
// with a one-time code sent to the customer's own phone standing in for a password.
//
// Everything is POST { action, ... }. The browser never touches the database: it holds a session
// token and nothing else, and every read goes through a function that resolves that token to one
// customer. The service key stays in here, as it does for the public invoice and survey links.
//
// WHAT NEVER LEAVES THIS FILE
//   * the six-digit code — generated here, sent by SMS, and stored only as a peppered hash
//   * the session token — generated here, handed to that one browser, stored only as a hash
//   * the pepper — see peppered() below
//
// WHY THE ANSWERS LOOK THE SAME. Asking for a code replies the same way whether the number is on
// file or not. A portal that said "no such customer" would be a way to find out who banks with
// whom, one number at a time.
import { adminClient, getSettings } from "../_shared/admin.ts";
import { errorResponse, json, preflight } from "../_shared/cors.ts";
import { normalizePhone, renderTemplate } from "../_shared/render.ts";
import { smsAdapter } from "../_shared/sms.ts";

const CODE_MINUTES = 10;
const TOKEN_RE = /^[a-f0-9]{64}$/;

/**
 * Hash a secret with a pepper that lives outside the database.
 *
 * A six-digit code is a space of a million: a bare SHA-256 of one, sitting in a leaked table, is
 * worth about as much as the code itself. Mixing in a secret the database does not hold means the
 * table on its own cannot be turned back into codes.
 *
 * PORTAL_PEPPER is used when it is set. Otherwise it is derived from the service-role key with a
 * fixed label, which gives the same property without anyone having to set another secret: the key
 * is not stored in the database either, and the label keeps this use separate from every other.
 */
async function peppered(kind: string, salt: string, secret: string): Promise<string> {
  const pepper = Deno.env.get("PORTAL_PEPPER")
    ?? `derived-from-service-key:${Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""}`;
  const data = new TextEncoder().encode(`${pepper}|${kind}|${salt}|${secret}`);
  const digest = await crypto.subtle.digest("SHA-256", data);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** A six-digit code from the system's own random source, never Math.random. */
function sixDigits(): string {
  const a = new Uint32Array(1);
  crypto.getRandomValues(a);
  return String(a[0] % 1_000_000).padStart(6, "0");
}

function sessionToken(): string {
  const a = new Uint8Array(32);
  crypto.getRandomValues(a);
  return [...a].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Resolve the caller's session token to a customer, or say plainly that it has ended. */
async function tokenHashOf(token: unknown): Promise<string | null> {
  if (typeof token !== "string" || !TOKEN_RE.test(token)) return null;
  return await peppered("session", "", token);
}

/**
 * Keep a promise alive past the response where the runtime allows it.
 *
 * Supabase Edge Functions expose EdgeRuntime.waitUntil for exactly this. Where it is missing - a
 * local run, or a future runtime that drops it - the promise is awaited instead, which is slower
 * but never loses the work.
 */
function background(work: Promise<unknown>): Promise<void> {
  const rt = (globalThis as { EdgeRuntime?: { waitUntil?: (p: Promise<unknown>) => void } }).EdgeRuntime;
  if (typeof rt?.waitUntil === "function") {
    rt.waitUntil(work.catch((e) => console.error("background work failed", e)));
    return Promise.resolve();
  }
  return work.then(() => undefined).catch((e) => { console.error("background work failed", e); });
}

Deno.serve(async (req) => {
  const pre = preflight(req);
  if (pre) return pre;
  if (req.method !== "POST") return errorResponse("Use POST", 405);

  const admin = adminClient();
  let body: Record<string, unknown>;
  try {
    body = await req.json() as Record<string, unknown>;
  } catch {
    return errorResponse("Send a JSON body", 400);
  }
  const action = String(body.action ?? "");

  try {
    // ------------------------------------------------------- branding for the sign-in screen
    /* The logo, name and colour are already public - they are on every invoice and the branding
       bucket is world-readable - so serving them before anyone signs in gives nothing away, and it
       means the sign-in page looks like the company rather than like a stranger asking for a code. */
    if (action === "company") {
      const settings = await getSettings();
      return json({
        company: {
          name: settings.company_name, logo_url: settings.logo_url,
          brand_color: settings.brand_color, phones: settings.phones, email: settings.email,
        },
        enabled: settings.customer_portal_enabled !== false,
      });
    }

    // ---------------------------------------------------------------- ask for a code
    if (action === "request-code") {
      const phone = normalizePhone(String(body.phone ?? ""));
      /* The reply is the same whatever happens next, so none of the branches below can be used to
         work out whether a number belongs to a customer. */
      const sameAnswer = json({ sent: true, minutes: CODE_MINUTES });
      if (!phone) return sameAnswer;

      const code = sixDigits();
      const codeHash = await peppered("otp", phone, code);
      const ip = req.headers.get("x-forwarded-for")?.split(",")[0]?.trim() ?? null;

      const { data, error } = await admin.rpc("portal_start_otp", {
        p_phone: phone, p_code_hash: codeHash, p_expires_minutes: CODE_MINUTES, p_ip: ip,
      });
      if (error) {
        console.error("portal_start_otp failed", error.message);
        return sameAnswer;
      }
      const result = data as { send: boolean; reason?: string; customer_name?: string; customer_id?: string };
      if (!result?.send) {
        // logged so the office can see refusals in the function logs; the caller is told nothing
        console.log(`code not sent to ${phone}: ${result?.reason ?? "unknown"}`);
        return sameAnswer;
      }

      /* Sending happens after the reply goes out, not before it.

         Waiting for Hubtel would take a second or two, while a number that belongs to nobody comes
         back at once - and that difference is itself an answer. Somebody timing the two could work
         through a list of numbers and learn which ones are customers, which is exactly what the
         identical wording above is there to prevent. Replying first makes both paths equally fast.

         background() keeps the send alive after the response: on Supabase the instance can be torn
         down the moment a response is returned, so work that must finish goes through waitUntil
         where it exists and is simply awaited where it does not. */
      const deliver = async () => {
        const settings = await getSettings();
        const { data: template } = await admin.from("notification_templates")
          .select("body, active").eq("event_code", "portal_otp").eq("channel", "sms").maybeSingle();
        const text = template?.body && template.active !== false
          ? renderTemplate(template.body, {
              code, company_name: settings.company_name, minutes: CODE_MINUTES,
              customer_name: result.customer_name ?? "",
            })
          : `${code} is your ${settings.company_name} sign-in code. It lasts ${CODE_MINUTES} minutes.`;

        const sms = smsAdapter(settings.sms_provider);
        const sent = await sms.send(phone, text, settings.sms_sender_id);

        /* The code stays on record either way. If the text failed the customer simply never gets it
           and asks again - better than deleting the row, which would turn a failed send into a way
           of clearing somebody's rate limit. */
        await admin.from("notifications").insert({
          event_code: "portal_otp", channel: "sms", recipient_phone: phone,
          recipient_type: "customer", recipient_name: result.customer_name ?? null,
          customer_id: result.customer_id ?? null,   // so the office can see whether a code went out
          body: "[sign-in code]",          // never the code itself: this table is read in the app
          status: sent.ok ? "sent" : "failed",
          sent_at: sent.ok ? new Date().toISOString() : null,
          provider: sms.name, provider_message_id: sent.messageId ?? null,
          error: sent.ok ? null : (sent.error ?? "SMS failed"),
        });

        if (!sent.ok) console.error(`sign-in code to ${phone} failed: ${sent.error}`);
      };

      await background(deliver());
      return sameAnswer;
    }

    // ------------------------------------------------------------------ check the code
    if (action === "verify-code") {
      const phone = normalizePhone(String(body.phone ?? ""));
      const code = String(body.code ?? "").replace(/\D/g, "");
      if (!phone || code.length !== 6) {
        return errorResponse("Enter the six-digit code we sent you", 400);
      }

      const codeHash = await peppered("otp", phone, code);
      const token = sessionToken();
      const tokenHash = await peppered("session", "", token);

      const { data, error } = await admin.rpc("portal_verify_otp", {
        p_phone: phone, p_code_hash: codeHash, p_token_hash: tokenHash,
        p_user_agent: req.headers.get("user-agent") ?? null,
      });
      if (error) return errorResponse("We could not check that code. Try again.", 500);

      const r = data as { ok: boolean; reason?: string; tries_left?: number; customer_name?: string };
      if (!r?.ok) {
        const message = r?.reason === "expired" ? "That code has expired. Ask for a new one."
          : r?.reason === "too_many_attempts" ? "Too many tries. Ask for a new code."
            : r?.reason === "no_code" ? "Ask for a code first."
              : r?.tries_left && r.tries_left > 0
                ? `That code is not right. ${r.tries_left} ${r.tries_left === 1 ? "try" : "tries"} left.`
                : "That code is not right.";
        return errorResponse(message, 401);
      }

      // the only time the token is ever sent anywhere
      return json({ token, customer_name: r.customer_name });
    }

    // ------------------------------------------------------- everything behind the session
    const tokenHash = await tokenHashOf(body.token);
    if (!tokenHash) return errorResponse("Please sign in again.", 401);

    const call = async (fn: string, args: Record<string, unknown> = {}) => {
      const { data, error } = await admin.rpc(fn, { p_token_hash: tokenHash, ...args });
      if (error) throw new Error(error.message);
      return data;
    };

    switch (action) {
      case "overview":
        return json(await call("portal_overview"));
      case "invoices":
        return json({ invoices: await call("portal_invoices") });
      case "statement":
        return json(await call("portal_statement", {
          p_from: body.from ?? null, p_to: body.to ?? null,
        }));
      case "surveys":
        return json({ surveys: await call("portal_surveys") });
      case "tickets":
        return json({ tickets: await call("portal_tickets") });
      case "create-ticket":
        return json(await call("portal_create_ticket", {
          p_subject: String(body.subject ?? ""),
          p_body: String(body.body ?? ""),
          p_category: String(body.category ?? "other"),
          p_contact_name: body.contact_name ?? null,
        }));
      case "reply-ticket":
        return json(await call("portal_reply_ticket", {
          p_ticket_id: String(body.ticket_id ?? ""),
          p_body: String(body.body ?? ""),
        }));
      case "sign-out":
        await call("portal_sign_out");
        return json({ ok: true });
      default:
        return errorResponse("Unknown action", 400);
    }
  } catch (e) {
    const message = (e as Error).message ?? "Something went wrong";
    /* A dead session is the one failure the portal must name plainly, because the page has to know
       to send the person back to the sign-in screen rather than showing an error for ever. */
    if (/session has ended|portal is switched off/i.test(message)) {
      return errorResponse(message, 401);
    }
    console.error(`portal ${action} failed: ${message}`);
    return errorResponse(message, 400);
  }
});
