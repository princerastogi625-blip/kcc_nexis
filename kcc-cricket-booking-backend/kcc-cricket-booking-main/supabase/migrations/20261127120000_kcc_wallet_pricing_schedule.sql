/*
# KCC: wallet spending, live pricing + advance, opening hours and closures

Owner controls (editable in Supabase Table Editor OR the Settings panel on /admin):
- `pricing` (single row): weekday_2h, weekday_4h, weekend_2h, weekend_4h. The website reads these live.
- `app_settings.advance_amount`: either a fixed rupee amount ('1000') or a percentage of the price ('25%').
- `opening_hours`: one row per weekday (1 = Monday ... 7 = Sunday) with open_time, close_time, is_closed.
  Slots on the website are generated from these hours.
- `ground_closures`: close a date (all grounds or one ground), full day or a time range, with a reason.
  Those slots show as unavailable and cannot be booked.
- `grounds.is_enabled`: hide a ground completely.
- `app_settings.booking_window_days`: how many days ahead players can book (default 90).

Wallet:
- Players can apply coins at checkout. Coins first cover the advance; any extra reduces the amount
  due at the ground. If coins cover the whole advance, no UPI payment is needed and the booking is
  confirmed immediately.
- Coins are spent earliest-expiry first. If the owner rejects the UPI payment, the coins come back.
- On cancellation, coins used count toward the amount paid (so they can be credited back).
*/

-- ---------------------------------------------------------------------------
-- 0. Helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_kcc_admin()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid());
$$;
REVOKE EXECUTE ON FUNCTION public.is_kcc_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_kcc_admin() TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.kcc_touch_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at := now(); RETURN NEW; END; $$;

-- ---------------------------------------------------------------------------
-- 1. Pricing: exactly one row, editable by admins
-- ---------------------------------------------------------------------------
DELETE FROM pricing WHERE id NOT IN (SELECT id FROM pricing ORDER BY updated_at DESC LIMIT 1);
INSERT INTO pricing DEFAULT VALUES ON CONFLICT DO NOTHING;
DELETE FROM pricing WHERE id NOT IN (SELECT id FROM pricing ORDER BY updated_at DESC LIMIT 1);
CREATE UNIQUE INDEX IF NOT EXISTS pricing_single_row ON pricing ((true));
DROP TRIGGER IF EXISTS pricing_touch ON pricing;
CREATE TRIGGER pricing_touch BEFORE UPDATE ON pricing FOR EACH ROW EXECUTE FUNCTION kcc_touch_updated_at();

GRANT UPDATE (weekday_2h, weekday_4h, weekend_2h, weekend_4h) ON pricing TO authenticated;
DROP POLICY IF EXISTS "admins_update_pricing" ON pricing;
CREATE POLICY "admins_update_pricing" ON pricing FOR UPDATE TO authenticated USING (is_kcc_admin()) WITH CHECK (is_kcc_admin());

-- ---------------------------------------------------------------------------
-- 2. Settings: advance rule + booking window, editable by admins
-- ---------------------------------------------------------------------------
INSERT INTO app_settings (key, value, is_public) VALUES ('booking_window_days', '90', true) ON CONFLICT (key) DO NOTHING;
ALTER TABLE app_settings DROP CONSTRAINT IF EXISTS app_settings_advance_format;
ALTER TABLE app_settings ADD CONSTRAINT app_settings_advance_format CHECK (key <> 'advance_amount' OR value ~ '^(\d{1,6}|\d{1,3}%)?$');
ALTER TABLE app_settings DROP CONSTRAINT IF EXISTS app_settings_window_format;
ALTER TABLE app_settings ADD CONSTRAINT app_settings_window_format CHECK (key <> 'booking_window_days' OR value ~ '^\d{1,3}$');
DROP TRIGGER IF EXISTS app_settings_touch ON app_settings;
CREATE TRIGGER app_settings_touch BEFORE UPDATE ON app_settings FOR EACH ROW EXECUTE FUNCTION kcc_touch_updated_at();

