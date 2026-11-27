/*
# Update KCC operating hours

1. Modified table
- `bookings`: approved booking intervals now begin at 06:00 and end no later than 19:00.

2. Important notes
- The change preserves the existing overlap exclusion constraint and stored bookings.
- New booking requests outside 06:00–19:00 remain rejected by the database.
*/

ALTER TABLE bookings DROP CONSTRAINT IF EXISTS bookings_operating_hours;
ALTER TABLE bookings ADD CONSTRAINT bookings_operating_hours CHECK (start_time >= time '06:00' AND end_time <= time '19:00' AND end_time > start_time);
INSERT INTO app_settings (key, value, is_public) VALUES ('operating_hours', '06:00-19:00', true) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now();
