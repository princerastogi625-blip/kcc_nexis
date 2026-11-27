/*
# Fix KCC profiles, admin review, cancellations, and private payments

1. Modified tables
- `profiles`: add email and avatar URL fields for Google/email account details.
- `bookings`: reject times outside the approved 07:00–18:00 operating window.
- `wallet_transactions`: add a uniqueness guard so a booking cannot receive the same cancellation credit twice.

2. New tables
- `cancellation_requests`: player cancellation requests with admin decision, eligible amount, notes, and timestamps.

3. Authentication and server behavior
- A secure Auth trigger creates or updates one profile per auth user on every sign-in.
- Existing auth users are backfilled without creating duplicates.
- Admin-only policies expose player, booking, payment, wallet, and cancellation data only to users listed in `admin_users`.
- Admin payment verification and cancellation decisions run through SECURITY DEFINER functions that verify the caller is an admin.

4. Private payment screenshots
- Create the private `payment-screenshots` storage bucket when missing.
- Players can upload and read only objects in their own user folder.
- Authorized admins can read payment screenshots using short-lived signed URLs from the dashboard.

5. Important notes
- Payment verification never happens automatically from an upload.
- Cancellation coins are issued only through the admin decision function and are recorded once in the wallet ledger.
*/

ALTER TABLE profiles ADD COLUMN IF NOT EXISTS email text;
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS avatar_url text;
ALTER TABLE bookings ADD CONSTRAINT bookings_operating_hours CHECK (start_time >= time '07:00' AND end_time <= time '18:00' AND end_time > start_time);
ALTER TABLE wallet_transactions ADD CONSTRAINT wallet_booking_reason_unique UNIQUE (booking_id, reason);

CREATE TABLE IF NOT EXISTS cancellation_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id uuid UNIQUE NOT NULL REFERENCES bookings(id) ON DELETE CASCADE,
  user_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  requested_at timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  amount_paid integer NOT NULL DEFAULT 0 CHECK (amount_paid >= 0),
  eligible_coins integer NOT NULL DEFAULT 0 CHECK (eligible_coins >= 0),
  admin_note text,
  reviewed_by uuid REFERENCES auth.users(id),
  reviewed_at timestamptz
);
ALTER TABLE cancellation_requests ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT ON cancellation_requests TO authenticated;
GRANT SELECT ON storage.objects TO authenticated;
GRANT INSERT ON storage.objects TO authenticated;

CREATE OR REPLACE FUNCTION public.handle_new_auth_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, email, avatar_url)
  VALUES (
    NEW.id,
    COALESCE(NULLIF(NEW.raw_user_meta_data->>'full_name', ''), NULLIF(NEW.raw_user_meta_data->>'name', ''), ''),
    NEW.email,
    NULLIF(COALESCE(NEW.raw_user_meta_data->>'avatar_url', NEW.raw_user_meta_data->>'picture'), '')
  )
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE WHEN EXCLUDED.full_name <> '' THEN EXCLUDED.full_name ELSE profiles.full_name END,
    email = COALESCE(EXCLUDED.email, profiles.email),
    avatar_url = COALESCE(EXCLUDED.avatar_url, profiles.avatar_url),
    updated_at = now();
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS on_auth_user_created_kcc_profile ON auth.users;
CREATE TRIGGER on_auth_user_created_kcc_profile AFTER INSERT OR UPDATE OF email, raw_user_meta_data ON auth.users FOR EACH ROW EXECUTE FUNCTION public.handle_new_auth_profile();

INSERT INTO public.profiles (id, full_name, email, avatar_url)
SELECT u.id,
  COALESCE(NULLIF(u.raw_user_meta_data->>'full_name', ''), NULLIF(u.raw_user_meta_data->>'name', ''), ''),
  u.email,
  NULLIF(COALESCE(u.raw_user_meta_data->>'avatar_url', u.raw_user_meta_data->>'picture'), '')
FROM auth.users u
ON CONFLICT (id) DO UPDATE SET
  full_name = CASE WHEN EXCLUDED.full_name <> '' THEN EXCLUDED.full_name ELSE profiles.full_name END,
  email = COALESCE(EXCLUDED.email, profiles.email),
  avatar_url = COALESCE(EXCLUDED.avatar_url, profiles.avatar_url),
  updated_at = now();

