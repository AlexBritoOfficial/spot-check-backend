// Saves the skater's card when they tap "Confirm request", so it can be
// charged when a filmer accepts (CheckoutScreen: "Now: nothing charged / your
// card is saved for this request").
//
// Returns what PaymentSheet needs in setup mode. The card reaches the request
// through the webhook, not this response: setup_intent.succeeded calls
// record_setup_intent_card, which is what lets a filmer accept. A client that
// skipped PaymentSheet and pretended has nothing to show for it.
import { stripe, STRIPE_API_VERSION } from '../_shared/stripe.ts';
import { adminClient, callerClient, requireUser, Unauthorized } from '../_shared/supabase.ts';
import { fail, json, preflight } from '../_shared/http.ts';
import { moneyMovementGate, setupIntentForRequest } from '../_shared/charging.ts';
import { ensureCustomer } from '../_shared/customer.ts';

Deno.serve(async (req) => {
  const pre = preflight(req);
  if (pre) return pre;

  try {
    const user = await requireUser(req);
    const authHeader = req.headers.get('Authorization')!;
    const db = adminClient();

    const body = await req.json().catch(() => ({}));
    const requestId: unknown = body?.filming_request_id;
    if (typeof requestId !== 'string' || requestId.length === 0) {
      return json({ error: 'filming_request_id is required.' }, 400);
    }

    // Read through the CALLER's client: the requests RLS decides what they
    // can see, so someone else's request is simply not found.
    const { data: request, error: readError } = await callerClient(authHeader)
      .from('filming_requests')
      .select('id, skater_id, status, stripe_setup_intent_id')
      .eq('id', requestId)
      .maybeSingle();
    if (readError) throw readError;
    if (!request) return json({ error: 'No such request.' }, 404);

    if (request.skater_id !== user.id) {
      return json({ error: 'Only the skater who made this request can save a card for it.' }, 403);
    }
    if (request.status !== 'requested') {
      return json({ error: 'This request is no longer open.' }, 409);
    }

    // Identity columns are deliberately not readable cross-user, so the
    // admin client reads them -- for the caller only.
    const { data: profile, error: profileError } = await db
      .from('profiles')
      .select('stripe_customer_id, identity_verified_at, identity_is_adult')
      .eq('id', user.id)
      .single();
    if (profileError) throw profileError;

    const refusal = moneyMovementGate(profile);
    if (refusal) return json(refusal, 403);

    const customerId = await ensureCustomer(db, user, profile.stripe_customer_id);

    // Reused if this request already has one, so tapping Confirm twice (or
    // coming back to Checkout) shows the same sheet rather than a new intent.
    let intent;
    if (request.stripe_setup_intent_id) {
      intent = await stripe.setupIntents.retrieve(request.stripe_setup_intent_id);
    } else {
      const { params, options } = setupIntentForRequest(request.id, user.id, customerId);
      intent = await stripe.setupIntents.create(params, options);

      const { error: writeError } = await db
        .from('filming_requests')
        .update({ stripe_setup_intent_id: intent.id })
        .eq('id', request.id);
      if (writeError) throw writeError;
    }

    // As in payment-intent: if PaymentSheet reports an invalid ephemeral key,
    // this apiVersion is the knob, not the server pin.
    const ephemeralKey = await stripe.ephemeralKeys.create(
      { customer: customerId },
      { apiVersion: STRIPE_API_VERSION },
    );

    return json({
      setup_intent_client_secret: intent.client_secret,
      ephemeral_key_secret: ephemeralKey.secret,
      customer_id: customerId,
    });
  } catch (error) {
    if (error instanceof Unauthorized) return fail(error, 401, 'Not signed in.');
    return fail(error, 500, 'Could not save a card for this request.');
  }
});