GRANT UPDATE (value) ON app_settings TO authenticated;
DROP POLICY IF EXISTS "admins_read_settings" ON app_settings;
CREATE POLICY "admins_read_settings" ON app_settings FOR SELECT TO authenticated USING (is_kcc_admin());
DROP POLICY IF EXISTS "admins_update_settings" ON app_settings;
CREATE POLICY "admins_update_settings" ON app_settings FOR UPDATE TO authenticated
  USING (is_kcc_admin() AND key IN ('advance_amount','booking_window_days','upi_id','contact_phone','payment_instructions'))
  WITH CHECK (is_kcc_admin() AND key IN ('advance_amount','booking_window_days','upi_id','contact_phone','payment_instructions'));

-- Advance for a given price. '1000' = fixed rupees (capped at price); '25%' = percent of price, rounded to nearest 10.
CREATE OR REPLACE FUNCTION public.kcc_advance_for(p_price integer)
RETURNS integer LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v_rule text; v_pct integer;
BEGIN
  SELECT btrim(value) INTO v_rule FROM app_settings WHERE key = 'advance_amount';
  IF v_rule IS NULL OR v_rule = '' THEN RETURN NULL; END IF;
  IF right(v_rule, 1) = '%' THEN
    v_pct := left(v_rule, -1)::integer;
    IF v_pct <= 0 OR v_pct > 100 THEN RETURN NULL; END IF;
    RETURN least(p_price, (round(p_price * v_pct / 100.0 / 10.0) * 10)::integer);
  END IF;
  IF v_rule::integer <= 0 THEN RETURN NULL; END IF;
  RETURN least(p_price, v_rule::integer);
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. Grounds: admins can see disabled grounds and toggle them
-- ---------------------------------------------------------------------------
GRANT UPDATE (name, description, image_url, is_enabled) ON grounds TO authenticated;
DROP POLICY IF EXISTS "admins_read_all_grounds" ON grounds;
CREATE POLICY "admins_read_all_grounds" ON grounds FOR SELECT TO authenticated USING (is_kcc_admin());
DROP POLICY IF EXISTS "admins_update_grounds" ON grounds;
CREATE POLICY "admins_update_grounds" ON grounds FOR UPDATE TO authenticated USING (is_kcc_admin()) WITH CHECK (is_kcc_admin());

-- ---------------------------------------------------------------------------
-- 4. Weekly opening hours
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS opening_hours (
  weekday smallint PRIMARY KEY CHECK (weekday BETWEEN 1 AND 7),   -- 1 = Monday ... 7 = Sunday
  day_name text NOT NULL,
  open_time time NOT NULL DEFAULT '06:00',
  close_time time NOT NULL DEFAULT '19:00',
  is_closed boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (close_time > open_time)
);
INSERT INTO opening_hours (weekday, day_name, open_time, close_time)
SELECT d, (ARRAY['Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday'])[d],
       coalesce((SELECT split_part(value,'-',1)::time FROM app_settings WHERE key = 'operating_hours' AND value ~ '^\d{2}:\d{2}-\d{2}:\d{2}$'), '06:00'),
       coalesce((SELECT split_part(value,'-',2)::time FROM app_settings WHERE key = 'operating_hours' AND value ~ '^\d{2}:\d{2}-\d{2}:\d{2}$'), '19:00')
FROM generate_series(1, 7) d
ON CONFLICT (weekday) DO NOTHING;
DROP TRIGGER IF EXISTS opening_hours_touch ON opening_hours;
CREATE TRIGGER opening_hours_touch BEFORE UPDATE ON opening_hours FOR EACH ROW EXECUTE FUNCTION kcc_touch_updated_at();

