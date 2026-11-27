# KCC backend: setup and what changed

Stack: **Supabase** (login, Postgres database, private screenshot storage) + **Google Sheet** owner view + the existing **/admin** page for approvals. All free tier.

Why not Firebase: the Supabase schema Bolt generated is solid (row-level security, a database rule that physically blocks double bookings, admin approval functions). The problems were in how the frontend used it, plus a few security holes. Firebase would mean rewriting all of that, and server-side logic there (Cloud Functions) needs the pay-as-you-go Blaze plan.

---

## Setup checklist (about 30 minutes)

### 1. Supabase project
Bolt created a Supabase project when the site was built. Make sure you (or Prince) can log into it at supabase.com. If nobody can, create a new free project and run **every** file in `supabase/migrations/` in the SQL editor, oldest first.

If you already have the project, run the two new files in this order (SQL Editor > New query > paste > Run):
1. `supabase/migrations/20261127090000_kcc_backend_fixes.sql`
2. `supabase/migrations/20261127120000_kcc_wallet_pricing_schedule.sql`

Both are safe to run again if you're unsure whether they went through.

### 2. Set the advance amount (bookings are blocked until you do)
The advance was left blank, so the Submit button was always disabled. After step 6 the owner can set it on `/admin` > Prices & advance. Or in the SQL editor:
```sql
UPDATE app_settings SET value = '1000' WHERE key = 'advance_amount';  -- fixed ₹1000 per booking
UPDATE app_settings SET value = '25%'  WHERE key = 'advance_amount';  -- or 25% of the booking price
```

### 3. Fix login emails (the main reason signups fail)
Supabase's built-in email sender only delivers to members of your Supabase team, so real players never receive the confirmation email. Pick one:
- **Fastest:** Authentication > Sign In / Providers > Email > turn **off** "Confirm email". Players are signed in right after signup. The site already handles this.
- **Proper:** Authentication > Emails > SMTP Settings > add a free SMTP provider (Brevo or Resend). Needed anyway for **Forgot password** emails to reach players.

Recommended: do both (turn off confirmation now, add SMTP for password resets).

### 4. Auth redirect URLs
Authentication > URL Configuration:
- Site URL: your live domain, e.g. `https://kcc-booking.vercel.app`
- Redirect URLs: add `https://YOUR-DOMAIN/**`

### 5. Environment variables on the host (Vercel / Netlify)
From Supabase > Project Settings > API:
```
VITE_SUPABASE_URL=https://YOUR-PROJECT-REF.supabase.co
VITE_SUPABASE_ANON_KEY=your anon public key
```
Redeploy after adding them. Without these the site shows "Account setup is pending" and nothing saves. `vercel.json` and `public/_redirects` are included so links like `/admin` and `/bookings` work on refresh.

