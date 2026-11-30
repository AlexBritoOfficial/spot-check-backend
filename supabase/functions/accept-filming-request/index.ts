// A filmer accepts a request, and the skater's saved card is charged.
//
// CheckoutScreen: "A filmer accepts: their rate + 15% is charged and held by
// Spot Check". So accepting and charging are one action, which is why the app
// can no longer call accept_filming_request itself (20261130120000): the SQL
// accepts and writes the charge, and only here can the charge be made.
//
// A decline does not undo the accept (Alex, 2026-11-30: "Hold it, skater
// retries"). The booking stands, the payment goes to declined through the
// webhook, and the skater pays with another card on-session through
// payment-intent -- PaymentStatusScreen's "Use another payment method to keep
// it". Until it's paid, either side can cancel with no strike and no fee.
import { stripe } from '../_shared/stripe.ts';
import { adminClient, requireUser, Unauthorized } from '../_shared/supabase.ts';
import { fail, json, preflight } from '../_shared/http.ts';
import { declinedCharge, offSessionCharge } from '../_shared/charging.ts';

// The SQL function's refusals, by SQLSTATE, as sentences for the app.
// Postgres messages are never sent on (http.ts), so these are written here.
const REFUSALS: Record<string, { status: number; message: string }> = {
  '42501': { status: 403, message: "You can't accept this request." },
  '22023': { status: 409, message: 'This request can no longer be accepted.' },
};

Deno.serve(async (req) => {
  const pre = preflight(req);
  if (pre) return pre;

  try {
    const user = await requireUser(req);
    const db = adminClient();

    const body = await req.json().catch(() => ({}));
    const requestId: unknown = body?.filming_request_id;
    const quote: unknown = body?.quote_cents ?? null;
    if (typeof requestId !== 'string' || requestId.length === 0) {
      return json({ error: 'filming_request_id is required.' }, 400);
    }
    if (quote !== null && (!Number.isInteger(quote) || (quote as number) < 0)) {
      return json({ error: 'quote_cents must be a whole number of cents.' }, 400);
    }

    // The filmer is the signed-in user, never a body field. The function
    // checks everything else (bookable, named filmer, open, not started,
    // card saved) and returns the charge, or the same charge again when this
    // filmer already accepted -- which is what makes a retry here safe.
    const { data: paymentId, error: acceptError } = await db.rpc('accept_filming_request_for', {
      p_filmer_id: user.id,
      p_request_id: requestId,
      p_quote_cents: quote,
    });
    if (acceptError) {
      const refusal = REFUSALS[acceptError.code ?? ''];
      if (refusal) {
        console.warn(`accept refused for ${requestId}: ${acceptError.message}`);
        return json({ error: refusal.message }, refusal.status);
      }
      throw acceptError;
    }

    const { data: payment, error: paymentError } = await db
      .from('payments')
      .select('id, state, payer_id, total_cents, currency, kind, stripe_payment_intent_id')
      .eq('id', paymentId)
      .single();
    if (paymentError) throw paymentError;

    // Already charged, or charging: a retried accept must not charge again.
    if (payment.stripe_payment_intent_id || payment.state !== 'pending') {
      return json({ payment_id: payment.id, payment_state: payment.state });
    }

    const [{ data: request, error: requestError }, { data: payer, error: payerError }] =
      await Promise.all([
        db.from('filming_requests').select('stripe_payment_method_id').eq('id', requestId).single(),
        db.from('profiles').select('stripe_customer_id').eq('id', payment.payer_id).single(),
      ]);
    if (requestError) throw requestError;
    if (payerError) throw payerError;
    if (!request.stripe_payment_method_id || !payer.stripe_customer_id) {
      // The SQL refuses a request without a saved card, and a card can only
      // be saved to a Customer, so this means the data was changed by hand.
      throw new Error(`request ${requestId} has no card or customer to charge`);
    }

    const { params, options } = offSessionCharge(
      payment,
      payer.stripe_customer_id,
      request.stripe_payment_method_id,
    );

    let intentId: string | null;
    let outcome: 'charging' | 'declined';
    try {
      const intent = await stripe.paymentIntents.create(params, options);
      intentId = intent.id;
      outcome = 'charging';
    } catch (error) {
      const declined = declinedCharge(error);
      if (!declined) throw error;
      // Stripe still made the intent; keeping its id lets the skater retry
      // that same intent on-session instead of starting a second one.
      intentId = declined.paymentIntentId;
      outcome = 'declined';
      console.warn(`off-session charge declined for payment ${payment.id}: ${declined.reason}`);
    }

    if (intentId) {
      const { error: intentWriteError } = await db
        .from('payments')
        .update({ stripe_payment_intent_id: intentId })
        .eq('id', payment.id);
      if (intentWriteError) throw intentWriteError;
    }

    // The payment's state is moved by the webhook alone (held on success,
    // declined on failure), so the timeline has one writer. This reports
    // what the filmer should be told now.
    return json({ payment_id: payment.id, payment_state: outcome });
  } catch (error) {
    if (error instanceof Unauthorized) return fail(error, 401, 'Not signed in.');
    return fail(error, 500, 'Could not accept this request.');
  }
});
