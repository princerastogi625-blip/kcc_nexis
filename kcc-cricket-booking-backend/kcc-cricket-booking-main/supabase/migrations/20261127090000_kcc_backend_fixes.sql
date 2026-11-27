/*
# KCC backend fixes (Nov 2026)

Problems fixed
1. Players could INSERT bookings directly with any status/price (e.g. status 'confirmed', total_price 1).
   Direct inserts are now revoked. Bookings are created only through `create_kcc_booking`, which
   computes price, advance and end time on the server and writes booking + payment in one transaction.
2. A failed screenshot upload or payment insert left an orphan booking holding the slot forever.
   Fixed by the single transaction above (screenshot is uploaded first, then the RPC runs).
3. "Live availability" was fake: players can't read other players' bookings under RLS, so taken slots
   were never shown. New `get_ground_availability` returns only busy time ranges (no player data).
4. Past slots (earlier today) could be booked. Server now rejects them (Asia/Kolkata time).
5. Cancellation requests trusted a client-sent `amount_paid`, so a player could inflate wallet credit.
   Now created only through `request_kcc_cancellation`, which reads the verified payment amount.
   Admin coin awards are capped at the amount paid.
6. Profiles now store the phone number entered at signup so the owner can call players.
7. New `admin_booking_report` view (one row per booking with ground, player, phone, payment) for the
   admin dashboard, and `owner_sheet_feed(token)` so a Google Sheet can mirror bookings without
   holding the service_role key.
*/

-- ---------------------------------------------------------------------------
-- 0. Helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.kcc_now_ist()
RETURNS timestamp LANGUAGE sql STABLE AS $$ SELECT (now() AT TIME ZONE 'Asia/Kolkata') $$;

-- ---------------------------------------------------------------------------
-- 1. Lock direct writes; everything goes through RPCs below
-- ---------------------------------------------------------------------------
REVOKE INSERT ON bookings FROM authenticated;
REVOKE INSERT ON payment_submissions FROM authenticated;
REVOKE INSERT ON cancellation_requests FROM authenticated;
-- Profiles are created by the auth trigger; players may only edit their own name/phone.
REVOKE INSERT ON profiles FROM authenticated;
REVOKE UPDATE ON profiles FROM authenticated;
GRANT UPDATE (full_name, phone) ON profiles TO authenticated;

-- ---------------------------------------------------------------------------
-- 2. Public availability (busy ranges only, no player data)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_ground_availability(p_ground_id uuid, p_date date)
RETURNS TABLE (start_time time, end_time time)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT b.start_time, b.end_time
  FROM bookings b
  WHERE b.ground_id = p_ground_id
    AND b.booking_date = p_date
    AND b.status IN ('hold','payment_pending','verification_pending','confirmed')
  ORDER BY b.start_time;
