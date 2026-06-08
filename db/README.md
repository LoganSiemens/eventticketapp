# Database (Phase 1)

Postgres schema for the A.N.D. Events ticketing platform, built for Supabase.

## How to apply

In the Supabase dashboard → **SQL Editor**:

1. Run `schema.sql` (tables, lockdown functions, Row-Level Security).
2. Run `seed.sql` (the "Elevate & Shine July 2026" event, days, tiers, ticket types, bundles).
3. (Recommended) Enable the **pg_cron** extension, then schedule cleanup:
   ```sql
   select cron.schedule('release-holds', '* * * * *',
                        $$select release_expired_holds()$$);
   ```

## The no-double-booking guarantee

- **`claim_seat(seat_id, token)`** locks the seat row with `SELECT … FOR UPDATE`, so two
  simultaneous clicks can never both win. It also *self-heals* expired holds inside the
  same lock, so correctness never depends on the cron timing. Places a 10-minute hold.
- **`confirm_order(stripe_session_id, stripe_payment_id)`** is the **only** path to `sold`.
  Called from the Stripe webhook after payment clears. It is **idempotent** (Stripe
  redelivers events), re-locks every seat, and if a seat was lost it flags the order
  `needs_attention` instead of double-booking. Also enforces non-seated capacity and
  consumes the discount code atomically.
- **`release_expired_holds()`** — hygiene sweep (the cron job above).

## Security (Supabase-specific, important)

Row-Level Security is **on for every table**. The public anon key (shipped in the
browser) can only *read* catalog tables and *call* the lockdown functions — it cannot
edit seats, invent order totals, or read other buyers' personal data. Discount codes are
never exposed; validate them through `preview_discount()`. Admin/server code uses the
**service-role key**, which bypasses RLS.

## Files
- `schema.sql` — tables, functions, RLS. Idempotent-ish: drop & recreate the DB to re-run.
- `seed.sql` — first event's data. Paste the full ~58 RVP list where marked.