### 6. Make the owner an admin
Owner signs up on the website normally, then in the SQL editor:
```sql
INSERT INTO admin_users (user_id) SELECT id FROM auth.users WHERE email = 'owner@email.com';
```
The owner then opens `yourdomain.com/admin` to approve or reject payments and cancellations (there's also an "Admin login" link in the footer).

### 7. Google Sheet for the owner
1. Create a Google Sheet (e.g. "KCC Bookings") in the owner's Google account.
2. Extensions > Apps Script > paste `owner-sheet/Code.gs`.
3. Project Settings > Script Properties, add:
   - `SUPABASE_URL` = same as above
   - `SUPABASE_ANON_KEY` = same as above
   - `OWNER_SHEET_TOKEN` = result of `SELECT value FROM app_settings WHERE key = 'owner_sheet_token';`
4. Select `setup` in the toolbar > Run > approve permissions.

It creates 4 tabs, refreshed every 5 minutes (plus a **KCC > Sync now** menu):
**Today**, **Upcoming**, **Payments to verify**, **All bookings**. Each row has date, slot, ground, player name, phone, UPI ref, total, advance, amount to collect at the ground, and status.

The sheet never holds the master key. The token only lets it read the booking report. To revoke access, rotate the token:
```sql
UPDATE app_settings SET value = replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-','') WHERE key = 'owner_sheet_token';
```

The 5-minute sync also keeps the free Supabase project active, since free projects get paused after a stretch with no activity.

---

## Owner controls: prices, hours, closures

Everything below can be changed in two places, and the website picks it up on the next page load:
- **Easiest:** `yourdomain.com/admin`, scroll to **Owner settings** (there's a jump link under the stats).
- **Or Supabase:** Table Editor, tables listed below.

| What | /admin section | Supabase table / row |
|---|---|---|
| Prices (weekday/weekend, 2h/4h) | Prices & advance | `pricing` (one row) |
| Advance: fixed ₹ or % of price | Prices & advance | `app_settings`, key `advance_amount` (`1000` or `25%`) |
| How far ahead players can book | Prices & advance | `app_settings`, key `booking_window_days` |
| Opening and closing time per weekday, or closed every X-day | Opening hours | `opening_hours` (1 = Monday ... 7 = Sunday) |
| Close a specific date (all grounds or one, full day or a time range, with a reason) | Closures & grounds | `ground_closures` (leave `ground_id` empty = all grounds; leave times empty = full day) |
| Hide a ground completely | Closures & grounds | `grounds.is_enabled` |
| UPI ID / contact phone shown on the site | (Supabase only) | `app_settings`, keys `upi_id`, `contact_phone` |

How it shows on the website:
- **Prices:** home page rate strip, Pricing page, booking total and checkout all read from the database. The advance updates with the price automatically when it's a percentage (rounded to the nearest ₹10, never more than the price).
- **Hours:** slots are generated from that day's hours: every 2 hours from opening, plus a last slot ending at closing time. Example for 06:00–21:00, 2-hour bookings: 6–8, 8–10 ... 6–8 PM, 7–9 PM. Contact page lists the hours per day.
- **Closed days and closures:** affected slots show "Closed" (with the reason on hover); a fully closed date shows "The ground is closed on this date". The server also refuses bookings there, so it can't be bypassed.
- **Prices only apply to new bookings.** Existing bookings keep the price they were made at.

**If you close a time that already has bookings**, `/admin` shows a red **Booking clashes** box at the top with each player's name and phone. Call them, then click **Cancel & refund as coins**. That cancels the booking, frees the slot and credits everything they paid (UPI + coins) to their wallet, valid 180 days.

---

## Wallet coins

- Players earn coins when the owner approves a cancellation (or when the owner cancels for them, above). 1 coin = ₹1.
- At checkout, players with coins see **Use wallet coins** and can choose how many. Coins cover the advance first; any extra reduces what they pay at the ground.
- If coins cover the whole advance, there's no UPI step and the booking is **confirmed instantly**.
- If coins cover part of it, the player pays the rest by UPI as usual. If the owner rejects that UPI payment, the coins go back to the player's wallet automatically.
- Coins are used oldest-expiry first; expired coins can't be spent. The Wallet page shows the balance, history, expiry dates and how much of each credit is left.
- If a coin-paid booking is cancelled, the coins count as money paid, so they can be credited back.
- The admin booking list and the Google Sheet show UPI and coins separately, plus the balance to collect at the ground.

---

## The booking flow now
1. Player signs up (name, **mobile**, email, password) and logs in.
2. Picks ground, date, duration. Slots already booked or already past show as crossed out (live from the database).
3. Pays the advance by UPI QR, enters the UTR and uploads the screenshot.
4. The server checks everything, calculates the price itself and saves booking + payment together. Status: *verification pending*. The slot is now blocked for everyone.
5. Owner checks the UTR in the bank app, then clicks Approve or Reject on /admin. Approve = *confirmed*; Reject = slot freed.
6. The player sees the status in My Bookings and can request cancellation of a confirmed booking. The owner approves it on /admin and wallet coins are credited.

---

## What was broken and what changed

**Security holes (fixed in the database)**
- Players could insert a booking straight from the browser with `status = 'confirmed'` and any price (e.g. ₹1). Direct inserts are now blocked; only the `create_kcc_booking` function can create bookings, and it calculates price, advance and end time on the server.
- Cancellation requests trusted an `amount_paid` sent by the browser, so a player could inflate wallet credit. Now read from the verified payment, and admin coin awards are capped at the amount paid.
- Players could edit their own email/avatar fields directly. Now limited to name and phone.

**Bugs (fixed)**
- Advance amount blank, so the Submit button was permanently disabled.
- "Live availability" was fake: already-booked slots weren't shown, so players only found out at the last step. New `get_ground_availability` returns busy times (no player data).
- Past slots on today's date could be booked.
- The 5–7 PM (2h) and 3–7 PM (4h) slots were blocked by an old 6 PM check in the frontend even though the database allowed 7 PM.
- If the screenshot upload failed, an orphan booking held the slot forever. Booking + payment are now saved in one step after the upload succeeds.
- My Bookings always showed "KCC Ground" instead of the ground name, and the cancel button stayed visible after requesting (frontend read objects as arrays).
- Signup with email confirmation on closed the popup as if it worked, but the player wasn't logged in. Now shows "check your email".
- "Forgot password" link led nowhere. Added a set-new-password screen.
- The client-side profile upsert silently failed on every login (permission error). Removed; the database trigger already creates profiles.
- Admin page fetched bookings but never displayed them, and had no CSS at all. Added a **Ground schedule** list (upcoming/all) with player name, clickable phone, UTR and balance to collect; payment and cancellation rows now show player, ground and slot instead of raw IDs; added styling.
- Profiles now store the mobile number from signup.
- Pricing page said 7 AM–6 PM; corrected to 6 AM–7 PM.
- Unknown URLs showed a blank page; now go to Home.

**Tested:** all 7 migrations were run on Postgres 16 with Supabase auth/storage stubbed, covering: double booking blocked, self-confirm blocked, past/after-hours/duplicate-UTR/stolen-screenshot rejected, availability readable without login, cancellation and coin rules, players only see their own rows, the sheet token required, plus: live price and % advance changes, closed weekdays, time-range and full-day closures, longer hours on one day, partial and full coin payments, coins returned on rejected payment, owner cancel + refund, clash detection, and only admins can change settings. Also checked that the new migration runs cleanly on top of existing data and can be run twice. TypeScript, lint and production build pass.

---

## Not done (possible next steps)
- **Different prices per ground or per time of day** (e.g. evening premium). Prices are currently weekday/weekend x 2h/4h for all grounds.
- **Special longer hours on one date** (closures can only shorten a day; change the weekday hours for that).
- **Automatic payment confirmation** (Razorpay/Cashfree with webhook) instead of manual UTR checking.
- **WhatsApp/email alert to the owner** on each new booking (e.g. Supabase database webhook > n8n).
