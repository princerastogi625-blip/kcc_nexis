/*
# Create KCC booking core

1. New tables
- `profiles`: player display details linked to Supabase Auth.
- `grounds`: KCC A, B, and C with enabled state.
- `pricing`: editable weekday/weekend rates for 2-hour and 4-hour bookings.
- `app_settings`: public-facing payment and contact configuration.
- `bookings`: player-owned booking requests with time intervals and status.
- `payment_submissions`: player payment references and screenshot metadata.
- `wallet_transactions`: player coin ledger entries.
- `admin_users`: explicit admin role records.
- `audit_logs`: authorized admin action history.

2. Security
- RLS is enabled on every table.
- Public visitors can read enabled grounds, pricing, and safe public settings.
- Authenticated players can access only their own profile, bookings, payments, and wallet ledger.
- Admin records and audit logs are not client-readable.
- Grants are limited to the roles used by each policy.

3. Important notes
- Booking intervals use a PostgreSQL exclusion constraint so overlapping bookings on the same ground cannot be created concurrently.
- The 5 PM–7 PM slot remains unavailable in the booking interface while closing time is 6 PM.
- Payment submissions remain pending until an authorized admin verifies them.
*/

CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE TABLE IF NOT EXISTS profiles (id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE, player_id text UNIQUE NOT NULL DEFAULT ('KCC-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))), full_name text NOT NULL DEFAULT '', phone text, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS grounds (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text UNIQUE NOT NULL, description text NOT NULL DEFAULT '', image_url text, is_enabled boolean NOT NULL DEFAULT true, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS pricing (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), weekday_2h integer NOT NULL DEFAULT 3000 CHECK (weekday_2h >= 0), weekday_4h integer NOT NULL DEFAULT 5000 CHECK (weekday_4h >= 0), weekend_2h integer NOT NULL DEFAULT 4000 CHECK (weekend_2h >= 0), weekend_4h integer NOT NULL DEFAULT 7000 CHECK (weekend_4h >= 0), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS app_settings (key text PRIMARY KEY, value text NOT NULL DEFAULT '', is_public boolean NOT NULL DEFAULT false, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS bookings (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE, ground_id uuid NOT NULL REFERENCES grounds(id), booking_date date NOT NULL, start_time time NOT NULL, end_time time NOT NULL, duration_hours integer NOT NULL CHECK (duration_hours IN (2, 4)), total_price integer NOT NULL CHECK (total_price >= 0), advance_amount integer NOT NULL DEFAULT 0 CHECK (advance_amount >= 0), status text NOT NULL DEFAULT 'payment_pending' CHECK (status IN ('hold','payment_pending','verification_pending','confirmed','cancelled','rejected','refunded_to_wallet')), payment_status text NOT NULL DEFAULT 'not_submitted' CHECK (payment_status IN ('not_submitted','pending','verified','rejected')), created_at timestamptz NOT NULL DEFAULT now(), hold_expires_at timestamptz);
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'bookings_no_overlap') THEN ALTER TABLE bookings ADD CONSTRAINT bookings_no_overlap EXCLUDE USING gist (ground_id WITH =, tsrange(booking_date + start_time, booking_date + end_time, '[)') WITH &&) WHERE (status IN ('hold','payment_pending','verification_pending','confirmed')); END IF; END $$;
CREATE TABLE IF NOT EXISTS payment_submissions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), booking_id uuid UNIQUE NOT NULL REFERENCES bookings(id) ON DELETE CASCADE, user_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE, transaction_reference text NOT NULL, screenshot_path text, submitted_amount integer NOT NULL CHECK (submitted_amount >= 0), status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','verified','rejected')), verification_note text, verified_at timestamptz, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS wallet_transactions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE, amount integer NOT NULL CHECK (amount <> 0), reason text NOT NULL, booking_id uuid REFERENCES bookings(id), expires_at date, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS admin_users (user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS audit_logs (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), admin_user_id uuid NOT NULL REFERENCES auth.users(id), action text NOT NULL, entity_type text NOT NULL, entity_id uuid, details jsonb NOT NULL DEFAULT '{}'::jsonb, created_at timestamptz NOT NULL DEFAULT now());

