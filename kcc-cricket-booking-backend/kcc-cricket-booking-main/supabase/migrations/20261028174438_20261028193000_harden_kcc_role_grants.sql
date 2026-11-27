/*
# Harden KCC role grants

1. Security changes
- Remove anonymous access from all player, admin, booking, payment, wallet, cancellation, and audit tables.
- Keep anonymous access only to public grounds, pricing, and public settings reads.
- Narrow player profile writes to permitted profile fields and keep generated Player IDs server-controlled.
- Revoke direct RPC execution for the Auth profile trigger function.

2. Important notes
- Admin verification RPCs remain reachable only by signed-in users and perform their own admin authorization check.
- This migration changes privileges only; it does not remove or alter stored player data.
*/

REVOKE ALL ON profiles, bookings, payment_submissions, wallet_transactions, cancellation_requests, admin_users, audit_logs FROM anon;
REVOKE ALL ON grounds, pricing, app_settings FROM anon;
REVOKE ALL ON profiles, bookings, payment_submissions, wallet_transactions, cancellation_requests, admin_users, audit_logs FROM authenticated;
REVOKE ALL ON grounds, pricing, app_settings FROM authenticated;

GRANT SELECT, INSERT ON profiles TO authenticated;
GRANT UPDATE (full_name, email, avatar_url, phone) ON profiles TO authenticated;
GRANT SELECT, INSERT ON bookings TO authenticated;
GRANT SELECT, INSERT ON payment_submissions TO authenticated;
GRANT SELECT ON wallet_transactions TO authenticated;
GRANT SELECT, INSERT ON cancellation_requests TO authenticated;
GRANT SELECT ON admin_users, audit_logs TO authenticated;
GRANT SELECT ON grounds, pricing, app_settings TO anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.handle_new_auth_profile() FROM PUBLIC, anon, authenticated;
