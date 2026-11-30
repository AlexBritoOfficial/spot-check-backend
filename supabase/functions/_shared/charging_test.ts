// What setup-intent, accept-filming-request and payment-intent decide about
// saving a card and charging it, kept out of the handlers so it can be
// tested without Stripe. Run with:
//
//   docker run --rm -v "$PWD":/fn -w /fn --entrypoint deno \
//     denoland/deno:latest test _shared/charging_test.ts
import { assertEquals } from 'jsr:@std/assert@1';
import {
  canPayOnSession,
  declinedCharge,
  moneyMovementGate,
  offSessionCharge,
  setupIntentForRequest,
} from './charging.ts';

// --- The money-movement gate (Trust/IDVerifyScreen.swift:19) --------------

Deno.test('a verified adult may move money', () => {
  assertEquals(
    moneyMovementGate({ identity_verified_at: '2026-11-27', identity_is_adult: true }),
    null,
  );
});

Deno.test('someone who has not verified is sent to verify', () => {
  assertEquals(
    moneyMovementGate({ identity_verified_at: null, identity_is_adult: null }),
    { error: 'identity_verification_required', requires: 'identity' },
  );
});

Deno.test('a verified minor, or an unknown age, may not', () => {
  const refused = { error: 'adult_verification_required', requires: 'adult' };
  assertEquals(
    moneyMovementGate({ identity_verified_at: '2026-11-27', identity_is_adult: false }),
    refused,
  );
  assertEquals(
    moneyMovementGate({ identity_verified_at: '2026-11-27', identity_is_adult: null }),
    refused,
  );
});

// --- Saving the card at "Confirm request" ---------------------------------

Deno.test('the SetupIntent saves a card for charging later, without the skater there', () => {
  const { params, options } = setupIntentForRequest('req-1', 'user-1', 'cus_1');

  assertEquals(params, {
    customer: 'cus_1',
    usage: 'off_session',
    automatic_payment_methods: { enabled: true },
    // The webhook's only link back to the request.
    metadata: { filming_request_id: 'req-1', payer_id: 'user-1' },
  });
  // One SetupIntent per request, however often Confirm is tapped.
  assertEquals(options, { idempotencyKey: 'seti_req-1' });
});

// --- Charging on accept ----------------------------------------------------

const payment = {
  id: 'pay-1',
  total_cents: 13800,
  currency: 'usd',
  payer_id: 'user-1',
  kind: 'filming_session',
};

Deno.test("the charge is the payment row's own amount, off-session, to the saved card", () => {
  const { params, options } = offSessionCharge(payment, 'cus_1', 'pm_1');

  assertEquals(params, {
    amount: 13800,
    currency: 'usd',
    customer: 'cus_1',
    payment_method: 'pm_1',
    off_session: true,
    confirm: true,
    // Separate charges and transfers, as payment-intent: no transfer_data or
    // on_behalf_of, so the money is held by Spot Check until delivery.
    metadata: { payment_id: 'pay-1', payer_id: 'user-1', kind: 'filming_session' },
  });
  // The same key payment-intent uses, so a retried accept, or a skater
  // retrying on-session, never makes a second intent for one payment.
  assertEquals(options, { idempotencyKey: 'pi_pay-1' });
});

Deno.test('a card decline is a declined charge, with the intent to retry on', () => {
  const error = {
    type: 'StripeCardError',
    code: 'card_declined',
    decline_code: 'insufficient_funds',
    raw: { payment_intent: { id: 'pi_1', status: 'requires_payment_method' } },
  };

  assertEquals(declinedCharge(error), { paymentIntentId: 'pi_1', reason: 'insufficient_funds' });
});

Deno.test('a card that needs the skater to authenticate is declined too', () => {
  // Off-session there is nobody to complete 3D Secure; the skater does it on
  // the retry, on-session.
  const error = {
    type: 'StripeCardError',
    code: 'authentication_required',
    raw: { payment_intent: { id: 'pi_2' } },
  };

  assertEquals(declinedCharge(error), {
    paymentIntentId: 'pi_2',
    reason: 'authentication_required',
  });
});

Deno.test('anything else is not a decline, and is left to fail loudly', () => {
  assertEquals(declinedCharge({ type: 'StripeAPIError', message: 'boom' }), null);
  assertEquals(declinedCharge(new Error('network')), null);
  assertEquals(declinedCharge(null), null);
});

// --- Paying on-session (PaymentSheet) ---------------------------------------

Deno.test('a payment not yet charged can be paid on-session', () => {
  assertEquals(canPayOnSession('pending', 'filming_session'), true);
  assertEquals(canPayOnSession('processing', 'filming_session'), true);
});

Deno.test('a declined session charge can be retried with another card', () => {
  // "Use another payment method to keep it" (PaymentStatusScreen).
  assertEquals(canPayOnSession('declined', 'filming_session'), true);
});

Deno.test('a declined late fee is not retried here, and nothing paid or closed is', () => {
  assertEquals(canPayOnSession('declined', 'late_cancel_fee'), false);
  for (const state of ['held', 'released', 'refunded', 'credited', 'cancelled']) {
    assertEquals(canPayOnSession(state, 'filming_session'), false, state);
  }
});
