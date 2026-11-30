-- R2d: a card is saved when the skater confirms a request, and accepting it
-- writes the session charge that the accept-filming-request Edge Function
-- then collects off-session.
--
-- The canvas's CheckoutScreen draws the timeline this enforces:
--   "Now: nothing charged" -> "A filmer accepts: their rate + 15% is charged
--   and held by Spot Check" -> "You both confirm the session".
-- And its PaymentStatusScreen draws the decline (Alex, 2026-11-30: hold the
-- booking, the skater retries): "the booking isn't confirmed yet. Use another
-- payment method to keep it." Until it's paid, either side can cancel with
-- no strike and no fee.
--
-- Seed fixtures used: 1111 skater, 2222 filmer ($60/hr, $40 drop-in).

begin;

create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(33);

-- ---------------------------------------------------------------------------
-- Fixtures, as postgres
-- ---------------------------------------------------------------------------

insert into public.filming_requests
  (id, skater_id, requested_filmer_id, package, lat, lng,
   starts_at, ends_at, lighting, security_risk)
values
  -- no card saved yet
  ('c0000000-0000-4000-8000-000000000001', '11111111-1111-4111-8111-111111111111', null,
   'hourly_street', 42.3493, -71.0767,
   now() + interval '2 days', now() + interval '2 days 2 hours', 'daylight', 'low'),
  -- card saved: accept writes the charge
  ('c0000000-0000-4000-8000-000000000002', '11111111-1111-4111-8111-111111111111', null,
   'hourly_street', 42.3493, -71.0767,
   now() + interval '2 days', now() + interval '2 days 2 hours', 'daylight', 'low'),
  -- full edit, card saved: the fee is on the quote
  ('c0000000-0000-4000-8000-000000000003', '11111111-1111-4111-8111-111111111111', null,
   'full_edit', 42.3493, -71.0767,
   now() + interval '4 days', now() + interval '4 days 8 hours', 'daylight', 'low'),
  -- for recording the card from the webhook
  ('c0000000-0000-4000-8000-000000000004', '11111111-1111-4111-8111-111111111111', null,
   'hourly_street', 42.3493, -71.0767,
   now() + interval '3 days', now() + interval '3 days 2 hours', 'daylight', 'low');

update public.filming_requests
   set stripe_setup_intent_id = 'seti_c2', stripe_payment_method_id = 'pm_c2', card_saved_at = now()
 where id = 'c0000000-0000-4000-8000-000000000002';
update public.filming_requests
   set stripe_setup_intent_id = 'seti_c3', stripe_payment_method_id = 'pm_c3', card_saved_at = now()
 where id = 'c0000000-0000-4000-8000-000000000003';
update public.filming_requests
   set stripe_setup_intent_id = 'seti_c4'
 where id = 'c0000000-0000-4000-8000-000000000004';

-- Accepted, late (starts in 3 hours), each with a session charge in a
-- different state, for the cancellation rule.
insert into public.filming_requests
  (id, skater_id, filmer_id, package, lat, lng, starts_at, ends_at,
   lighting, security_risk, status, accepted_at, rate_cents)
select ('c0000000-0000-4000-8000-0000000000' || n)::uuid,
       '11111111-1111-4111-8111-111111111111', '22222222-2222-4222-8222-222222222222',
       'hourly_street', 42.3493, -71.0767,
       now() + interval '3 hours', now() + interval '5 hours', 'daylight', 'low',
       'accepted', now(), 12000
  from unnest(array['11', '12', '13', '14', '15']) as n;

insert into public.payments
  (kind, state, payer_id, payee_id, filming_request_id,
   subtotal_cents, fee_cents, fee_basis_points, fee_bearer, total_cents, payee_amount_cents)
select 'filming_session', s.state::public.payment_state,
       '11111111-1111-4111-8111-111111111111', '22222222-2222-4222-8222-222222222222',
       ('c0000000-0000-4000-8000-0000000000' || s.n)::uuid,
       12000, 1800, 1500, 'payer', 13800, 12000
  from (values ('11', 'pending'),   -- filmer cancels late, never charged
               ('12', 'declined'),  -- skater cancels late, card declined
               ('13', 'held'),      -- skater cancels late, paid
               ('14', 'held'),      -- filmer cancels late, paid
               ('15', 'declined')   -- filmer cancels late, card declined
       ) as s(n, state);

-- ---------------------------------------------------------------------------
-- Shape
-- ---------------------------------------------------------------------------

select has_column('public', 'filming_requests', 'stripe_setup_intent_id',
  'a request remembers the SetupIntent that saves its card');
select has_column('public', 'filming_requests', 'stripe_payment_method_id',
  'a request remembers the card to charge when a filmer accepts');
