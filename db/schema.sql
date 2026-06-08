-- ============================================================
--  A.N.D. EVENTS — TICKETING PLATFORM
--  Phase 1: Database schema (the lockdown backend) — HARDENED
--  Runs on: Supabase (Postgres). Paste into Supabase SQL Editor.
--
--  Design goals:
--   - Multi-event from day one (events table is the root)
--   - No double-booking EVER (row locking + status gate + self-healing holds)
--   - A seat/ticket only becomes "sold" when Stripe confirms payment
--   - Track everything per order; CSV-exportable
--   - Safe on Supabase: Row-Level Security ON everywhere, all mutations
--     go through SECURITY DEFINER functions (the public anon key can NOT
--     rewrite seats, invent totals, or read other buyers' data)
--
--  What changed vs the first draft (the no-double-booking review):
--   1. RLS enabled on ALL tables (Supabase exposes tables over REST by
--      default — without this the public key could edit seats/orders).
--   2. claim_seat() now self-heals expired holds inside the same lock, so
--      correctness never depends on the cron timing.
--   3. seat_holds is linked to an order; confirm_order() is the ONLY path
--      to "sold", is idempotent (Stripe redelivers events), locks every
--      seat, and flags conflicts instead of silently double-booking.
--   4. Discount usage increments atomically (no coupon oversell).
--   5. Non-seated capacity (Day 1 general entry) is enforced via sold_count.
--   6. seat_tiers table = single source of truth for the editable map's
--      colors AND prices (resolves the General $75-vs-$50 question per day).
-- ============================================================

create extension if not exists pgcrypto;  -- gen_random_uuid()

-- ============================================================
--  CATALOG TABLES
-- ============================================================

-- ---------- EVENTS (the root: Q3, Q4, external events...) ----------
create table events (
  id              uuid primary key default gen_random_uuid(),
  name            text not null,                 -- "Elevate & Shine July 2026"
  slug            text unique not null,          -- "elevate-shine-july-2026"
  starts_on       date,
  ends_on         date,
  status          text not null default 'draft'
                  check (status in ('draft','live','closed')),
  created_at      timestamptz not null default now()
);

-- ---------- EVENT DAYS (Day 1 office, Day 2 venue) ----------
create table event_days (
  id              uuid primary key default gen_random_uuid(),
  event_id        uuid not null references events(id) on delete cascade,
  label           text not null,                 -- "Day 1: Builder's Bootcamp"
  day_date        date,
  location_name   text,                          -- "The Way World Outreach"
  location_addr   text,
  has_seat_map    boolean not null default false,-- Day 2 = true, Day 1 = false
  sort_order      int not null default 0
);
create index event_days_event_idx on event_days (event_id, sort_order);

-- ---------- SEAT TIERS (per day: color + PRICE for the visual editor) ----------
-- Single source of truth for the editable map. The operator sets the color
-- and price here; seats inherit their tier. Prices live per-day so the same
-- tier name can differ between days if ever needed.
create table seat_tiers (
  id              uuid primary key default gen_random_uuid(),
  event_day_id    uuid not null references event_days(id) on delete cascade,
  tier            text not null,                 -- 'vip' | 'preferred' | 'general'
  label           text not null,                 -- "VIP"
  color           text not null default '#cccccc',-- hex shown on the map
  price_cents     int not null,                  -- 15000 = $150.00
  sort_order      int not null default 0,
  unique (event_day_id, tier)
);

-- ---------- TICKET TYPES (VIP $150, Preferred $100, General $50) ----------
create table ticket_types (
  id              uuid primary key default gen_random_uuid(),
  event_id        uuid not null references events(id) on delete cascade,
  name            text not null,                 -- "VIP Ticket"
  price_cents     int not null,                  -- 15000 = $150.00
  seat_tier       text,                          -- 'vip'|'preferred'|'general'|null
  -- capacity is only meaningful for NON-seated tickets (e.g. Day 1 GA,
  -- livestream). For seated tiers, the physical seats ARE the capacity.
  capacity        int,                           -- null = unlimited
  sold_count      int not null default 0,        -- enforced for non-seated only
  description     text,
  sort_order      int not null default 0,
  active          boolean not null default true
);
create index ticket_types_event_idx on ticket_types (event_id);

-- ---------- BUNDLES (2 VIP + 10 Preferred = $1200; 25 GA = $500) ----------
create table bundles (
  id              uuid primary key default gen_random_uuid(),
  event_id        uuid not null references events(id) on delete cascade,
  name            text not null,
  price_cents     int not null,
  description     text,
  active          boolean not null default true,
  sort_order      int not null default 0
);

-- what's inside a bundle (e.g. 2 of VIP type, 10 of Preferred type)
create table bundle_items (
  id              uuid primary key default gen_random_uuid(),
  bundle_id       uuid not null references bundles(id) on delete cascade,
  ticket_type_id  uuid not null references ticket_types(id),
  quantity        int not null
);

-- ---------- SEATS (the editable seat map; one row per physical seat) ----------
create table seats (
  id              uuid primary key default gen_random_uuid(),
  event_day_id    uuid not null references event_days(id) on delete cascade,
  section         text not null,                 -- "VIP-C", "PREF-FL", "GEN-L"
  seat_tier       text not null,                 -- 'vip'|'preferred'|'general'
  row_label       text not null,                 -- "A"
  seat_number     int not null,                  -- 1, 2, 3...
  pos_x           numeric not null default 0,    -- visual position (admin editor)
  pos_y           numeric not null default 0,
  -- THE STATUS FIELD that prevents double-booking:
  status          text not null default 'available'
                  check (status in ('available','held','sold','blocked')),
  order_id        uuid,                          -- set when sold (FK added below)
  unique (event_day_id, section, row_label, seat_number)
);
create index seats_day_status_idx on seats (event_day_id, status);
create index seats_order_idx on seats (order_id);

-- ---------- SEAT HOLDS (the 10-min timer that prevents double-booking) ----------
create table seat_holds (
  id              uuid primary key default gen_random_uuid(),
  seat_id         uuid not null references seats(id) on delete cascade,
  session_token   text not null,                 -- the buyer's browser session
  order_id        uuid,                          -- set when checkout starts (FK below)
  expires_at      timestamptz not null,          -- now() + 10 minutes
  created_at      timestamptz not null default now()
);
create index seat_holds_expiry_idx on seat_holds (expires_at);
create index seat_holds_token_idx  on seat_holds (session_token);
create index seat_holds_order_idx  on seat_holds (order_id);
-- At most ONE hold per seat (defense in depth on top of the status gate):
create unique index seat_holds_one_per_seat on seat_holds (seat_id);

-- ---------- DISCOUNT CODES (coupon codes with usage limits) ----------
create table discount_codes (
  id              uuid primary key default gen_random_uuid(),
  event_id        uuid not null references events(id) on delete cascade,
  code            text not null,                 -- "EARLYBIRD2026"
  kind            text not null check (kind in ('percent','flat')),
  value           int not null,                  -- 15 (=15%) or 2500 (=$25.00)
  max_uses        int,                           -- null = unlimited
  times_used      int not null default 0,
  active          boolean not null default true,
  unique (event_id, code)
);

-- ---------- RVP LIST (the office dropdown: who brought whom) ----------
create table rvps (
  id              uuid primary key default gen_random_uuid(),
  event_id        uuid not null references events(id) on delete cascade,
  display_name    text not null,                 -- "Mario & Franny Arrizon"
  code            text,                          -- "FFFW2" (optional)
  sort_order      int not null default 0
);
create index rvps_event_idx on rvps (event_id, sort_order);

-- ---------- ORDERS (one per purchase) ----------
create table orders (
  id                  uuid primary key default gen_random_uuid(),
  event_id            uuid not null references events(id),
  session_token       text,                       -- ties holds -> this order
  -- buyer info (everything you wanted to track):
  buyer_name          text not null,
  buyer_email         text not null,
  buyer_phone         text not null,
  rep_id              text,                       -- "Your Rep ID or N/A"
  rvp_id              uuid references rvps(id),   -- selected RVP
  -- money (always recomputed server-side; never trusted from the client):
  subtotal_cents      int not null,
  discount_cents      int not null default 0,
  total_cents         int not null,
  discount_code_id    uuid references discount_codes(id),
  -- payment (Stripe):
  stripe_session_id   text,
  stripe_payment_id   text,
  status              text not null default 'pending'
                      check (status in
                        ('pending','paid','refunded','canceled','needs_attention')),
  -- fulfillment:
  checked_in          boolean not null default false,
  checked_in_at       timestamptz,
  created_at          timestamptz not null default now(),
  paid_at             timestamptz
);
create index orders_event_idx on orders (event_id, status);
create index orders_email_idx on orders (buyer_email);
-- Stripe idempotency: the webhook finds orders by these, and uniqueness
-- means a redelivered event can't create a duplicate effect.
create unique index orders_stripe_session_idx on orders (stripe_session_id)
  where stripe_session_id is not null;
create unique index orders_stripe_payment_idx on orders (stripe_payment_id)
  where stripe_payment_id is not null;

-- Deferred FKs (seats/seat_holds were created before orders existed):
alter table seats
  add constraint seats_order_fk
  foreign key (order_id) references orders(id) on delete set null;
alter table seat_holds
  add constraint seat_holds_order_fk
  foreign key (order_id) references orders(id) on delete cascade;

-- ---------- ORDER ITEMS (line items: tickets + bundles in an order) ----------
create table order_items (
  id              uuid primary key default gen_random_uuid(),
  order_id        uuid not null references orders(id) on delete cascade,
  kind            text not null check (kind in ('ticket','bundle')),
  ticket_type_id  uuid references ticket_types(id),
  bundle_id       uuid references bundles(id),
  seat_id         uuid references seats(id),     -- set for assigned-seat tickets
  -- when a seat belongs to a bundle, point the seat line at the priced
  -- bundle line and keep its own unit_price_cents = 0 so totals stay correct:
  parent_item_id  uuid references order_items(id) on delete cascade,
  quantity        int not null default 1,
  unit_price_cents int not null,
  label           text not null                  -- "Day 2 · VIP · Row A Seat 5"
);
create index order_items_order_idx on order_items (order_id);
create index order_items_seat_idx  on order_items (seat_id);

-- ============================================================
--  LOCKDOWN FUNCTION 1: claim_seat — place a 10-minute hold safely.
--  Uses FOR UPDATE so two simultaneous clicks can't both win, AND
--  self-heals expired holds so a free-but-not-yet-swept seat is sellable.
--  Returns true if the hold was placed, false if the seat is truly taken.
-- ============================================================
create or replace function claim_seat(p_seat_id uuid, p_token text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status      text;
  v_expires_at  timestamptz;
begin
  -- Lock THIS seat row so no other transaction can touch it until we commit.
  select status into v_status
  from seats
  where id = p_seat_id
  for update;                       -- <-- prevents double-booking

  if v_status is null then
    return false;                   -- no such seat
  end if;

  if v_status = 'sold' or v_status = 'blocked' then
    return false;                   -- permanently unavailable
  end if;

  if v_status = 'held' then
    -- Is the existing hold still valid, or stale? (self-healing)
    select expires_at into v_expires_at
    from seat_holds
    where seat_id = p_seat_id;

    if v_expires_at is not null and v_expires_at > now() then
      -- A live hold exists. Allow the SAME session to keep/refresh it,
      -- otherwise it's genuinely taken by someone else.
      if not exists (
        select 1 from seat_holds
        where seat_id = p_seat_id and session_token = p_token
      ) then
        return false;
      end if;
    end if;
    -- stale (or our own) hold: clear it and re-grant below
    delete from seat_holds where seat_id = p_seat_id;
  end if;

  -- Grant a fresh 10-minute hold.
  update seats set status = 'held' where id = p_seat_id;
  insert into seat_holds (seat_id, session_token, expires_at)
  values (p_seat_id, p_token, now() + interval '10 minutes')
  on conflict (seat_id) do update
    set session_token = excluded.session_token,
        expires_at    = excluded.expires_at,
        created_at     = now();

  return true;
end;
$$;

-- ============================================================
--  HELPER: release a seat the buyer deselects (frees it immediately).
-- ============================================================
create or replace function release_seat(p_seat_id uuid, p_token text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  perform 1 from seats where id = p_seat_id for update;
  delete from seat_holds
  where seat_id = p_seat_id and session_token = p_token;
  update seats set status = 'available'
  where id = p_seat_id and status = 'held'
    and not exists (select 1 from seat_holds where seat_id = p_seat_id);
  return true;
end;
$$;

-- ============================================================
--  HELPER: attach all of a session's live holds to a freshly created order.
--  Call this right after you create the order + Stripe checkout session.
-- ============================================================
create or replace function attach_holds_to_order(p_token text, p_order_id uuid)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare v_count int;
begin
  update seat_holds
    set order_id = p_order_id,
        expires_at = greatest(expires_at, now() + interval '20 minutes')
  where session_token = p_token and expires_at > now();
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- ============================================================
--  HELPER: validate a discount code WITHOUT exposing the whole table.
--  Returns the computable discount in cents for a given subtotal, or null.
--  (Does NOT consume the code — that happens atomically in confirm_order.)
-- ============================================================
create or replace function preview_discount(
  p_event_id uuid, p_code text, p_subtotal_cents int)
returns table (discount_code_id uuid, discount_cents int)
language plpgsql
security definer
set search_path = public
as $$
declare r record;
begin
  select * into r from discount_codes
  where event_id = p_event_id and lower(code) = lower(p_code)
    and active = true
    and (max_uses is null or times_used < max_uses);
  if not found then
    return;                         -- invalid/exhausted: returns no rows
  end if;
  discount_code_id := r.id;
  if r.kind = 'percent' then
    discount_cents := (p_subtotal_cents * r.value) / 100;
  else
    discount_cents := least(r.value, p_subtotal_cents);
  end if;
  return next;
end;
$$;

-- ============================================================
--  LOCKDOWN FUNCTION 2: confirm_order — the ONLY path to "sold".
--  Called from the Stripe webhook AFTER payment succeeds.
--  - Idempotent (Stripe redelivers; a second call is a no-op).
--  - Locks every seat this order holds (FOR UPDATE) and flips to sold.
--  - If ANY seat was lost (hold expired + resold), it does NOT double-book:
--    it marks the order 'needs_attention' and returns the conflicts so the
--    caller can auto-refund / alert the operator.
--  - Enforces non-seated capacity (Day 1 GA) and consumes the coupon.
-- ============================================================
create or replace function confirm_order(
  p_stripe_session_id text, p_stripe_payment_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order     orders%rowtype;
  v_conflicts jsonb := '[]'::jsonb;
  v_seat      record;
  v_item      record;
begin
  -- Find + lock the order.
  select * into v_order from orders
  where stripe_session_id = p_stripe_session_id
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'order_not_found');
  end if;

  -- Idempotency: already finalized -> no-op success.
  if v_order.status = 'paid' then
    return jsonb_build_object('ok', true, 'order_id', v_order.id, 'idempotent', true);
  end if;

  -- 1) Seated tickets: lock + claim each held seat for this order.
  for v_seat in
    select distinct oi.seat_id as id
    from order_items oi
    where oi.order_id = v_order.id and oi.seat_id is not null
  loop
    perform 1 from seats where id = v_seat.id for update;

    if exists (
      select 1 from seat_holds h
      where h.seat_id = v_seat.id and h.order_id = v_order.id
    ) or exists (
      select 1 from seats x where x.id = v_seat.id and x.status = 'held'
    ) then
      update seats set status = 'sold', order_id = v_order.id
      where id = v_seat.id and status <> 'sold';
      delete from seat_holds where seat_id = v_seat.id;
    else
      -- Seat was lost (expired then resold). Record conflict; do NOT sell.
      v_conflicts := v_conflicts || jsonb_build_object('seat_id', v_seat.id);
    end if;
  end loop;

  if jsonb_array_length(v_conflicts) > 0 then
    update orders
      set status = 'needs_attention', stripe_payment_id = p_stripe_payment_id
      where id = v_order.id;
    return jsonb_build_object('ok', false, 'reason', 'seat_conflict',
                              'order_id', v_order.id, 'conflicts', v_conflicts);
  end if;

  -- 2) Non-seated tickets (Day 1 GA / livestream): enforce capacity.
  for v_item in
    select oi.ticket_type_id, sum(oi.quantity) as qty
    from order_items oi
    join ticket_types t on t.id = oi.ticket_type_id
    where oi.order_id = v_order.id
      and oi.seat_id is null
      and oi.ticket_type_id is not null
    group by oi.ticket_type_id
  loop
    update ticket_types
      set sold_count = sold_count + v_item.qty
      where id = v_item.ticket_type_id
        and (capacity is null or sold_count + v_item.qty <= capacity);
    if not found then
      update orders set status = 'needs_attention',
                        stripe_payment_id = p_stripe_payment_id
        where id = v_order.id;
      return jsonb_build_object('ok', false, 'reason', 'capacity_exceeded',
                                'order_id', v_order.id,
                                'ticket_type_id', v_item.ticket_type_id);
    end if;
  end loop;

  -- 3) Consume the discount code atomically (no oversell).
  if v_order.discount_code_id is not null then
    update discount_codes
      set times_used = times_used + 1
      where id = v_order.discount_code_id
        and (max_uses is null or times_used < max_uses);
    -- If it just got exhausted by a race, we still honor THIS paid order;
    -- the coupon simply can't be used again.
  end if;

  -- 4) Finalize.
  update orders
    set status = 'paid',
        stripe_payment_id = p_stripe_payment_id,
        paid_at = now()
    where id = v_order.id;

  return jsonb_build_object('ok', true, 'order_id', v_order.id);