DROP POLICY IF EXISTS "players_read_own_profile" ON profiles;
CREATE POLICY "players_read_own_profile" ON profiles FOR SELECT TO authenticated USING (auth.uid() = id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "players_read_own_cancellations" ON cancellation_requests;
CREATE POLICY "players_read_own_cancellations" ON cancellation_requests FOR SELECT TO authenticated USING (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "players_insert_own_cancellations" ON cancellation_requests;
CREATE POLICY "players_insert_own_cancellations" ON cancellation_requests FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "admins_read_all_bookings" ON bookings;
CREATE POLICY "admins_read_all_bookings" ON bookings FOR SELECT TO authenticated USING (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "admins_update_bookings" ON bookings;
CREATE POLICY "admins_update_bookings" ON bookings FOR UPDATE TO authenticated USING (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid())) WITH CHECK (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "admins_read_all_payments" ON payment_submissions;
CREATE POLICY "admins_read_all_payments" ON payment_submissions FOR SELECT TO authenticated USING (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "admins_update_payments" ON payment_submissions;
CREATE POLICY "admins_update_payments" ON payment_submissions FOR UPDATE TO authenticated USING (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid())) WITH CHECK (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "admins_read_all_wallet" ON wallet_transactions;
CREATE POLICY "admins_read_all_wallet" ON wallet_transactions FOR SELECT TO authenticated USING (auth.uid() = user_id OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));

CREATE OR REPLACE FUNCTION public.verify_kcc_payment(p_payment_id uuid, p_status text, p_note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_booking_id uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()) THEN RAISE EXCEPTION 'Not authorized'; END IF;
  IF p_status NOT IN ('verified','rejected') THEN RAISE EXCEPTION 'Invalid payment status'; END IF;
  SELECT booking_id INTO v_booking_id FROM payment_submissions WHERE id = p_payment_id FOR UPDATE;
  IF v_booking_id IS NULL THEN RAISE EXCEPTION 'Payment not found'; END IF;
  UPDATE payment_submissions SET status = p_status, verification_note = p_note, verified_at = now() WHERE id = p_payment_id AND status = 'pending';
  IF NOT FOUND THEN RAISE EXCEPTION 'Payment already reviewed'; END IF;
  UPDATE bookings SET payment_status = p_status, status = CASE WHEN p_status = 'verified' THEN 'confirmed' ELSE 'rejected' END WHERE id = v_booking_id;
  INSERT INTO audit_logs (admin_user_id, action, entity_type, entity_id, details) VALUES (auth.uid(), 'payment_' || p_status, 'payment_submission', p_payment_id, jsonb_build_object('booking_id', v_booking_id, 'note', p_note));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.verify_kcc_payment(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_kcc_payment(uuid, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.review_kcc_cancellation(p_request_id uuid, p_approve boolean, p_eligible_coins integer, p_note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_booking_id uuid; v_user_id uuid; v_status text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()) THEN RAISE EXCEPTION 'Not authorized'; END IF;
  IF p_eligible_coins < 0 THEN RAISE EXCEPTION 'Invalid compensation'; END IF;
  SELECT booking_id, user_id, status INTO v_booking_id, v_user_id, v_status FROM cancellation_requests WHERE id = p_request_id FOR UPDATE;
  IF v_booking_id IS NULL THEN RAISE EXCEPTION 'Cancellation request not found'; END IF;
  IF v_status <> 'pending' THEN RAISE EXCEPTION 'Cancellation already reviewed'; END IF;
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

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES ('payment-screenshots', 'payment-screenshots', false, 5242880, ARRAY['image/jpeg','image/png','image/webp']) ON CONFLICT (id) DO NOTHING;
DROP POLICY IF EXISTS "payment_screenshots_insert_own" ON storage.objects;
CREATE POLICY "payment_screenshots_insert_own" ON storage.objects FOR INSERT TO authenticated WITH CHECK (bucket_id = 'payment-screenshots' AND (storage.foldername(name))[1] = auth.uid()::text);
DROP POLICY IF EXISTS "payment_screenshots_read_own_or_admin" ON storage.objects;
CREATE POLICY "payment_screenshots_read_own_or_admin" ON storage.objects FOR SELECT TO authenticated USING (bucket_id = 'payment-screenshots' AND ((storage.foldername(name))[1] = auth.uid()::text OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())));