$$;
REVOKE EXECUTE ON FUNCTION public.get_ground_availability(uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_ground_availability(uuid, date) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. Atomic booking + payment submission
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_kcc_booking(
  p_booking_id uuid,
  p_ground_id uuid,
  p_date date,
  p_start time,
  p_duration integer,
  p_reference text,
  p_screenshot_path text
)
RETURNS TABLE (booking_id uuid, total_price integer, advance_amount integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_hours text;
  v_open time := time '06:00';
  v_close time := time '19:00';
  v_start_ts timestamp;
  v_end_ts timestamp;
  v_weekend boolean;
  v_price integer;
  v_advance integer;
  v_reference text := btrim(coalesce(p_reference, ''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  IF p_booking_id IS NULL OR p_ground_id IS NULL OR p_date IS NULL OR p_start IS NULL THEN RAISE EXCEPTION 'MISSING_FIELDS'; END IF;
  IF p_duration NOT IN (2, 4) THEN RAISE EXCEPTION 'INVALID_DURATION'; END IF;
  IF NOT EXISTS (SELECT 1 FROM grounds WHERE id = p_ground_id AND is_enabled) THEN RAISE EXCEPTION 'INVALID_GROUND'; END IF;

  SELECT value INTO v_hours FROM app_settings WHERE key = 'operating_hours';
  IF v_hours ~ '^\d{2}:\d{2}-\d{2}:\d{2}$' THEN
    v_open := split_part(v_hours, '-', 1)::time;
    v_close := split_part(v_hours, '-', 2)::time;
  END IF;

  v_start_ts := p_date + p_start;
  v_end_ts := v_start_ts + make_interval(hours => p_duration);
  IF p_start < v_open OR v_end_ts > p_date + v_close THEN RAISE EXCEPTION 'OUTSIDE_HOURS'; END IF;
  IF v_start_ts <= kcc_now_ist() THEN RAISE EXCEPTION 'SLOT_IN_PAST'; END IF;
  IF p_date > (kcc_now_ist())::date + 90 THEN RAISE EXCEPTION 'TOO_FAR_AHEAD'; END IF;

  IF length(v_reference) < 6 OR length(v_reference) > 64 THEN RAISE EXCEPTION 'INVALID_REFERENCE'; END IF;
  IF EXISTS (SELECT 1 FROM payment_submissions WHERE lower(transaction_reference) = lower(v_reference) AND status <> 'rejected') THEN
    RAISE EXCEPTION 'DUPLICATE_REFERENCE';
  END IF;

  IF p_screenshot_path IS NULL OR p_screenshot_path NOT LIKE v_uid::text || '/' || p_booking_id::text || '/%' THEN
    RAISE EXCEPTION 'INVALID_SCREENSHOT';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'payment-screenshots' AND name = p_screenshot_path) THEN
    RAISE EXCEPTION 'SCREENSHOT_NOT_UPLOADED';
  END IF;

  v_weekend := extract(isodow FROM p_date) IN (6, 7);
  SELECT CASE
           WHEN v_weekend AND p_duration = 2 THEN weekend_2h
           WHEN v_weekend THEN weekend_4h
           WHEN p_duration = 2 THEN weekday_2h
           ELSE weekday_4h
         END
    INTO v_price
  FROM pricing ORDER BY updated_at DESC LIMIT 1;
  IF v_price IS NULL THEN RAISE EXCEPTION 'PRICING_NOT_CONFIGURED'; END IF;

  SELECT CASE WHEN value ~ '^\d+$' THEN value::integer END INTO v_advance FROM app_settings WHERE key = 'advance_amount';
  IF v_advance IS NULL OR v_advance <= 0 THEN RAISE EXCEPTION 'ADVANCE_NOT_CONFIGURED'; END IF;
  v_advance := least(v_advance, v_price);

  -- Overlaps are blocked by the bookings_no_overlap exclusion constraint (SQLSTATE 23P01).
  INSERT INTO bookings (id, user_id, ground_id, booking_date, start_time, end_time, duration_hours, total_price, advance_amount, status, payment_status)
  VALUES (p_booking_id, v_uid, p_ground_id, p_date, p_start, (v_end_ts)::time, p_duration, v_price, v_advance, 'verification_pending', 'pending');

  INSERT INTO payment_submissions (booking_id, user_id, transaction_reference, screenshot_path, submitted_amount, status)
  VALUES (p_booking_id, v_uid, v_reference, p_screenshot_path, v_advance, 'pending');

  RETURN QUERY SELECT p_booking_id, v_price, v_advance;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.create_kcc_booking(uuid, uuid, date, time, integer, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_kcc_booking(uuid, uuid, date, time, integer, text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. Player cancellation request (amount read from the verified payment)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.request_kcc_cancellation(p_booking_id uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_booking bookings%ROWTYPE;
  v_paid integer;
  v_id uuid;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  SELECT * INTO v_booking FROM bookings WHERE id = p_booking_id FOR UPDATE;
  IF NOT FOUND OR v_booking.user_id <> v_uid THEN RAISE EXCEPTION 'BOOKING_NOT_FOUND'; END IF;
  IF v_booking.status <> 'confirmed' THEN RAISE EXCEPTION 'NOT_CANCELLABLE'; END IF;
  IF v_booking.booking_date + v_booking.start_time <= kcc_now_ist() THEN RAISE EXCEPTION 'BOOKING_STARTED'; END IF;

  SELECT submitted_amount INTO v_paid FROM payment_submissions WHERE booking_id = p_booking_id AND status = 'verified';

  INSERT INTO cancellation_requests (booking_id, user_id, amount_paid)
  VALUES (p_booking_id, v_uid, coalesce(v_paid, 0))
  ON CONFLICT (booking_id) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN RAISE EXCEPTION 'ALREADY_REQUESTED'; END IF;
  RETURN v_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.request_kcc_cancellation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_kcc_cancellation(uuid) TO authenticated;

-- Admin review: same as before, plus coins can't exceed what the player paid.
CREATE OR REPLACE FUNCTION public.review_kcc_cancellation(p_request_id uuid, p_approve boolean, p_eligible_coins integer, p_note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_booking_id uuid; v_user_id uuid; v_status text; v_paid integer;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()) THEN RAISE EXCEPTION 'Not authorized'; END IF;
  IF p_eligible_coins < 0 THEN RAISE EXCEPTION 'Invalid compensation'; END IF;
  SELECT booking_id, user_id, status, amount_paid INTO v_booking_id, v_user_id, v_status, v_paid FROM cancellation_requests WHERE id = p_request_id FOR UPDATE;
  IF v_booking_id IS NULL THEN RAISE EXCEPTION 'Cancellation request not found'; END IF;
  IF v_status <> 'pending' THEN RAISE EXCEPTION 'Cancellation already reviewed'; END IF;
  IF p_approve AND p_eligible_coins > v_paid THEN RAISE EXCEPTION 'Compensation exceeds amount paid'; END IF;
  UPDATE cancellation_requests SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END, eligible_coins = CASE WHEN p_approve THEN p_eligible_coins ELSE 0 END, admin_note = p_note, reviewed_by = auth.uid(), reviewed_at = now() WHERE id = p_request_id;
  UPDATE bookings SET status = CASE WHEN p_approve AND p_eligible_coins > 0 THEN 'refunded_to_wallet' WHEN p_approve THEN 'cancelled' ELSE status END WHERE id = v_booking_id;
  IF p_approve AND p_eligible_coins > 0 THEN
    INSERT INTO wallet_transactions (user_id, amount, reason, booking_id, expires_at) VALUES (v_user_id, p_eligible_coins, 'Eligible cancellation credit', v_booking_id, (SELECT booking_date + interval '3 months' FROM bookings WHERE id = v_booking_id)) ON CONFLICT (booking_id, reason) DO NOTHING;
  END IF;
  INSERT INTO audit_logs (admin_user_id, action, entity_type, entity_id, details) VALUES (auth.uid(), CASE WHEN p_approve THEN 'cancellation_approved' ELSE 'cancellation_rejected' END, 'cancellation_request', p_request_id, jsonb_build_object('coins', p_eligible_coins, 'note', p_note));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.review_kcc_cancellation(uuid, boolean, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_kcc_cancellation(uuid, boolean, integer, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. Phone number from signup metadata into profiles
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_new_auth_profile()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, email, avatar_url, phone)
  VALUES (
    NEW.id,
    COALESCE(NULLIF(NEW.raw_user_meta_data->>'full_name', ''), NULLIF(NEW.raw_user_meta_data->>'name', ''), ''),
    NEW.email,
    NULLIF(COALESCE(NEW.raw_user_meta_data->>'avatar_url', NEW.raw_user_meta_data->>'picture'), ''),
    NULLIF(NEW.raw_user_meta_data->>'phone', '')
  )
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE WHEN EXCLUDED.full_name <> '' THEN EXCLUDED.full_name ELSE profiles.full_name END,
    email = COALESCE(EXCLUDED.email, profiles.email),
    avatar_url = COALESCE(EXCLUDED.avatar_url, profiles.avatar_url),
    phone = COALESCE(EXCLUDED.phone, profiles.phone),
    updated_at = now();
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.handle_new_auth_profile() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. One-row-per-booking report (admin dashboard + Google Sheet)
-- security_invoker: admins see everything, a player querying it sees only their own rows.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.admin_booking_report WITH (security_invoker = on) AS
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
  (b.total_price - b.advance_amount) AS balance_due_at_ground,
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

-- ---------------------------------------------------------------------------
-- 7. Google Sheet feed, protected by a private token (never the service_role key)
-- Get the token in the SQL editor:  SELECT value FROM app_settings WHERE key = 'owner_sheet_token';
-- Rotate it:  UPDATE app_settings SET value = replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-','') WHERE key = 'owner_sheet_token';
-- ---------------------------------------------------------------------------
INSERT INTO app_settings (key, value, is_public)
VALUES ('owner_sheet_token', replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''), false)
ON CONFLICT (key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.owner_sheet_feed(p_token text)
RETURNS SETOF public.admin_booking_report
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v_token text;
BEGIN
  SELECT value INTO v_token FROM app_settings WHERE key = 'owner_sheet_token' AND is_public = false;
  IF v_token IS NULL OR length(v_token) < 32 OR p_token IS DISTINCT FROM v_token THEN
    RAISE EXCEPTION 'INVALID_TOKEN';
  END IF;
  RETURN QUERY
    SELECT * FROM admin_booking_report
    WHERE booking_date >= (kcc_now_ist())::date - 60
    ORDER BY booking_date DESC, start_time DESC;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.owner_sheet_feed(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.owner_sheet_feed(text) TO anon, authenticated;
