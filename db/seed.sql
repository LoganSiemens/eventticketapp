-- ============================================================
--  SEED: "Elevate & Shine July 2026" — the first event.
--  Run AFTER schema.sql, in the Supabase SQL Editor.
--  Decisions locked with Logan:
--   - General Admission = $50 BOTH days.
--   - Day 1 = general entry (no seat map). Day 2 = seat map.
--   - Bundle buyers pick each seat individually on the map.
--  NOTE: the ~1,690 individual Day-2 seats are NOT seeded here — the
--  operator paints them in the visual seat-map editor (Phase 5). This file
--  seeds the event, days, tiers (colors+prices), ticket types, and bundles.
-- ============================================================

do $$
declare
  v_event   uuid;
  v_day1    uuid;
  v_day2    uuid;
  v_vip     uuid;
  v_pref    uuid;
  v_ga      uuid;
begin
  -- ---------- EVENT ----------
  insert into events (name, slug, starts_on, ends_on, status)
  values ('Elevate & Shine July 2026', 'elevate-shine-july-2026',
          '2026-07-24', '2026-07-25', 'draft')
  returning id into v_event;

  -- ---------- DAYS ----------
  insert into event_days (event_id, label, day_date, location_name, location_addr,
                          has_seat_map, sort_order)
  values (v_event, 'Day 1: Builder''s Bootcamp', '2026-07-24',
          'Arrizon HQ', '1855 Chicago Ave, Riverside CA', false, 0)
  returning id into v_day1;

  insert into event_days (event_id, label, day_date, location_name, location_addr,
                          has_seat_map, sort_order)
  values (v_event, 'Day 2: Builder''s School', '2026-07-25',
          'The Way World Outreach', '4680 Hallmark Pkwy, San Bernardino CA',
          true, 1)
  returning id into v_day2;

  -- ---------- DAY 2 SEAT TIERS (colors + prices for the editor) ----------
  insert into seat_tiers (event_day_id, tier, label, color, price_cents, sort_order)
  values
    (v_day2, 'vip',       'VIP',       '#f2c200', 15000, 0),  -- yellow $150
    (v_day2, 'preferred', 'Preferred', '#ef8a17', 10000, 1),  -- orange $100
    (v_day2, 'general',   'General',   '#3fab57',  5000, 2);  -- green  $50

  -- ---------- TICKET TYPES ----------
  insert into ticket_types (event_id, name, price_cents, seat_tier, capacity,
                            description, sort_order)
  values (v_event, 'VIP', 15000, 'vip', null,
          'Reserved seat + Dinner with the Winners + livestream', 0)
  returning id into v_vip;

  insert into ticket_types (event_id, name, price_cents, seat_tier, capacity,
                            description, sort_order)
  values (v_event, 'Preferred', 10000, 'preferred', null,
          'Reserved seat + Dinner + livestream', 1)
  returning id into v_pref;

  insert into ticket_types (event_id, name, price_cents, seat_tier, capacity,
                            description, sort_order)
  values (v_event, 'General Admission', 5000, 'general', null,
          'Includes livestream', 2)
  returning id into v_ga;

  -- ---------- BUNDLES ----------
  declare v_b1 uuid; v_b2 uuid;
  begin
    insert into bundles (event_id, name, price_cents, description, sort_order)
    values (v_event, '2 VIP + 10 Preferred Bundle', 120000,
            '2 VIP seats and 10 Preferred seats', 0)
    returning id into v_b1;
    insert into bundle_items (bundle_id, ticket_type_id, quantity) values
      (v_b1, v_vip, 2),
      (v_b1, v_pref, 10);

    insert into bundles (event_id, name, price_cents, description, sort_order)
    values (v_event, '25 Ticket General Admission Bundle', 50000,
            '25 General Admission tickets', 1)
    returning id into v_b2;
    insert into bundle_items (bundle_id, ticket_type_id, quantity) values
      (v_b2, v_ga, 25);
  end;

  -- ---------- RVP LIST (paste the full ~58 reps here) ----------
  -- Template — replace/extend with the real list. (display_name, code optional)
  insert into rvps (event_id, display_name, code, sort_order) values
    (v_event, 'Mario & Franny Arrizon', 'FFFW2', 0),
    (v_event, 'N/A — not referred', null, 999);

end $$;