select has_column('public', 'filming_requests', 'card_saved_at',
  'a request records when its card was saved');
select is(public.filming_session_fee_basis_points(), 1500,
  'a filming session adds 15% on top (PaymentFees.filmingSessionPercent)');

-- ---------------------------------------------------------------------------
-- Who can accept: only the server, so accepting and charging stay together
-- ---------------------------------------------------------------------------

select is(has_function_privilege('authenticated',
    'public.accept_filming_request(uuid, integer)', 'execute'), false,
  'the app can no longer accept directly: nothing is accepted without being charged');
select is(has_function_privilege('authenticated',
    'public.accept_filming_request_for(uuid, uuid, integer)', 'execute'), false,
  'the app cannot call the server-only accept either');
select is(has_function_privilege('anon',
    'public.accept_filming_request_for(uuid, uuid, integer)', 'execute'), false,
  'nor can anon');
select is(has_function_privilege('service_role',
    'public.accept_filming_request_for(uuid, uuid, integer)', 'execute'), true,
  'the Edge Function (service role) can');
select is(has_function_privilege('authenticated',
    'public.record_setup_intent_card(uuid, text, text)', 'execute'), false,
  'only the webhook records a saved card');

-- ---------------------------------------------------------------------------
-- Filmers only see requests they could accept
-- ---------------------------------------------------------------------------

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-4222-8222-222222222222","role":"authenticated"}', true);
set local role authenticated;

select is(
  (select count(*)::int from public.filming_requests
    where id in ('c0000000-0000-4000-8000-000000000001', 'c0000000-0000-4000-8000-000000000004')),
  0, 'an open request whose skater has not finished saving a card is not in a filmer''s Discover');
select is(
  (select count(*)::int from public.filming_requests where id = 'c0000000-0000-4000-8000-000000000002'),
  1, 'once the card is saved, it is');

reset role;
set local role service_role;

-- ---------------------------------------------------------------------------
-- Accepting needs a saved card, and writes the session charge
-- ---------------------------------------------------------------------------

select throws_ok(
  $$select public.accept_filming_request_for('22222222-2222-4222-8222-222222222222',
                                             'c0000000-0000-4000-8000-000000000001')$$,
  '22023', 'the skater has not saved a card for this request yet',
  'a request with no saved card cannot be accepted: there is nothing to charge');
select is(
  (select status::text from public.filming_requests where id = 'c0000000-0000-4000-8000-000000000001'),
  'requested', 'and it stays open');

select isnt(
  public.accept_filming_request_for('22222222-2222-4222-8222-222222222222',
                                    'c0000000-0000-4000-8000-000000000002'),
  null, 'accepting a request with a saved card returns the new payment''s id');

select results_eq(
  $$select status::text, filmer_id, rate_cents
      from public.filming_requests where id = 'c0000000-0000-4000-8000-000000000002'$$,
  $$values ('accepted', '22222222-2222-4222-8222-222222222222'::uuid, 12000)$$,
  'the request is accepted at 2 hours of the filmer''s $60/hr');

select results_eq(
  $$select kind::text, state::text, payer_id, payee_id,
           subtotal_cents, fee_cents, fee_basis_points, fee_bearer::text,
           total_cents, payee_amount_cents, currency, stripe_payment_intent_id is null
      from public.payments where filming_request_id = 'c0000000-0000-4000-8000-000000000002'$$,
  $$values ('filming_session', 'pending',
            '11111111-1111-4111-8111-111111111111'::uuid, '22222222-2222-4222-8222-222222222222'::uuid,
            12000, 1800, 1500, 'payer', 13800, 12000, 'usd', true)$$,
  'the charge is the $120 rate plus 15% ($18) on top, $138 from the skater, all $120 to the filmer, not charged yet');

select is(
  (select count(*)::int from public.payment_events pe
     join public.payments p on p.id = pe.payment_id
    where p.filming_request_id = 'c0000000-0000-4000-8000-000000000002'),
  1, 'the charge starts its timeline');

select is(
  (select public.accept_filming_request_for('22222222-2222-4222-8222-222222222222',
                                            'c0000000-0000-4000-8000-000000000002')),
  (select id from public.payments where filming_request_id = 'c0000000-0000-4000-8000-000000000002'),
  'accepting again by the same filmer returns the same charge, so the Edge Function can retry a charge that failed to start');
select is(
  (select count(*)::int from public.payments
    where filming_request_id = 'c0000000-0000-4000-8000-000000000002' and kind = 'filming_session'),
  1, 'and writes no second charge');

