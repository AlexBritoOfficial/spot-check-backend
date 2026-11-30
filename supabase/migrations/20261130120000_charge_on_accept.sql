-- R2d: save a card when the skater confirms a request, charge it when a
-- filmer accepts.
--
-- The canvas decided the timing (CheckoutScreen, "WHEN YOU'RE CHARGED"):
--   "Now: nothing charged"
--   "A filmer accepts: their rate + 15% is charged and held by Spot Check"
--   "You both confirm the session"
-- So "Confirm request" saves a card with a SetupIntent (setup-intent), and
-- accepting writes the session charge, which accept-filming-request collects
-- off-session from that card.
--
-- A declined charge (Alex, 2026-11-30: "Hold it, skater retries"): the
-- booking stands, the skater pays with another card from PaymentStatusScreen
-- ("Use another payment method to keep it"), and until it's paid either side
-- can cancel with no strike and no fee. No timers.
--
-- Refunding a paid booking that is cancelled, and collecting the late fee,
-- are R2e. Until then a cancelled paid booking stays held (never released,
-- since release-payment needs a delivery) and is refunded by hand.

-- ---------------------------------------------------------------------------
-- The card a request will be charged to
-- ---------------------------------------------------------------------------

-- Written only by the server: setup-intent sets the SetupIntent, and the
-- setup_intent.succeeded webhook records the card through
-- record_setup_intent_card. Requests have no client write path at all (every
-- change goes through a function), so no grant change is needed. A party can
-- read these; a payment method id is useless without the secret key.
alter table public.filming_requests
  add column stripe_setup_intent_id   text unique,
  add column stripe_payment_method_id text,
  add column card_saved_at            timestamptz,
  add constraint filming_requests_card_has_method
    check (card_saved_at is null or stripe_payment_method_id is not null);

-- Spot Check's 15% on top of a filming session, as basis points of the rate.
-- The skater bears it; the filmer keeps their whole rate. Stated separately
-- from late_cancel_fee_basis_points on purpose (see that function), and
-- matching PaymentFees.filmingSessionPercent in the iOS app.
create or replace function public.filming_session_fee_basis_points()
returns integer
language sql
immutable
set search_path = ''
as $$ select 1500 $$;

-- ---------------------------------------------------------------------------
-- Recording the saved card (stripe-webhook, setup_intent.succeeded)
-- ---------------------------------------------------------------------------