ALTER TABLE opening_hours ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON opening_hours FROM anon, authenticated;
GRANT SELECT ON opening_hours TO anon, authenticated;
GRANT UPDATE (open_time, close_time, is_closed) ON opening_hours TO authenticated;
DROP POLICY IF EXISTS "public_read_opening_hours" ON opening_hours;
CREATE POLICY "public_read_opening_hours" ON opening_hours FOR SELECT TO anon, authenticated USING (true);
DROP POLICY IF EXISTS "admins_update_opening_hours" ON opening_hours;
CREATE POLICY "admins_update_opening_hours" ON opening_hours FOR UPDATE TO authenticated USING (is_kcc_admin()) WITH CHECK (is_kcc_admin());

-- Hours now come from opening_hours (per day), so the old fixed 06:00-19:00 rule is removed.
ALTER TABLE bookings DROP CONSTRAINT IF EXISTS bookings_operating_hours;
ALTER TABLE bookings ADD CONSTRAINT bookings_operating_hours CHECK (end_time > start_time);
UPDATE app_settings SET value = 'see opening_hours table', is_public = false WHERE key = 'operating_hours';

-- ---------------------------------------------------------------------------
-- 5. Closures for specific dates (all grounds or one, full day or a time range)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ground_closures (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  closure_date date NOT NULL,
  ground_id uuid REFERENCES grounds(id) ON DELETE CASCADE,   -- empty = all grounds
  start_time time,                                           -- empty start + end = full day
  end_time time,
  reason text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((start_time IS NULL) = (end_time IS NULL)),
  CHECK (end_time IS NULL OR end_time > start_time)
);
CREATE INDEX IF NOT EXISTS ground_closures_date_idx ON ground_closures (closure_date);
ALTER TABLE ground_closures ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON ground_closures FROM anon, authenticated;
GRANT SELECT ON ground_closures TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON ground_closures TO authenticated;
DROP POLICY IF EXISTS "public_read_closures" ON ground_closures;
CREATE POLICY "public_read_closures" ON ground_closures FOR SELECT TO anon, authenticated USING (true);
DROP POLICY IF EXISTS "admins_manage_closures" ON ground_closures;
CREATE POLICY "admins_manage_closures" ON ground_closures FOR ALL TO authenticated USING (is_kcc_admin()) WITH CHECK (is_kcc_admin());

-- ---------------------------------------------------------------------------
-- 6. Wallet: remaining balance per credit, FIFO spend, refund
-- ---------------------------------------------------------------------------
ALTER TABLE wallet_transactions ADD COLUMN IF NOT EXISTS remaining integer CHECK (remaining IS NULL OR remaining >= 0);
UPDATE wallet_transactions SET remaining = amount WHERE amount > 0 AND remaining IS NULL;
ALTER TABLE bookings ADD COLUMN IF NOT EXISTS coins_used integer NOT NULL DEFAULT 0 CHECK (coins_used >= 0);

CREATE OR REPLACE FUNCTION public.kcc_wallet_credit_defaults()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.amount > 0 AND NEW.remaining IS NULL THEN NEW.remaining := NEW.amount; END IF;
  IF NEW.amount < 0 THEN NEW.remaining := NULL; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS wallet_credit_defaults ON wallet_transactions;
CREATE TRIGGER wallet_credit_defaults BEFORE INSERT ON wallet_transactions FOR EACH ROW EXECUTE FUNCTION kcc_wallet_credit_defaults();

CREATE OR REPLACE FUNCTION public.kcc_wallet_balance(p_uid uuid)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT coalesce(sum(remaining), 0)::integer FROM wallet_transactions
  WHERE user_id = p_uid AND amount > 0 AND remaining > 0
    AND (expires_at IS NULL OR expires_at >= (kcc_now_ist())::date);