end;
$$;

-- ============================================================
--  CLEANUP: release expired holds (hygiene; run every minute via pg_cron).
--  claim_seat() already self-heals, so this is belt-and-suspenders.
-- ============================================================
create or replace function release_expired_holds()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare v_count int;
begin
  with expired as (
    delete from seat_holds where expires_at < now() returning seat_id
  )
  update seats set status = 'available'
  where id in (select seat_id from expired)
    and status = 'held';
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- Schedule it (requires the pg_cron extension; enable it in Supabase first):
--   select cron.schedule('release-holds', '* * * * *',
--                        $$select release_expired_holds()$$);

-- ============================================================
--  ROW-LEVEL SECURITY
--  Supabase exposes every table over REST using the public anon key.
--  We lock everything down: the public site can READ the catalog and
--  CALL the functions above, but can NOT directly write seats/orders or
--  read other buyers' personal data. Server-side admin code uses the
--  service-role key, which bypasses RLS.
-- ============================================================
alter table events          enable row level security;
alter table event_days      enable row level security;
alter table seat_tiers      enable row level security;
alter table ticket_types    enable row level security;
alter table bundles         enable row level security;
alter table bundle_items    enable row level security;
alter table seats           enable row level security;
alter table seat_holds      enable row level security;
alter table discount_codes  enable row level security;
alter table rvps            enable row level security;
alter table orders          enable row level security;
alter table order_items     enable row level security;

