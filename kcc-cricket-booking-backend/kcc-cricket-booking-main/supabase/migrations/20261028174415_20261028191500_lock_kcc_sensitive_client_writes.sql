/*
# Lock sensitive KCC client writes

1. Security changes
- Players no longer receive direct UPDATE access to booking status, totals, payment status, or payment verification fields.
- Players no longer receive direct UPDATE access to payment submissions.
- Authorized admin SECURITY DEFINER functions remain the only path for payment verification and cancellation decisions.

2. Important notes
- Player booking creation and payment submission inserts remain available through ownership policies.
- This prevents a browser from marking its own payment verified or its booking confirmed.
*/

REVOKE UPDATE ON bookings FROM authenticated;
REVOKE UPDATE ON payment_submissions FROM authenticated;