$$;
REVOKE EXECUTE ON FUNCTION public.kcc_wallet_balance(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.my_wallet_balance()
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE WHEN auth.uid() IS NULL THEN 0 ELSE kcc_wallet_balance(auth.uid()) END;
$$;
REVOKE EXECUTE ON FUNCTION public.my_wallet_balance() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_wallet_balance() TO authenticated;

CREATE OR REPLACE FUNCTION public.kcc_spend_coins(p_uid uuid, p_amount integer, p_booking_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r record; v_left integer := p_amount; v_take integer; v_exp date; v_no_expiry boolean := false;
BEGIN
  IF p_amount <= 0 THEN RETURN; END IF;
  FOR r IN
    SELECT id, remaining, expires_at FROM wallet_transactions
    WHERE user_id = p_uid AND amount > 0 AND remaining > 0
      AND (expires_at IS NULL OR expires_at >= (kcc_now_ist())::date)
    ORDER BY expires_at NULLS LAST, created_at
    FOR UPDATE
  LOOP
    EXIT WHEN v_left = 0;
    v_take := least(r.remaining, v_left);
    UPDATE wallet_transactions SET remaining = remaining - v_take WHERE id = r.id;
    v_left := v_left - v_take;
    IF r.expires_at IS NULL THEN v_no_expiry := true; ELSE v_exp := greatest(v_exp, r.expires_at); END IF;
  END LOOP;
  IF v_left > 0 THEN RAISE EXCEPTION 'INSUFFICIENT_COINS'; END IF;
  INSERT INTO wallet_transactions (user_id, amount, reason, booking_id, expires_at)
  VALUES (p_uid, -p_amount, 'Used for booking', p_booking_id, CASE WHEN v_no_expiry THEN NULL ELSE v_exp END);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.kcc_spend_coins(uuid, integer, uuid) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 7. Quote + public config (what the website reads)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.kcc_price_for(p_date date, p_duration integer)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE
           WHEN extract(isodow FROM p_date) IN (6,7) AND p_duration = 2 THEN weekend_2h
           WHEN extract(isodow FROM p_date) IN (6,7) THEN weekend_4h
           WHEN p_duration = 2 THEN weekday_2h
           ELSE weekday_4h
         END
  FROM pricing LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.get_kcc_booking_config()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'pricing', (SELECT jsonb_build_object('weekday_2h', weekday_2h, 'weekday_4h', weekday_4h, 'weekend_2h', weekend_2h, 'weekend_4h', weekend_4h) FROM pricing LIMIT 1),
    'advance_rule', (SELECT value FROM app_settings WHERE key = 'advance_amount'),
    'advance', (SELECT jsonb_build_object('weekday_2h', kcc_advance_for(weekday_2h), 'weekday_4h', kcc_advance_for(weekday_4h), 'weekend_2h', kcc_advance_for(weekend_2h), 'weekend_4h', kcc_advance_for(weekend_4h)) FROM pricing LIMIT 1),
    'hours', (SELECT jsonb_agg(jsonb_build_object('weekday', weekday, 'day_name', day_name, 'open_time', to_char(open_time, 'HH24:MI'), 'close_time', to_char(close_time, 'HH24:MI'), 'is_closed', is_closed) ORDER BY weekday) FROM opening_hours),
    'booking_window_days', (SELECT CASE WHEN value ~ '^\d+$' THEN value::integer ELSE 90 END FROM app_settings WHERE key = 'booking_window_days'),
    'upi_id', (SELECT value FROM app_settings WHERE key = 'upi_id'),
    'contact_phone', (SELECT value FROM app_settings WHERE key = 'contact_phone')
  );
$$;
REVOKE EXECUTE ON FUNCTION public.get_kcc_booking_config() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_kcc_booking_config() TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 8. Availability: booked + closed ranges for a ground on a date
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.get_ground_availability(uuid, date);
CREATE FUNCTION public.get_ground_availability(p_ground_id uuid, p_date date)
RETURNS TABLE (start_time time, end_time time, kind text, reason text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT b.start_time, b.end_time, 'booked'::text, ''::text
  FROM bookings b
  WHERE b.ground_id = p_ground_id AND b.booking_date = p_date
    AND b.status IN ('hold','payment_pending','verification_pending','confirmed')
  UNION ALL
  SELECT coalesce(c.start_time, time '00:00'), coalesce(c.end_time, time '23:59:59'), 'closed', c.reason
  FROM ground_closures c
  WHERE c.closure_date = p_date AND (c.ground_id IS NULL OR c.ground_id = p_ground_id)
  ORDER BY 1;
$$;
REVOKE EXECUTE ON FUNCTION public.get_ground_availability(uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_ground_availability(uuid, date) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 9. Booking with optional coins (replaces the earlier version)
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.create_kcc_booking(uuid, uuid, date, time, integer, text, text);
DROP FUNCTION IF EXISTS public.create_kcc_booking(uuid, uuid, date, time, integer, integer, text, text);
CREATE FUNCTION public.create_kcc_booking(
  p_booking_id uuid,
  p_ground_id uuid,
  p_date date,
  p_start time,
  p_duration integer,
  p_use_coins integer DEFAULT 0,
  p_reference text DEFAULT NULL,
  p_screenshot_path text DEFAULT NULL
)
RETURNS TABLE (booking_id uuid, booking_status text, total_price integer, advance_amount integer, coins_used integer, pay_now integer, balance_at_ground integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_hours opening_hours%ROWTYPE;
  v_start_ts timestamp;
  v_end_ts timestamp;
  v_window integer;
  v_price integer;
  v_advance integer;
  v_coins integer := greatest(coalesce(p_use_coins, 0), 0);
  v_pay_now integer;
  v_status text;
  v_reference text := btrim(coalesce(p_reference, ''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  IF p_booking_id IS NULL OR p_ground_id IS NULL OR p_date IS NULL OR p_start IS NULL THEN RAISE EXCEPTION 'MISSING_FIELDS'; END IF;
  IF p_duration NOT IN (2, 4) THEN RAISE EXCEPTION 'INVALID_DURATION'; END IF;
  IF NOT EXISTS (SELECT 1 FROM grounds WHERE id = p_ground_id AND is_enabled) THEN RAISE EXCEPTION 'INVALID_GROUND'; END IF;

  -- Opening hours for that weekday
  SELECT * INTO v_hours FROM opening_hours WHERE weekday = extract(isodow FROM p_date);
  IF NOT FOUND OR v_hours.is_closed THEN RAISE EXCEPTION 'GROUND_CLOSED'; END IF;
  v_start_ts := p_date + p_start;
  v_end_ts := v_start_ts + make_interval(hours => p_duration);
  IF p_start < v_hours.open_time OR v_end_ts > p_date + v_hours.close_time THEN RAISE EXCEPTION 'OUTSIDE_HOURS'; END IF;

  -- Date closures
  IF EXISTS (
    SELECT 1 FROM ground_closures c
    WHERE c.closure_date = p_date AND (c.ground_id IS NULL OR c.ground_id = p_ground_id)
      AND (c.start_time IS NULL OR (p_start < c.end_time AND c.start_time < (v_end_ts)::time))
  ) THEN RAISE EXCEPTION 'GROUND_CLOSED'; END IF;

  IF v_start_ts <= kcc_now_ist() THEN RAISE EXCEPTION 'SLOT_IN_PAST'; END IF;
  SELECT CASE WHEN value ~ '^\d+$' THEN value::integer ELSE 90 END INTO v_window FROM app_settings WHERE key = 'booking_window_days';
  IF p_date > (kcc_now_ist())::date + coalesce(v_window, 90) THEN RAISE EXCEPTION 'TOO_FAR_AHEAD'; END IF;

  -- Price + advance (live from pricing / app_settings)
  v_price := kcc_price_for(p_date, p_duration);
  IF v_price IS NULL THEN RAISE EXCEPTION 'PRICING_NOT_CONFIGURED'; END IF;
  v_advance := kcc_advance_for(v_price);
  IF v_advance IS NULL THEN RAISE EXCEPTION 'ADVANCE_NOT_CONFIGURED'; END IF;

  -- Coins: cover the advance first, extra reduces the balance due at the ground
  IF v_coins > 0 THEN
    IF v_coins > v_price THEN RAISE EXCEPTION 'TOO_MANY_COINS'; END IF;
    IF v_coins > kcc_wallet_balance(v_uid) THEN RAISE EXCEPTION 'INSUFFICIENT_COINS'; END IF;
  END IF;
  v_pay_now := greatest(v_advance - v_coins, 0);

  IF v_pay_now > 0 THEN
    IF length(v_reference) < 6 OR length(v_reference) > 64 THEN RAISE EXCEPTION 'INVALID_REFERENCE'; END IF;
    IF EXISTS (SELECT 1 FROM payment_submissions WHERE lower(transaction_reference) = lower(v_reference) AND status <> 'rejected') THEN RAISE EXCEPTION 'DUPLICATE_REFERENCE'; END IF;
    IF p_screenshot_path IS NULL OR p_screenshot_path NOT LIKE v_uid::text || '/' || p_booking_id::text || '/%' THEN RAISE EXCEPTION 'INVALID_SCREENSHOT'; END IF;
    IF NOT EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'payment-screenshots' AND name = p_screenshot_path) THEN RAISE EXCEPTION 'SCREENSHOT_NOT_UPLOADED'; END IF;
    v_status := 'verification_pending';
  ELSE
    v_status := 'confirmed';   -- fully covered by wallet coins, nothing to verify
  END IF;

  -- Overlaps are blocked by the bookings_no_overlap exclusion constraint (SQLSTATE 23P01).
  INSERT INTO bookings (id, user_id, ground_id, booking_date, start_time, end_time, duration_hours, total_price, advance_amount, coins_used, status, payment_status)
  VALUES (p_booking_id, v_uid, p_ground_id, p_date, p_start, (v_end_ts)::time, p_duration, v_price, v_advance, v_coins, v_status,
          CASE WHEN v_pay_now > 0 THEN 'pending' ELSE 'verified' END);

  IF v_coins > 0 THEN PERFORM kcc_spend_coins(v_uid, v_coins, p_booking_id); END IF;

  IF v_pay_now > 0 THEN
    INSERT INTO payment_submissions (booking_id, user_id, transaction_reference, screenshot_path, submitted_amount, status)
    VALUES (p_booking_id, v_uid, v_reference, p_screenshot_path, v_pay_now, 'pending');
  END IF;

  RETURN QUERY SELECT p_booking_id, v_status, v_price, v_advance, v_coins, v_pay_now, v_price - v_coins - v_pay_now;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.create_kcc_booking(uuid, uuid, date, time, integer, integer, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_kcc_booking(uuid, uuid, date, time, integer, integer, text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 10. Payment review: rejected payment returns the coins
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.verify_kcc_payment(p_payment_id uuid, p_status text, p_note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_booking bookings%ROWTYPE; v_booking_id uuid; v_exp date;
BEGIN
  IF NOT is_kcc_admin() THEN RAISE EXCEPTION 'Not authorized'; END IF;
  IF p_status NOT IN ('verified','rejected') THEN RAISE EXCEPTION 'Invalid payment status'; END IF;
  SELECT booking_id INTO v_booking_id FROM payment_submissions WHERE id = p_payment_id FOR UPDATE;
  IF v_booking_id IS NULL THEN RAISE EXCEPTION 'Payment not found'; END IF;
  UPDATE payment_submissions SET status = p_status, verification_note = p_note, verified_at = now() WHERE id = p_payment_id AND status = 'pending';
  IF NOT FOUND THEN RAISE EXCEPTION 'Payment already reviewed'; END IF;
  UPDATE bookings SET payment_status = p_status, status = CASE WHEN p_status = 'verified' THEN 'confirmed' ELSE 'rejected' END WHERE id = v_booking_id RETURNING * INTO v_booking;
  IF p_status = 'rejected' AND v_booking.coins_used > 0 THEN
    SELECT expires_at INTO v_exp FROM wallet_transactions WHERE booking_id = v_booking_id AND reason = 'Used for booking';
    INSERT INTO wallet_transactions (user_id, amount, reason, booking_id, expires_at)
    VALUES (v_booking.user_id, v_booking.coins_used, 'Coins returned (payment rejected)', v_booking_id, greatest(v_exp, (kcc_now_ist())::date + 30))
    ON CONFLICT (booking_id, reason) DO NOTHING;
  END IF;
  INSERT INTO audit_logs (admin_user_id, action, entity_type, entity_id, details) VALUES (auth.uid(), 'payment_' || p_status, 'payment_submission', p_payment_id, jsonb_build_object('booking_id', v_booking_id, 'note', p_note));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.verify_kcc_payment(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_kcc_payment(uuid, text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 11. Cancellation: coins used count as paid
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.request_kcc_cancellation(p_booking_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid uuid := auth.uid(); v_booking bookings%ROWTYPE; v_paid integer; v_id uuid;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  SELECT * INTO v_booking FROM bookings WHERE id = p_booking_id FOR UPDATE;
  IF NOT FOUND OR v_booking.user_id <> v_uid THEN RAISE EXCEPTION 'BOOKING_NOT_FOUND'; END IF;
  IF v_booking.status <> 'confirmed' THEN RAISE EXCEPTION 'NOT_CANCELLABLE'; END IF;
  IF v_booking.booking_date + v_booking.start_time <= kcc_now_ist() THEN RAISE EXCEPTION 'BOOKING_STARTED'; END IF;
  SELECT coalesce(sum(submitted_amount), 0) INTO v_paid FROM payment_submissions WHERE booking_id = p_booking_id AND status = 'verified';
  INSERT INTO cancellation_requests (booking_id, user_id, amount_paid)
  VALUES (p_booking_id, v_uid, v_paid + v_booking.coins_used)
  ON CONFLICT (booking_id) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN RAISE EXCEPTION 'ALREADY_REQUESTED'; END IF;
  RETURN v_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.request_kcc_cancellation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_kcc_cancellation(uuid) TO authenticated;

-- ---------------------------------------------------------------------------
-- 12. Report view (adds coins) + sheet feed, and closure conflicts for the owner
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.owner_sheet_feed(text);
DROP VIEW IF EXISTS public.admin_schedule_conflicts;
DROP VIEW IF EXISTS public.admin_booking_report;
CREATE VIEW public.admin_booking_report WITH (security_invoker = on) AS
SELECT
  b.id AS booking_id,
  upper(left(b.id::text, 8)) AS booking_ref,
  b.booking_date,
  trim(to_char(b.booking_date, 'Dy')) AS weekday,
  to_char(b.start_time, 'HH24:MI') AS start_time,
  to_char(b.end_time, 'HH24:MI') AS end_time,
  b.duration_hours,
  g.name AS ground,
  p.full_name AS player_name,
  p.player_id,
  p.email AS player_email,
  p.phone AS player_phone,
  b.total_price,
  b.advance_amount,
  b.coins_used,
  coalesce(ps.submitted_amount, 0) AS upi_amount,
  (b.total_price - b.coins_used - coalesce(ps.submitted_amount, 0)) AS balance_due_at_ground,
  b.status AS booking_status,
  b.payment_status,
  ps.id AS payment_id,
  ps.transaction_reference,
  ps.screenshot_path,
  cr.id AS cancellation_id,
  cr.status AS cancellation_status,
  cr.eligible_coins,
  b.user_id,
  b.created_at
FROM bookings b
JOIN grounds g ON g.id = b.ground_id
LEFT JOIN profiles p ON p.id = b.user_id
LEFT JOIN payment_submissions ps ON ps.booking_id = b.id
LEFT JOIN cancellation_requests cr ON cr.booking_id = b.id;
REVOKE ALL ON public.admin_booking_report FROM PUBLIC, anon;
GRANT SELECT ON public.admin_booking_report TO authenticated;

CREATE FUNCTION public.owner_sheet_feed(p_token text)
RETURNS SETOF public.admin_booking_report
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v_token text;
BEGIN
  SELECT value INTO v_token FROM app_settings WHERE key = 'owner_sheet_token' AND is_public = false;
  IF v_token IS NULL OR length(v_token) < 32 OR p_token IS DISTINCT FROM v_token THEN RAISE EXCEPTION 'INVALID_TOKEN'; END IF;
  RETURN QUERY SELECT * FROM admin_booking_report WHERE booking_date >= (kcc_now_ist())::date - 60 ORDER BY booking_date DESC, start_time DESC;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.owner_sheet_feed(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.owner_sheet_feed(text) TO anon, authenticated;

-- Live bookings that clash with a closure or the weekly hours (owner should call these players)
CREATE OR REPLACE VIEW public.admin_schedule_conflicts WITH (security_invoker = on) AS
SELECT r.booking_id, r.booking_ref, r.booking_date, r.start_time, r.end_time, r.ground, r.player_name, r.player_phone, r.booking_status,
       coalesce(c.reason, CASE WHEN h.is_closed THEN h.day_name || ' marked closed' ELSE 'Outside ' || h.day_name || ' opening hours' END) AS conflict
FROM admin_booking_report r
JOIN bookings b ON b.id = r.booking_id
JOIN opening_hours h ON h.weekday = extract(isodow FROM r.booking_date)
LEFT JOIN LATERAL (
  SELECT CASE WHEN c.reason <> '' THEN 'Closure: ' || c.reason ELSE 'Closure' END AS reason
  FROM ground_closures c
  WHERE c.closure_date = r.booking_date AND (c.ground_id IS NULL OR c.ground_id = b.ground_id)
    AND (c.start_time IS NULL OR (b.start_time < c.end_time AND c.start_time < b.end_time))
  LIMIT 1
) c ON true
WHERE r.booking_status IN ('verification_pending','confirmed','payment_pending','hold')
  AND r.booking_date >= (kcc_now_ist())::date
  AND (c.reason IS NOT NULL OR h.is_closed OR b.start_time < h.open_time OR b.end_time > h.close_time);
REVOKE ALL ON public.admin_schedule_conflicts FROM PUBLIC, anon;
GRANT SELECT ON public.admin_schedule_conflicts TO authenticated;

-- ---------------------------------------------------------------------------
-- 13. Owner cancels a booking (e.g. ground closed for rain) and refunds everything paid as coins
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_cancel_kcc_booking(p_booking_id uuid, p_note text DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_booking bookings%ROWTYPE; v_upi integer; v_refund integer;
BEGIN
  IF NOT is_kcc_admin() THEN RAISE EXCEPTION 'Not authorized'; END IF;
  SELECT * INTO v_booking FROM bookings WHERE id = p_booking_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BOOKING_NOT_FOUND'; END IF;
  IF v_booking.status NOT IN ('confirmed','verification_pending','payment_pending','hold') THEN RAISE EXCEPTION 'NOT_CANCELLABLE'; END IF;
  SELECT coalesce(sum(submitted_amount), 0) INTO v_upi FROM payment_submissions WHERE booking_id = p_booking_id AND status <> 'rejected';
  v_refund := v_upi + v_booking.coins_used;
  UPDATE payment_submissions SET status = 'verified', verified_at = coalesce(verified_at, now()), verification_note = coalesce(p_note, 'Cancelled by KCC') WHERE booking_id = p_booking_id AND status = 'pending';
  UPDATE bookings SET status = CASE WHEN v_refund > 0 THEN 'refunded_to_wallet' ELSE 'cancelled' END WHERE id = p_booking_id;
  IF v_refund > 0 THEN
    INSERT INTO wallet_transactions (user_id, amount, reason, booking_id, expires_at)
    VALUES (v_booking.user_id, v_refund, 'Booking cancelled by KCC', p_booking_id, (kcc_now_ist())::date + 180)
    ON CONFLICT (booking_id, reason) DO NOTHING;
  END IF;
  INSERT INTO audit_logs (admin_user_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'booking_cancelled_by_admin', 'booking', p_booking_id, jsonb_build_object('refund_coins', v_refund, 'note', p_note));
  RETURN v_refund;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.admin_cancel_kcc_booking(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_cancel_kcc_booking(uuid, text) TO authenticated;