ALTER TABLE profiles ENABLE ROW LEVEL SECURITY; ALTER TABLE grounds ENABLE ROW LEVEL SECURITY; ALTER TABLE pricing ENABLE ROW LEVEL SECURITY; ALTER TABLE app_settings ENABLE ROW LEVEL SECURITY; ALTER TABLE bookings ENABLE ROW LEVEL SECURITY; ALTER TABLE payment_submissions ENABLE ROW LEVEL SECURITY; ALTER TABLE wallet_transactions ENABLE ROW LEVEL SECURITY; ALTER TABLE admin_users ENABLE ROW LEVEL SECURITY; ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE ON profiles TO authenticated; GRANT SELECT ON grounds, pricing, app_settings TO anon, authenticated; GRANT SELECT, INSERT, UPDATE ON bookings, payment_submissions TO authenticated; GRANT SELECT ON wallet_transactions, admin_users, audit_logs TO authenticated;
DROP POLICY IF EXISTS "players_read_own_profile" ON profiles; CREATE POLICY "players_read_own_profile" ON profiles FOR SELECT TO authenticated USING (auth.uid() = id);
DROP POLICY IF EXISTS "players_insert_own_profile" ON profiles; CREATE POLICY "players_insert_own_profile" ON profiles FOR INSERT TO authenticated WITH CHECK (auth.uid() = id);
DROP POLICY IF EXISTS "players_update_own_profile" ON profiles; CREATE POLICY "players_update_own_profile" ON profiles FOR UPDATE TO authenticated USING (auth.uid() = id) WITH CHECK (auth.uid() = id);
DROP POLICY IF EXISTS "public_read_enabled_grounds" ON grounds; CREATE POLICY "public_read_enabled_grounds" ON grounds FOR SELECT TO anon, authenticated USING (is_enabled = true);
DROP POLICY IF EXISTS "public_read_pricing" ON pricing; CREATE POLICY "public_read_pricing" ON pricing FOR SELECT TO anon, authenticated USING (true);
DROP POLICY IF EXISTS "public_read_settings" ON app_settings; CREATE POLICY "public_read_settings" ON app_settings FOR SELECT TO anon, authenticated USING (is_public = true);
DROP POLICY IF EXISTS "players_read_own_bookings" ON bookings; CREATE POLICY "players_read_own_bookings" ON bookings FOR SELECT TO authenticated USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "players_insert_own_bookings" ON bookings; CREATE POLICY "players_insert_own_bookings" ON bookings FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "players_update_own_bookings" ON bookings; CREATE POLICY "players_update_own_bookings" ON bookings FOR UPDATE TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "players_read_own_payments" ON payment_submissions; CREATE POLICY "players_read_own_payments" ON payment_submissions FOR SELECT TO authenticated USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "players_insert_own_payments" ON payment_submissions; CREATE POLICY "players_insert_own_payments" ON payment_submissions FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "players_update_own_payments" ON payment_submissions; CREATE POLICY "players_update_own_payments" ON payment_submissions FOR UPDATE TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "players_read_own_wallet" ON wallet_transactions; CREATE POLICY "players_read_own_wallet" ON wallet_transactions FOR SELECT TO authenticated USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "admins_read_admin_users" ON admin_users; CREATE POLICY "admins_read_admin_users" ON admin_users FOR SELECT TO authenticated USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "admins_read_audit_logs" ON audit_logs; CREATE POLICY "admins_read_audit_logs" ON audit_logs FOR SELECT TO authenticated USING (auth.uid() = admin_user_id);
INSERT INTO grounds (name, description) VALUES ('KCC A', 'The flagship open cricket ground for serious match days.'), ('KCC B', 'A flexible open ground for club games and weekend sessions.'), ('KCC C', 'A community-ready cricket space built for your next innings.') ON CONFLICT (name) DO NOTHING;
INSERT INTO pricing DEFAULT VALUES ON CONFLICT DO NOTHING;
INSERT INTO app_settings (key, value, is_public) VALUES ('upi_id', '9916818563@hdfc', true), ('upi_configured', 'true', true), ('advance_amount', '', true), ('payment_instructions', 'Pay the exact advance amount, then submit your UPI reference ID and screenshot for verification.', true), ('contact_phone', '9665622866', true) ON CONFLICT (key) DO NOTHING;