select throws_ok(
  $$select public.accept_filming_request_for('66666666-6666-4666-8666-666666666666',
                                             'c0000000-0000-4000-8000-000000000002')$$,
  null, null, 'another filmer still cannot take an accepted request');

select lives_ok(
  $$select public.accept_filming_request_for('22222222-2222-4222-8222-222222222222',
                                             'c0000000-0000-4000-8000-000000000003', 75000)$$,
  'a full edit with a saved card can be accepted with a quote');
select results_eq(
  $$select subtotal_cents, fee_cents, total_cents, payee_amount_cents
      from public.payments where filming_request_id = 'c0000000-0000-4000-8000-000000000003'$$,
  $$values (75000, 11250, 86250, 75000)$$,
  'a $750 quote adds $112.50, $862.50 from the skater');

-- ---------------------------------------------------------------------------
-- Recording the saved card (setup_intent.succeeded)
-- ---------------------------------------------------------------------------

select lives_ok(
  $$select public.record_setup_intent_card('c0000000-0000-4000-8000-000000000004', 'seti_c4', 'pm_c4')$$,
  'the webhook records the card for the SetupIntent the request issued');
select results_eq(
  $$select stripe_payment_method_id, card_saved_at is not null
      from public.filming_requests where id = 'c0000000-0000-4000-8000-000000000004'$$,
  $$values ('pm_c4'::text, true)$$, 'the request now has a card to charge');

select throws_ok(
  $$select public.record_setup_intent_card('c0000000-0000-4000-8000-000000000004', 'seti_other', 'pm_x')$$,
  '22023', null,
  'a SetupIntent the request did not issue cannot set its card');
select is(
  (select stripe_payment_method_id from public.filming_requests
    where id = 'c0000000-0000-4000-8000-000000000004'),
  'pm_c4', 'so the card is unchanged');

select throws_ok(
  $$select public.record_setup_intent_card('c0000000-0000-4000-8000-000000000002', 'seti_c2', 'pm_new')$$,
  '22023', null,
  'an accepted request''s card is fixed: a declined charge is retried on the charge itself');

-- ---------------------------------------------------------------------------
-- Cancelling while unpaid: no strike, no fee (Alex, 2026-11-30)
-- ---------------------------------------------------------------------------

reset role;

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-4222-8222-222222222222","role":"authenticated"}', true);
set local role authenticated;

select public.cancel_filming_request('c0000000-0000-4000-8000-000000000011');
select public.cancel_filming_request('c0000000-0000-4000-8000-000000000015');

reset role;

select is(
  (select strike_count from public.filmer_profiles
    where user_id = '22222222-2222-4222-8222-222222222222'),
  0, 'a filmer cancelling late before the skater was charged, or after a decline, is not a strike');

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-4222-8222-222222222222","role":"authenticated"}', true);
set local role authenticated;

select public.cancel_filming_request('c0000000-0000-4000-8000-000000000014');

reset role;

select is(
  (select strike_count from public.filmer_profiles
    where user_id = '22222222-2222-4222-8222-222222222222'),
  1, 'a filmer cancelling late after the skater paid is still a strike');

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select public.cancel_filming_request('c0000000-0000-4000-8000-000000000012');
select public.cancel_filming_request('c0000000-0000-4000-8000-000000000013');

reset role;

select is(
  (select count(*)::int from public.payments
    where filming_request_id = 'c0000000-0000-4000-8000-000000000012' and kind = 'late_cancel_fee'),
  0, 'a skater cancelling late after their card was declined owes no fee');
select is(
  (select count(*)::int from public.payments
    where filming_request_id = 'c0000000-0000-4000-8000-000000000013' and kind = 'late_cancel_fee'),
  1, 'a skater cancelling late after paying still owes the 15% fee');
select results_eq(
  $$select filming_request_id, state::text from public.payments
     where kind = 'filming_session'
       and filming_request_id in ('c0000000-0000-4000-8000-000000000011',
                                  'c0000000-0000-4000-8000-000000000012',
                                  'c0000000-0000-4000-8000-000000000013')
     order by filming_request_id$$,
  $$values ('c0000000-0000-4000-8000-000000000011'::uuid, 'cancelled'),
           ('c0000000-0000-4000-8000-000000000012'::uuid, 'cancelled'),
           ('c0000000-0000-4000-8000-000000000013'::uuid, 'held')$$,
  'an unpaid charge is cancelled with its request, so it cannot be retried; a paid one stays held (refunds are R2e)');
select results_eq(
  $$select status::text, cancellation_was_late
      from public.filming_requests where id = 'c0000000-0000-4000-8000-000000000012'$$,
  $$values ('cancelled', true)$$, 'the unpaid cancellation is still recorded as late, for the history');

select * from finish();
rollback;
