// The payer's Stripe Customer, created the first time they save a card or
// pay. Shared by payment-intent and setup-intent so there is one way to make
// one, and so a skater who saves a card at Confirm request and later retries
// a declined charge sees the same saved cards.
import type { SupabaseClient } from 'npm:@supabase/supabase-js@2.119.2';
import { stripe } from './stripe.ts';

export async function ensureCustomer(
  db: SupabaseClient,
  user: { id: string; email?: string },
  existingCustomerId: string | null,
): Promise<string> {
  if (existingCustomerId) return existingCustomerId;

  const customer = await stripe.customers.create(
    { email: user.email, metadata: { user_id: user.id } },
    // Two first payments racing must not make two Customers.
    { idempotencyKey: `cus_${user.id}` },
  );

  // Written with the admin client: stripe_customer_id is excluded from the
  // authenticated column GRANT precisely so a client cannot point itself at
  // someone else's saved cards.
  const { error } = await db
    .from('profiles')
    .update({ stripe_customer_id: customer.id })
    .eq('id', user.id);
  if (error) throw error;

  return customer.id;
}