-- Only for the SetupIntent this request issued, and only while it is open:
-- once accepted, the card is fixed, and a declined charge is retried on the
-- charge itself (payment-intent), not by swapping the request's card.
create or replace function public.record_setup_intent_card(
  p_request_id        uuid,
  p_setup_intent_id   text,
  p_payment_method_id text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.filming_requests
     set stripe_payment_method_id = p_payment_method_id,
         card_saved_at            = now()
   where id = p_request_id
     and stripe_setup_intent_id = p_setup_intent_id
     and status = 'requested';
  if not found then
    raise exception 'no open request % for SetupIntent %', p_request_id, p_setup_intent_id
      using errcode = '22023';
  end if;
end;
$$;

revoke all on function public.record_setup_intent_card(uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.record_setup_intent_card(uuid, text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Accepting: only the server, and it writes the charge in the same step
-- ---------------------------------------------------------------------------

-- The rules of accept_filming_request (20261125120000), unchanged, for a
-- filmer the accept-filming-request Edge Function has authenticated, plus:
--   * the request must have a saved card -- there is nothing to charge
--     otherwise. A card can only be saved by a verified adult (setup-intent
--     checks), so this is also where booking's ID rule holds.
--   * accepting writes the pending session charge in the same transaction,
--     so a request is never accepted without one.
--   * accepting again by the same filmer returns that charge rather than
--     failing, so the Edge Function can retry a charge that didn't start.
-- Returns the charge's payments.id.
create or replace function public.accept_filming_request_for(
  p_filmer_id   uuid,
  p_request_id  uuid,
  p_quote_cents integer default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_request    public.filming_requests%rowtype;
  v_profile    public.filmer_profiles%rowtype;
  v_rate       integer;
  v_fee        integer;
  v_payment_id uuid;
begin
  if p_filmer_id is null or not public.is_bookable_filmer(p_filmer_id) then
    raise exception 'only an active filmer can accept requests' using errcode = '42501';
  end if;

  -- Locked so two filmers accepting at once cannot both win.
  select * into v_request
    from public.filming_requests
   where id = p_request_id
     for update;

  if not found then
    raise exception 'no such request %', p_request_id using errcode = '22023';
  end if;

  if v_request.skater_id = p_filmer_id then
    raise exception 'you cannot film your own request' using errcode = '42501';
  end if;

  if v_request.requested_filmer_id is not null and v_request.requested_filmer_id <> p_filmer_id then
    raise exception 'this request was sent to another filmer' using errcode = '42501';
  end if;

  if v_request.status = 'accepted' and v_request.filmer_id = p_filmer_id then
    select id into v_payment_id
      from public.payments
     where filming_request_id = p_request_id and kind = 'filming_session';
    if v_payment_id is not null then
      return v_payment_id;
    end if;
  end if;

  if v_request.status <> 'requested' then
    raise exception 'this request is no longer open' using errcode = '22023';
  end if;

  if v_request.starts_at <= now() then
    raise exception 'this session has already started' using errcode = '22023';
  end if;

  if v_request.card_saved_at is null then
    raise exception 'the skater has not saved a card for this request yet'
      using errcode = '22023';
  end if;

  select * into v_profile from public.filmer_profiles where user_id = p_filmer_id;

  v_rate := case v_request.package
    -- Billed by the minute at the hourly rate, rounded to the cent.
    when 'hourly_street' then round(
           v_profile.hourly_rate_cents
           * extract(epoch from (v_request.ends_at - v_request.starts_at)) / 3600.0)::integer
    when 'park_drop_in'  then v_profile.park_drop_in_cents
    when 'full_edit'     then p_quote_cents
  end;

  if v_rate is null then
    raise exception 'set a price for this package before accepting it'
      using errcode = '22023';
  end if;

  if v_rate < 0 then
    raise exception 'a price cannot be negative' using errcode = '22023';
  end if;

  update public.filming_requests
     set status      = 'accepted',
         filmer_id   = p_filmer_id,
         accepted_at = now(),
         rate_cents  = v_rate
   where id = p_request_id;

  -- 15% on top, borne by the skater: payments_fee_model_consistent holds
  -- total = rate + fee and the filmer's share = the whole rate.
  v_fee := round(v_rate * public.filming_session_fee_basis_points() / 10000.0)::integer;

  insert into public.payments (
    kind, state, payer_id, payee_id, filming_request_id,
    subtotal_cents, fee_cents, fee_basis_points, fee_bearer,
    total_cents, payee_amount_cents
  ) values (
    'filming_session', 'pending', v_request.skater_id, p_filmer_id, p_request_id,
    v_rate, v_fee, public.filming_session_fee_basis_points(), 'payer',
    v_rate + v_fee, v_rate
  )
  returning id into v_payment_id;

  insert into public.payment_events (payment_id, state, note)
  values (v_payment_id, 'pending', 'Filmer accepted');

  return v_payment_id;
end;
$$;

revoke all on function public.accept_filming_request_for(uuid, uuid, integer)
  from public, anon, authenticated;
grant execute on function public.accept_filming_request_for(uuid, uuid, integer) to service_role;

-- The app's old way in. Accepting must charge, and charging is a Stripe call
-- only an Edge Function can make, so the app loses it; anyone still holding
-- the privilege is told where to go instead.
create or replace function public.accept_filming_request(
  p_request_id  uuid,
  p_quote_cents integer default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  raise exception 'accept requests through the accept-filming-request function'
    using errcode = '42501';
end;
$$;

revoke all on function public.accept_filming_request(uuid, integer) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Discover: only requests a filmer could accept
-- ---------------------------------------------------------------------------

-- The policy from 20261125120000, plus a saved card. Without one the request
-- can't be accepted, so a skater who backed out of the card sheet would
-- otherwise leave a request in every filmer's Discover that fails when they
-- tap Accept.
drop policy "bookable filmers read open requests" on public.filming_requests;

create policy "bookable filmers read open requests"
  on public.filming_requests for select to authenticated
  using (
    status = 'requested'
    and starts_at > now()
    and card_saved_at is not null
    and skater_id <> auth.uid()
    and (requested_filmer_id is null or requested_filmer_id = auth.uid())
    and public.is_bookable_filmer(auth.uid())
    and not exists (
      select 1 from public.filming_request_passes p
       where p.request_id = filming_requests.id and p.filmer_id = auth.uid()
    )
  );

-- ---------------------------------------------------------------------------
-- Cancelling an unpaid booking: no strike, no fee
-- ---------------------------------------------------------------------------

-- cancel_filming_request (20261125120000) with one rule added: while the
-- session charge is unpaid -- not charged yet ('pending') or declined -- a
-- late cancellation by either side costs nothing, and the charge is
-- cancelled so it can't be retried. A skater whose card was declined owes no
-- fee for a session they never paid for, and a filmer stuck with an unpaid
-- booking can walk away without a strike.
--
-- A request with no session charge at all was accepted before R2d; it keeps
-- the old rules.
create or replace function public.cancel_filming_request(p_request_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user         uuid := auth.uid();
  v_request      public.filming_requests%rowtype;
  v_by           public.request_party;
  v_late         boolean;
  v_fee          integer;
  v_charge_id    uuid;
  v_charge_state public.payment_state;
  v_unpaid       boolean;
begin
  select * into v_request
    from public.filming_requests
   where id = p_request_id
     for update;

  if not found then
    raise exception 'no such request %', p_request_id using errcode = '22023';
  end if;

  if v_user = v_request.skater_id then
    v_by := 'skater';
  elsif v_user = v_request.filmer_id then
    v_by := 'filmer';
  else
    raise exception 'only the skater or the accepted filmer can cancel'
      using errcode = '42501';
  end if;

  if v_request.status = 'cancelled' then
    raise exception 'this request is already cancelled' using errcode = '22023';
  end if;

  v_late := public.is_late_cancellation(v_request.starts_at, now());

  update public.filming_requests
     set status                = 'cancelled',
         cancelled_at          = now(),
         cancelled_by          = v_by,
         cancellation_was_late = v_late
   where id = p_request_id;

  select id, state into v_charge_id, v_charge_state
    from public.payments
   where filming_request_id = p_request_id and kind = 'filming_session';
  v_unpaid := coalesce(v_charge_state in ('pending', 'declined'), false);

  if v_unpaid then
    perform public.record_payment_event(v_charge_id, 'cancelled', 'Request cancelled before payment');
  end if;

  if not v_late or v_request.status <> 'accepted' or v_unpaid then
    -- Nothing is owed on time, on a request nobody had accepted, or on a
    -- booking that was never paid. It is still recorded as late, for the
    -- history.
    return;
  end if;

  if v_by = 'filmer' then
    -- A strike, capped at 3; the third pauses the profile.
    update public.filmer_profiles
       set strike_count = least(strike_count + 1, 3),
           paused_at    = case when strike_count + 1 >= 3
                               then coalesce(paused_at, now()) else paused_at end
     where user_id = v_user;

    update public.profile_capabilities
       set status = 'paused'
     where user_id = v_user
       and capability = 'filmer'
       and status = 'active'
       and exists (select 1 from public.filmer_profiles
                    where user_id = v_user and strike_count >= 3);
  else
    -- 15% of the rate to Spot Check, recorded as pending; collecting it is R2e.
    v_fee := round(v_request.rate_cents * public.late_cancel_fee_basis_points() / 10000.0)::integer;

    insert into public.payments (
      kind, state, payer_id, payee_id, filming_request_id,
      subtotal_cents, fee_cents, fee_basis_points, fee_bearer,
      total_cents, payee_amount_cents
    ) values (
      'late_cancel_fee', 'pending', v_user, null, p_request_id,
      0, v_fee, public.late_cancel_fee_basis_points(), 'payer',
      v_fee, 0
    );
  end if;
end;
$$;

revoke all on function public.cancel_filming_request(uuid) from public, anon;
grant execute on function public.cancel_filming_request(uuid) to authenticated;
