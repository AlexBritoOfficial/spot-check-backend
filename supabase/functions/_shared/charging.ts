// Saving a card and charging it: the decisions setup-intent,
// accept-filming-request and payment-intent share, as plain functions over
// plain values so they can be tested without Stripe (charging_test.ts).

export interface IdentityColumns {
  identity_verified_at: string | null;
  identity_is_adult: boolean | null;
}

export type GateRefusal = { error: string; requires: 'identity' | 'adult' };

/**
 * Null when this person may move money; otherwise the refusal to send.
 *
 * Trust/IDVerifyScreen.swift:19 -- verification is triggered by money moving,
 * not by holding a capability. A skater saving a card for a booking is
 * agreeing to be charged the moment a filmer accepts, so setup-intent applies
 * this as payment-intent always has. `profiles.age` is self-reported and is
 * never the gate; identity_is_adult is.
 */
export function moneyMovementGate(profile: IdentityColumns): GateRefusal | null {
  if (!profile.identity_verified_at) {
    return { error: 'identity_verification_required', requires: 'identity' };
  }
  if (profile.identity_is_adult !== true) {
    return { error: 'adult_verification_required', requires: 'adult' };
  }
  return null;
}

/** Structurally a Stripe.SetupIntentCreateParams; kept Stripe-free to test. */
export interface SetupIntentParams {
  customer: string;
  usage: 'off_session';
  automatic_payment_methods: { enabled: boolean };
  metadata: Record<string, string>;
}

/** Structurally a Stripe.PaymentIntentCreateParams; kept Stripe-free to test. */
export interface OffSessionChargeParams {
  amount: number;
  currency: string;
  customer: string;
  payment_method: string;
  off_session: boolean;
  confirm: boolean;
  metadata: Record<string, string>;
}

export interface StripeCall<Params> {
  params: Params;
  options: { idempotencyKey: string };
}

/**
 * Saves a card at "Confirm request" for an off-session charge later
 * (CheckoutScreen: "Now: nothing charged / your card is saved").
 */
export function setupIntentForRequest(
  requestId: string,
  userId: string,
  customerId: string,
): StripeCall<SetupIntentParams> {
  return {
    params: {
      customer: customerId,
      usage: 'off_session',
      automatic_payment_methods: { enabled: true },
      // The webhook's only link back to the request.
      metadata: { filming_request_id: requestId, payer_id: userId },
    },
    // One SetupIntent per request, however often Confirm is tapped.
    options: { idempotencyKey: `seti_${requestId}` },
  };
}

export interface ChargeablePayment {
  id: string;
  total_cents: number;
  currency: string;
  payer_id: string;
  kind: string;
}

/**
 * The charge when a filmer accepts: the payments row's own amount (never one
 * from a request body), confirmed immediately against the saved card with the
 * skater not present.
 */
export function offSessionCharge(
  payment: ChargeablePayment,
  customerId: string,
  paymentMethodId: string,
): StripeCall<OffSessionChargeParams> {
  return {
    params: {
      amount: payment.total_cents,
      currency: payment.currency,
      customer: customerId,
      payment_method: paymentMethodId,
      off_session: true,
      confirm: true,
      // Separate charges and transfers: the charge lands in the platform
      // balance and release-payment transfers it on delivery. No
      // transfer_data or on_behalf_of, which would pay the filmer now.
      metadata: { payment_id: payment.id, payer_id: payment.payer_id, kind: payment.kind },
    },
    // Shared with payment-intent, so one payment never gets two intents.
    options: { idempotencyKey: `pi_${payment.id}` },
  };
}

export interface DeclinedCharge {
  paymentIntentId: string | null;
  reason: string;
}

/**
 * The decline in a failed off-session confirm, or null if it wasn't one.
 *
 * stripe-node throws a StripeCardError when the bank declines or when the
 * card needs 3D Secure, which can't happen with nobody there. Either way the
 * intent is left in requires_payment_method, and the skater retries it
 * on-session. Any other error isn't a decline and should fail the request.
 */
export function declinedCharge(error: unknown): DeclinedCharge | null {
  if (typeof error !== 'object' || error === null) return null;
  const e = error as {
    type?: string;
    code?: string;
    decline_code?: string;
    raw?: { payment_intent?: { id?: string } };
    payment_intent?: { id?: string };
  };
  if (e.type !== 'StripeCardError') return null;
  return {
    paymentIntentId: e.raw?.payment_intent?.id ?? e.payment_intent?.id ?? null,
    reason: e.decline_code ?? e.code ?? 'card_declined',
  };
}

/**
 * Whether payment-intent may (re)open a payment for PaymentSheet: anything
 * not charged yet, and a declined session charge -- "Use another payment
 * method to keep it" (PaymentStatusScreen). Never a payment that is paid,
 * refunded or closed, which would charge twice.
 */
export function canPayOnSession(state: string, kind: string): boolean {
  if (state === 'pending' || state === 'processing') return true;
  return state === 'declined' && kind === 'filming_session';
}
