/**
 * KCC Owner Sheet: mirrors bookings from Supabase into this Google Sheet.
 *
 * Setup (one time):
 * 1. Open the Google Sheet > Extensions > Apps Script. Paste this file in as Code.gs.
 * 2. Project Settings (gear icon) > Script Properties > add:
 *      SUPABASE_URL       https://YOUR-PROJECT-REF.supabase.co
 *      SUPABASE_ANON_KEY  (Supabase > Project Settings > API > anon public key)
 *      OWNER_SHEET_TOKEN  (run in Supabase SQL editor:
 *                          SELECT value FROM app_settings WHERE key = 'owner_sheet_token';)
 * 3. Run `setup` once from the toolbar and approve the permissions.
 *    It syncs immediately and then every 5 minutes, and adds a "KCC" menu to the sheet.
 *
 * The sheet is read-only from the database's point of view. Approve or reject payments
 * on the website at /admin. Any edits made in the sheet get overwritten on the next sync.
 */

const TABS = { today: 'Today', upcoming: 'Upcoming', pending: 'Payments to verify', all: 'All bookings' };
const TZ = 'Asia/Kolkata';

const COLUMNS = [
  ['Date', r => r.booking_date],
  ['Day', r => r.weekday],
  ['Start', r => r.start_time],
  ['End', r => r.end_time],
  ['Ground', r => r.ground],
  ['Player', r => r.player_name || ''],
  ['Phone', r => r.player_phone || ''],
  ['Email', r => r.player_email || ''],
  ['Status', r => pretty_(r.booking_status)],
  ['Payment', r => pretty_(r.payment_status)],
  ['UPI ref (UTR)', r => r.transaction_reference || ''],
  ['Total ₹', r => r.total_price],
  ['Paid by UPI ₹', r => r.upi_amount || 0],
  ['Paid by coins ₹', r => r.coins_used || 0],
  ['Collect at ground ₹', r => isLive_(r) ? r.balance_due_at_ground : 0],
  ['Cancellation', r => pretty_(r.cancellation_status || '')],
  ['Booking ref', r => r.booking_ref],
  ['Player ID', r => r.player_id || ''],
  ['Booked at', r => Utilities.formatDate(new Date(r.created_at), TZ, 'dd MMM yyyy, HH:mm')],
];

function onOpen() {
  SpreadsheetApp.getUi().createMenu('KCC').addItem('Sync now', 'syncBookings').addToUi();
}

function setup() {
  ScriptApp.getProjectTriggers()
    .filter(t => t.getHandlerFunction() === 'syncBookings')
    .forEach(t => ScriptApp.deleteTrigger(t));
  ScriptApp.newTrigger('syncBookings').timeBased().everyMinutes(5).create();
  syncBookings();
}

function syncBookings() {
  const rows = fetchRows_();
  const today = Utilities.formatDate(new Date(), TZ, 'yyyy-MM-dd');
  const byTime = (a, b) => (a.booking_date + a.start_time).localeCompare(b.booking_date + b.start_time);

  writeTab_(TABS.today, rows.filter(r => r.booking_date === today && isLive_(r)).sort(byTime),
    'Today, ' + Utilities.formatDate(new Date(), TZ, 'EEE dd MMM'));
  writeTab_(TABS.upcoming, rows.filter(r => r.booking_date >= today && isLive_(r)).sort(byTime),
    'Upcoming confirmed + awaiting verification');
  writeTab_(TABS.pending, rows.filter(r => r.payment_status === 'pending' && r.booking_status === 'verification_pending').sort(byTime),
    'Verify these UPI payments in your bank app, then approve on the website /admin');
  writeTab_(TABS.all, rows.slice().sort(byTime).reverse(), 'Everything from the last 60 days and all future bookings');
}

function fetchRows_() {
  const props = PropertiesService.getScriptProperties();
  const url = (props.getProperty('SUPABASE_URL') || '').replace(/\/$/, '');
  const key = props.getProperty('SUPABASE_ANON_KEY');
  const token = props.getProperty('OWNER_SHEET_TOKEN');
  if (!url || !key || !token) throw new Error('Set SUPABASE_URL, SUPABASE_ANON_KEY and OWNER_SHEET_TOKEN in Script Properties.');

  const res = UrlFetchApp.fetch(url + '/rest/v1/rpc/owner_sheet_feed', {
    method: 'post',
    contentType: 'application/json',
    headers: { apikey: key, Authorization: 'Bearer ' + key },
    payload: JSON.stringify({ p_token: token }),
    muteHttpExceptions: true,
  });
  if (res.getResponseCode() !== 200) {
    throw new Error('Supabase returned ' + res.getResponseCode() + ': ' + res.getContentText().slice(0, 300));
  }
  return JSON.parse(res.getContentText());
}

function writeTab_(name, rows, subtitle) {
  const ss = SpreadsheetApp.getActive();
  const sheet = ss.getSheetByName(name) || ss.insertSheet(name);
  sheet.clear();

  const header = COLUMNS.map(c => c[0]);
  const stamp = 'Last synced ' + Utilities.formatDate(new Date(), TZ, 'dd MMM yyyy, HH:mm') + ' IST · ' + subtitle;
  sheet.getRange(1, 1).setValue(stamp).setFontColor('#6b7280').setFontStyle('italic');
  sheet.getRange(2, 1, 1, header.length).setValues([header])
    .setFontWeight('bold').setBackground('#13233d').setFontColor('#ffffff');
  sheet.setFrozenRows(2);

  if (rows.length) {
    const values = rows.map(r => COLUMNS.map(c => c[1](r)));
    sheet.getRange(3, 1, values.length, header.length).setValues(values);
    sheet.getRange(3, 12, values.length, 4).setNumberFormat('₹#,##0');
    const statusCol = 9;
    const colors = values.map(v => {
      const s = String(v[statusCol - 1]);
      const bg = s === 'Confirmed' ? '#e3f4e8' : s === 'Verification pending' ? '#fff3cf' : (s === 'Rejected' || s === 'Cancelled') ? '#fbe5e3' : '#ffffff';
      return header.map(() => bg);
    });
    sheet.getRange(3, 1, values.length, header.length).setBackgrounds(colors);
  } else {
    sheet.getRange(3, 1).setValue('No bookings here right now.');
  }
  sheet.autoResizeColumns(1, header.length);
}

function isLive_(r) {
  return ['confirmed', 'verification_pending', 'payment_pending', 'hold'].indexOf(r.booking_status) !== -1;
}

function pretty_(s) {
  if (!s) return '';
  const t = String(s).replace(/_/g, ' ');
  return t.charAt(0).toUpperCase() + t.slice(1);
}