-- Public READ for catalog tables the buyer UI needs to render the store
-- and the seat map. (No writes — those go through the functions.)
create policy pub_read_events       on events       for select using (true);
create policy pub_read_event_days   on event_days   for select using (true);
create policy pub_read_seat_tiers   on seat_tiers   for select using (true);
create policy pub_read_ticket_types on ticket_types for select using (true);
create policy pub_read_bundles      on bundles      for select using (true);
create policy pub_read_bundle_items on bundle_items for select using (true);
create policy pub_read_seats        on seats        for select using (true);
create policy pub_read_rvps         on rvps         for select using (true);

-- NO public policies for: discount_codes (codes/values stay secret — use
-- preview_discount), seat_holds, orders, order_items (personal data).
-- With RLS on and no policy, the anon/auth roles get nothing; the
-- service-role key (admin, server-side) still has full access.

-- Let the public site call the lockdown functions:
grant execute on function claim_seat(uuid, text)            to anon, authenticated;
grant execute on function release_seat(uuid, text)          to anon, authenticated;
grant execute on function attach_holds_to_order(text, uuid) to anon, authenticated;
grant execute on function preview_discount(uuid, text, int) to anon, authenticated;
-- confirm_order + release_expired_holds are called server-side ONLY
-- (webhook / cron) with the service role, so we do NOT grant them to anon.
revoke execute on function confirm_order(text, text)        from public;
revoke execute on function release_expired_holds()          from public;
