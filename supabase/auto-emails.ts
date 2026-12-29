// Supabase Edge Function: auto-emails
// Sends the automatic club emails (and phone/computer notifications) that admins turn on in Admin -> Automatic emails:
//   * event reminders 1 week before, 1 day before, and the day of (9 AM, 2 hours before, or 1 hour before), to
//     everyone or to people who RSVP'd; for case competitions, only accepted teams (unless an admin turns that off)
//     Guests who RSVP'd without an account and asked for reminders get that event's reminders by email.
//   * "check-in is open" notifications 15 minutes before an event, and again at the start, to people who RSVP'd
//     and haven't checked in (notification only)
//   * a survey request 30 minutes after an event ends, to people who checked in and haven't answered the survey
//   * event scheduling steps (branch review, confirming with UVU, finalizing, sign-off): whoever a request is waiting on,
//     and the officer who sent it
//   * new questions and partner inquiries: the presidents and the Communications branch (see 54-question-notifications.sql)
//   * waitlists: anyone who just got a seat off an event's waitlist (see 62-rsvp-waitlist.sql)
//   * the Job openings email every Monday at 9 AM: up to 12 new job listings per person, matched to their year, career
//     interests, and big-name/Utah choice; only listings never emailed before (see 98-job-openings-email.sql)
//   * a start-of-semester reminder to update your profile, in January, May, and August (see 67-profile-reminders.sql)
//   * leaderboard seasons (see 141-season-end-dates.sql): ends a season after its last day and tells the presidents who
//     won; a last call for points a week before, and a notification the day before
//   * virtual events (see 142-virtual-events.sql): the join link to everyone who signs up, even with club emails off; a
//     reminder to send a screenshot after one another organization hosted; and a note when a screenshot isn't approved
//   * survey reminders at the times an officer picked in the survey builder, to members who haven't answered, with the
//     points they can earn (see 74-survey-reminders.sql)
//   * (not an email) applies the automatic leaderboard point rules each run (see 56-point-rules.sql)
//   * emails officers scheduled in the email builder, once their time comes (see 89-email-drafts-and-scheduling.sql)
//   * a summary email when chat messages sit unread for over an hour (see 42-chats.sql; works even when the
//     event emails are off)
//   * a confirmation to each firm that registers for a career fair, with its private link (see
//     135-fair-confirmation-email.sql; sent as soon as it registers, even when the event emails are off)
// Each member chooses email and/or notification per kind in Notification settings (members.notify). By default,
// someone who gets a kind as a notification on a device doesn't also get the email for it.
// Each person gets their own email that greets them by first name (sent 100 at a time with Resend's batch API).
// Notifications are sent from here directly with web-push (the same VAPID secrets the push function uses); anyone a
// notification doesn't reach gets the email instead.
// Supabase runs this every 10 minutes (see 39-automatic-emails.sql). Each event/kind is recorded in auto_email_log
// before sending, so it never goes out twice, and calling it extra times only sends what is already due.
// Skips members who turned off club emails (for emails), test accounts, test events, drafts, and officer meetings.
//
// Deploy: Supabase -> Edge Functions -> auto-emails -> Code -> paste this file -> Deploy.
// "Verify JWT" must be OFF for this function (the scheduler calls it without signing in).
// It uses the same secrets as invite-officer (RESEND_API_KEY, MAIL_FROM, SITE_URL); nothing new to add.
// Keep this file plain ASCII: pasting curly quotes into the editor can garble them.

import { createClient } from 'npm:@supabase/supabase-js@2';
import webpush from 'npm:web-push@3.6.7';

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
const escHtml = (s: string) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!));
const HOUR = 36e5, DAY = 864e5, STALE = 6 * HOUR;   // never send something more than 6 hours late
const TZ = 'America/Denver';

// ---------- Mountain Time ----------
const partsFmt = new Intl.DateTimeFormat('en-US', { timeZone: TZ, year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric', hourCycle: 'h23' });
function mtParts(ms: number) {
  const o: Record<string, number> = {};
  for (const p of partsFmt.formatToParts(new Date(ms))) if (p.type !== 'literal') o[p.type] = +p.value;
  return o;
}
const mtOffset = (ms: number) => { const p = mtParts(ms); return (Date.UTC(p.year, p.month - 1, p.day, p.hour % 24, p.minute) - Math.floor(ms / 60000) * 60000) / 60000; };
// A Mountain Time date ("2026-11-03") and clock time ("18:00") as a real moment (handles daylight saving).
function mtMs(date: string, time: string) {
  const [y, m, d] = date.split('-').map(Number), [h, mi] = String(time || '00:00').split(':').map(Number);
  const utc = Date.UTC(y, m - 1, d, h, mi);
  let ms = utc - mtOffset(utc) * 60000; ms = utc - mtOffset(ms) * 60000; return ms;
}
const fmtDay = (ms: number) => new Intl.DateTimeFormat('en-US', { timeZone: TZ, weekday: 'long', month: 'long', day: 'numeric' }).format(new Date(ms));
const fmtTime = (ms: number) => new Intl.DateTimeFormat('en-US', { timeZone: TZ, hour: 'numeric', minute: '2-digit' }).format(new Date(ms));
// A moment plus some hours, not counting Saturdays or Sundays (Mountain Time); the approval timers use this.
function businessAdd(start: number, hours: number) {
  let t = start, rest = hours * HOUR;
  for (let i = 0; i < 60 && rest > 0; i++) {
    const p = mtParts(t), day = Date.UTC(p.year, p.month - 1, p.day), dow = new Date(day).getUTCDay();
    const dayIso = (n: number) => new Date(day + n * DAY).toISOString().slice(0, 10);
    if (dow === 0 || dow === 6) { t = mtMs(dayIso(dow === 6 ? 2 : 1), '00:00'); continue; }
    const sat = mtMs(dayIso(6 - dow), '00:00');
    if (t + rest <= sat) return t + rest;
    rest -= sat - t; t = sat;
  }
  return t;
}
const isoDay = (ms: number) => { const p = mtParts(ms); return `${p.year}-${String(p.month).padStart(2, '0')}-${String(p.day).padStart(2, '0')}`; };

// ---------- Working days ----------
// Weekdays that aren't a university holiday: the same list the site uses when it sets due dates. Holidays on a fixed
// date move to the Friday or Monday beside them when they fall on a weekend.
const HOLIDAYS: Record<number, Set<string>> = {};
function holidaysOf(y: number) {
  if (HOLIDAYS[y]) return HOLIDAYS[y];
  const ymd = (ms: number) => new Date(ms).toISOString().slice(0, 10), dow = (ms: number) => new Date(ms).getUTCDay();
  const nth = (mo: number, d: number, n: number) => { const first = Date.UTC(y, mo, 1); return first + ((d - dow(first) + 7) % 7 + (n - 1) * 7) * DAY; };
  const last = (mo: number, d: number) => { const end = Date.UTC(y, mo + 1, 0); return end - ((dow(end) - d + 7) % 7) * DAY; };
  const fixed = (mo: number, day: number) => { const t = Date.UTC(y, mo, day), w = dow(t); return w === 6 ? t - DAY : w === 0 ? t + DAY : t; };
  const thanks = nth(10, 4, 4);
  // New Year's, MLK, Presidents, Memorial, Juneteenth, Independence, Pioneer, Labor, Thanksgiving and the Friday after, Christmas Eve, Christmas, New Year's Eve
  return HOLIDAYS[y] = new Set([fixed(0, 1), nth(0, 1, 3), nth(1, 1, 3), last(4, 1), fixed(5, 19), fixed(6, 4), fixed(6, 24), nth(8, 1, 1), thanks, thanks + DAY, fixed(11, 24), fixed(11, 25),
    Date.UTC(y, 0, 1), Date.UTC(y, 11, 24), Date.UTC(y, 11, 25), Date.UTC(y, 11, 31)].map(ymd));
}
const shiftIso = (day: string, n: number) => new Date(Date.parse(day + 'T00:00:00Z') + n * DAY).toISOString().slice(0, 10);
function isWorkDay(day: string) {
  const t = Date.parse(day + 'T00:00:00Z'), w = new Date(t).getUTCDay(), y = new Date(t).getUTCFullYear();
  return w !== 0 && w !== 6 && !holidaysOf(y).has(day) && !holidaysOf(y + 1).has(day);
}
function workDay(day: string, dir = 1) { let d = day; for (let i = 0; i < 14 && !isWorkDay(d); i++) d = shiftIso(d, dir); return d; }
// When a speaker's draft slides are due: 2 weeks before the event (on a working day), but never before the bio and headshot.
function slidesDue(evDate: string, due: string) { const two = shiftIso(evDate, -14), fwd = workDay(two, 1), fit = fwd < evDate ? fwd : workDay(two, -1); return fit < due ? due : fit; }

// What a survey reminder says for one person: the points for the questions they'd see, any bonus-point rule they can
// still make, and when the survey closes. Officers and test accounts aren't ranked, so they get no points (ranked = false).
type SurveyQ = { points?: number; years?: string[] };
function surveyReminderCopy(sv: { title: string; closes_at: string | null; questions: SurveyQ[] }, rules: { points: number; deadline: string }[], year: string, ranked: boolean, now: number) {
  const forYear = (q: SurveyQ, y: string) => !(q.years || []).length || (q.years || []).includes(y);
  const total = (y: string) => (sv.questions || []).filter((q) => forYear(q, y)).reduce((n, q) => n + (Number(q.points) || 0), 0);
  // No year on their profile: the most anyone can earn, the same as the survey page.
  const years = [...new Set((sv.questions || []).flatMap((q) => q.years || []))];
  const pts = !ranked ? 0 : year || !years.length ? total(year) : Math.max(...years.map(total));
  const closes = sv.closes_at ? Date.parse(sv.closes_at) : Infinity;
  const stamp = (ms: number) => `${fmtDay(ms)} at ${fmtTime(ms)}`;
  const plural = (n: number) => `${n} ${n === 1 ? 'point' : 'points'}`;
  const bonus = ranked ? rules.filter((r) => r.points > 0 && Date.parse(r.deadline) > now).sort((a, b) => Date.parse(a.deadline) - Date.parse(b.deadline)) : [];
  const body = `You haven't answered "${sv.title}" yet. It only takes a few minutes${pts ? `, and you can earn up to ${plural(pts)} on the leaderboard for answering` : ''}.`
    + bonus.map((r) => ` Answer by ${stamp(Math.min(Date.parse(r.deadline), closes))} for ${r.points} bonus ${r.points === 1 ? 'point' : 'points'}.`).join('')
    + (closes < Infinity ? ` It closes ${stamp(closes)}.` : '');
  const most = pts + bonus.reduce((n, r) => n + r.points, 0);
  return { body, most, subject: `Reminder: ${sv.title}${most ? ` (earn up to ${plural(most)})` : ''}` };
}

// The last call for leaderboard points, for one member: where they stand, what they can still earn, and the prizes.
type SeasonMember = { email: string; points: number; place: number; profile: number };
type SeasonWay = { text: string; points: number; exact?: boolean };
const ordinal = (n: number) => n + (n % 100 >= 11 && n % 100 <= 13 ? 'th' : (['th', 'st', 'nd', 'rd'][n % 10] || 'th'));
function seasonCopy(m: SeasonMember, top: number, leaders: number, lastDay: string, ways: SeasonWay[], prize: string) {
  const pts = (n: number) => `${n} ${n === 1 ? 'point' : 'points'}`;
  const stand = m.points <= 0 ? `You don't have any points yet this season, but there's still time to get on the board.`
    : m.place === 1 ? (leaders > 1 ? `You're tied for first place with ${pts(m.points)}!` : `You're in first place with ${pts(m.points)}!`)
    : `You're in ${ordinal(m.place)} place with ${pts(m.points)}, ${pts(top - m.points)} behind first.`;
  const ends = `The season ends ${lastDay} at 11:59 PM.`;
  const all = m.profile > 0 ? [...ways, { text: 'Confirm or update your profile in My account', points: m.profile }] : ways;
  const shown = all.map((w) => `${w.text}: ${w.exact ? '' : 'up to '}${pts(w.points)}`);
  const p = (x: string) => `<p style="margin:0 0 12px;white-space:pre-wrap">${escHtml(x)}</p>`;
  return {
    push: `${stand} ${ends}`,
    html: p(`${stand} ${ends}`) + (shown.length ? `<p style="margin:0 0 4px"><strong>Ways to earn points before it ends</strong></p><ul style="margin:0 0 12px;padding-left:20px">${shown.map((x) => `<li>${escHtml(x)}</li>`).join('')}</ul>` : '')
      + (prize ? `<p style="margin:0 0 4px"><strong>This season's prize</strong></p>` + p(prize) : ''),
    text: `${stand} ${ends}` + (shown.length ? `\n\nWAYS TO EARN POINTS BEFORE IT ENDS` + shown.map((x) => `\n- ${x}`).join('') : '') + (prize ? `\n\nTHIS SEASON'S PRIZE\n${prize}` : ''),
  };
}

// ---------- Email ----------
// Dress codes (the same ones as the site, 94-event-dress-code.sql): name, summary, and what to wear.
const DRESS: Record<string, [string, string, [string, string][]]> = {
  casual: ['Casual', 'Everyday clothes are fine.', []],
  neat_casual: ['Neat casual', 'Casual but put-together: no hoodies, sweats, or graphic tees.', [
    ['Men', 'jeans without rips or chinos, a plain T-shirt, henley, crewneck, or quarter-zip, and clean sneakers or boots'],
    ['Women', 'jeans without rips, casual pants, or a skirt, a plain T-shirt, nice top, or sweater, and clean sneakers, flats, or boots']]],
  smart_casual: ['Smart casual', 'A collared shirt or a nice top, with dark jeans or chinos.', [
    ['Men', 'dark jeans or chinos, a polo or button-down (or a sweater over a collared shirt), and loafers, boots, or leather sneakers'],
    ['Women', 'dark jeans or nice pants (or a casual dress), a blouse, nice sweater, or dressy top, and flats, boots, or leather sneakers']]],
  business_casual: ['Business casual', 'Slacks or chinos with a collared shirt or blouse; no jeans or sneakers.', [
    ['Men', 'slacks or chinos with a belt, a button-down or polo tucked in, an optional sweater or blazer (no tie needed), and loafers or dress shoes'],
    ['Women', 'slacks or a knee-length skirt or dress, a blouse, sweater, or nice top, an optional blazer or cardigan, and flats, loafers, or low heels']]],
  business_professional: ['Business professional', "A suit, or a suit-level outfit; what you'd wear to an interview.", [
    ['Men', 'a navy, charcoal, gray, or black suit, a pressed dress shirt and tie, and dress shoes with a matching belt'],
    ['Women', 'a pantsuit or skirt suit, or a conservative dress or skirt with a blazer, and closed-toe flats or modest heels'],
    ['No suit yet', 'a blazer with dress pants or a skirt is close enough.']]],
  semi_formal: ['Semi-formal', 'Dressy evening wear: a suit, a cocktail dress, or dressy separates.', [
    ['Men', 'a suit, or a blazer with dress pants, a tie if you like, and dress shoes'],
    ['Women', 'a cocktail dress or dressy jumpsuit, or dressy separates, with heels or dressy flats']]],
  outdoor: ['Outdoor / active', 'Comfortable clothes and closed-toe shoes for walking.', [
    ['Tip', 'Check the weather, and bring layers, water, and sun protection if you will be outside.']]],
};
// Networking tips for the day-before reminder of bigger events.
const PREP: Record<string, string[]> = {
  guest_speaker: [
    'Look up the speaker and their firm on LinkedIn, and come with one or two questions.',
    'Arrive a few minutes early and sit near the front.',
    'Stay after to thank the speaker: a handshake, your name, and one thing you took away.',
    'Connect on LinkedIn within a day or two, with a short note mentioning something from the talk.',
  ],
  panel: [
    'Look up the panelists and their firms on LinkedIn, and come with one or two questions.',
    'Arrive a few minutes early and sit near the front.',
    'Stay after to thank the panelists: a handshake, your name, and one thing you took away.',
    'Connect on LinkedIn within a day or two, with a short note mentioning something from the panel.',
  ],
  career_fair: [
    'Bring printed copies of your resume (10 or more) in a padfolio if you have one (a folder works too), and a pen.',
    'Check which firms are coming on the event page, and pick the ones you most want to meet.',
    'Practice a 30-second intro: your name, year, major, and what kind of role you want.',
    'Ask about internships, timelines, and how they recruit at UVU, and get each recruiter\'s name.',
    'Follow up within 24 hours with a short thank-you email or LinkedIn note.',
  ],
  excursion: [
    'Read up on the firm you are visiting: what it does, and recent news.',
    'Have two or three questions ready about the roles, the culture, and how students get hired.',
    'Be on time to the meeting spot, and put your phone away during the visit.',
    'Introduce yourself to the people you meet, and send a thank-you note afterward.',
  ],
  case_competition: [
    'Get there early, and have your slides and files ready to go.',
    'Introduce your team to the judges before or after you present.',
    'Ask the judges for feedback after the round; it is the best networking you will get.',
    'Connect with the judges on LinkedIn afterward, mentioning your team and case.',
  ],
};

const PREP_VIRTUAL: Record<string, string[]> = {
  guest_speaker: [
    'Look up the speaker and their firm on LinkedIn, and come with one or two questions.',
    'Join a few minutes early from somewhere quiet, and turn your camera on if you can.',
    'Put your questions in the chat, with your name, year, and major.',
    'Connect on LinkedIn within a day or two. Thank them, and mention one thing you took away.',
  ],
  panel: [
    'Look up the panelists and their firms on LinkedIn, and come with one or two questions.',
    'Join a few minutes early from somewhere quiet, and turn your camera on if you can.',
    'Put your questions in the chat, with your name, year, and major, and say which panelist they are for.',
    'Connect on LinkedIn within a day or two. Thank them, and mention one thing you took away.',
  ],
};

function htmlEmail(bodyHtml: string, button: { label: string; url: string }, footer: string, after = '') {
  return `<div style="font-family:Arial,Helvetica,sans-serif;width:100%;color:#14231a">
  <div style="background:#185C33;color:#ffffff;padding:14px 20px;font-weight:bold;text-align:center;border-bottom:2px solid #D2AC5F">Wolverine Finance Association</div>
  <div style="padding:20px;font-size:15px;line-height:1.55">${bodyHtml}
    <p style="margin:24px 0"><a href="${escHtml(button.url)}" style="background:#185C33;color:#ffffff;padding:12px 22px;border-radius:3px;text-decoration:none;font-weight:bold;display:inline-block">${escHtml(button.label)}</a></p>${after}</div>
  <div style="padding:0 20px 20px;font-size:12px;color:#595959">${footer}</div>
</div>`;
}

// ---------- My roadmap (copied from the My roadmap page in site/index.html, with types added; change both together) ----------
const ROAD_GROUPS: Record<string, string[]> = { bank: ['Investment banking', 'Sales & trading', 'Equity research'], buy: ['Private equity', 'Hedge funds', 'Venture capital'],
  invest: ['Asset management', 'Wealth management'], corp: ['Corporate development', 'FP&A (financial planning & analysis)', 'Investor relations', 'Treasury'] };
const ROAD_NAMES: Record<string, string> = { bank: 'Investment banking, sales & trading, and equity research', buy: 'Private equity, hedge funds, and venture capital', invest: 'Asset and wealth management', corp: 'Corporate finance' };
const ROAD_SEMS: Record<string, string> = { spring: 'Spring', summer: 'Summer', fall: 'Fall' };
const ROAD_WHO: Record<string, string[]> = { Freshman: ['freshmen', 'students who just finished freshman year'], Sophomore: ['sophomores', 'students who just finished sophomore year'], Junior: ['juniors', 'students who just finished junior year'],
  Senior: ['seniors', 'students who just graduated'], 'Graduate student': ['graduate students', 'graduate students'] };
const RD_JOBS = '<a href="#jobs">job board</a>', RD_PROG = '<a href="#programs">Early programs</a>';
const RD_VC: any = ['For venture capital, look for part-time work at a startup. Firms hire people who\u2019ve seen one from the inside.', 'Venture capital'];
const RD_SOON = 'Internships for the summer after your junior year';
// A step that depends on what the student has lined up. k = which thing: 's' an internship this (coming) summer, 'n' one
// for the summer after junior year (sophomores), 'j' a full-time job. RN: for people still looking. RY / RX: the two halves
// of an "If you have\u2026 / If you don't\u2026" pair. RO: for seniors holding an offer they haven't accepted. See roadStep.
const RN = (k: string, t: string, only?: string): any => ({ k, w: 'no', t, only }), RY = (k: string, lead: string, t: string): any => ({ k, w: 'yes', lead, t }), RX = (k: string, lead: string, t: string): any => ({ k, w: 'no', lead, t }), RO = (lead: string, t: string): any => ({ k: 'j', w: 'offer', lead, t });
// ROAD[semester][year][group] = what to do. A two-part entry only shows for people interested in that path.
// In summer, the year is the one the student just finished. Graduate students get the senior list plus one line.
const ROAD: any = {
  fall: {
    Freshman: {
      bank: ['There\u2019s nothing to apply for yet. Come to events and learn what each area of finance does.', 'Start coffee chats with officers and upperclassmen who\u2019ve recruited for these roles.', 'Protect your GPA and get a first r\u00e9sum\u00e9 made. Early programs screen on both.', `Check ${RD_PROG}. A few that take freshmen close in the fall or take applications all year.`],
      buy: ['Most people get here through banking first, so follow the banking steps: events, coffee chats with upperclassmen, GPA, and a r\u00e9sum\u00e9.', `Check ${RD_PROG} for the ones that take freshmen.`, RD_VC],
      invest: ['Come to events and start coffee chats with officers and upperclassmen.', 'Start following the markets, and pick one investment you can explain.', 'Protect your GPA and get a first r\u00e9sum\u00e9 made.'],
      corp: ['Come to events and start coffee chats with officers and upperclassmen.', 'Start learning Excel. It\u2019s the skill every corporate finance interview checks.', 'Protect your GPA and get a first r\u00e9sum\u00e9 made.'] },
    Sophomore: {
      bank: [RN('n', `Apply now. ${RD_SOON} start posting this fall, and they fill early. They\u2019re on the ${RD_JOBS}.`), 'Have a coffee chat every week or two, and practice technical questions weekly.', `Apply to the sophomore programs on ${RD_PROG}. Most have fall deadlines.`, RN('s', 'Line up something for this coming summer too.')],
      buy: [RN('n', `Apply for banking internships now, since that\u2019s the usual way in. ${RD_SOON} start posting this fall.`), `Apply to the sophomore programs on ${RD_PROG}. Most have fall deadlines.`, RN('s', 'Ask local private equity firms, venture funds, and search funds about this coming summer.'), RD_VC],
      invest: [`Apply to the sophomore programs on ${RD_PROG}.`, RN('s', `Apply for this coming summer at wealth and asset managers as roles post on the ${RD_JOBS}.`), 'Keep up coffee chats, and be ready to talk about one investment you like.'],
      corp: [RN('s', `Apply for this coming summer. Companies post summer internships from fall through spring, and they\u2019re on the ${RD_JOBS}.`), 'Have coffee chats with people who work in corporate finance.', 'Keep building Excel, and get your r\u00e9sum\u00e9 reviewed.'] },
    Junior: {
      bank: [RY('s', 'If you have an offer for next summer, ', 'keep your grades up and sharpen accounting, Excel, and modeling.'), RX('s', 'If you don\u2019t, ', `most seats were filled last spring. Apply to boutiques, regional banks, valuation groups, and any openings on the ${RD_JOBS} now.`), 'Keep networking. Full-time recruiting next fall leans on it.'],
      buy: [RY('s', 'If you have an offer for next summer, ', 'keep your grades up and sharpen accounting, Excel, and modeling.'), RX('s', 'If you don\u2019t, ', 'apply to boutiques, regional banks, and valuation groups, and reach out to local firms directly.'), RD_VC],
      invest: [RN('s', `Apply now for this coming summer. Fall is the main season at the big firms, and roles are on the ${RD_JOBS}.`), 'Be ready to pitch a stock in interviews.', 'Keep up coffee chats with people in the field.'],
      corp: [RN('s', `Apply now for this coming summer. Many big internship programs recruit in the fall, and they\u2019re on the ${RD_JOBS}.`), RN('s', 'Keep applying through spring. Smaller companies post later.'), 'Have coffee chats with people at the companies you\u2019re applying to.'] },
    Senior: {
      bank: [RO('If you have a return offer, ', 'decide on it and stay in touch with your team.'), RX('j', 'If you don\u2019t, ', `full-time analyst recruiting is happening now and it\u2019s small. Apply right away, and add valuation, corporate banking, and credit roles from the ${RD_JOBS}.`)],
      buy: [RN('j', 'Jobs here are rare straight out of school. Apply to local firms, or start in banking or valuation and move over.'), RN('j', 'For venture capital, a job at a startup is a good way in.', 'Venture capital')],
      invest: [RN('j', `Full-time applications are open now. Apply from the ${RD_JOBS}.`), RN('j', 'Be ready to pitch a stock and talk about the markets.')],
      corp: [RN('j', `Rotational programs and full-time analyst roles open in the fall. Apply now from the ${RD_JOBS}.`), RO('If you have an offer you haven\u2019t accepted, ', 'keep interviewing so you can compare and negotiate. Base pay, signing bonus, and start date can all move, except in rotational programs where the whole class gets the same package.')] } },
  spring: {
    Freshman: {
      bank: ['Have two coffee chats this semester with alumni or professionals in the field.', `Apply to the freshman programs on ${RD_PROG}. Most of them open in spring.`, 'Get your GPA up and your r\u00e9sum\u00e9 made. Early programs screen on both.', RN('s', 'A stretch goal: some freshmen land a summer internship at a small local firm, startup, or search fund by asking directly.')],
      buy: ['Most people get here through banking first, so follow the banking steps: coffee chats, freshman programs, GPA, and a r\u00e9sum\u00e9.', 'Meet the Utah firms at our events.', RN('s', 'A stretch goal: some freshmen land a summer internship at a small local firm, startup, or search fund by asking directly.'), RD_VC],
      invest: ['Have two coffee chats this semester with alumni or professionals in the field.', 'Follow the markets, and be ready to talk about one investment you like.', RN('s', 'A stretch goal: some freshmen land a summer internship at a small local wealth manager by asking directly.')],
      corp: ['Have two coffee chats this semester with alumni or professionals in the field.', 'Get good at Excel.', RN('s', 'Look for a summer job that involves numbers. A stretch goal: some freshmen land an internship at a small company by asking directly.')] },
    Sophomore: {
      bank: [RN('n', `Apply now if you haven\u2019t. Banks are filling ${RD_SOON.toLowerCase()} this winter and spring. They\u2019re on the ${RD_JOBS}.`), 'Practice technical questions weekly.', `Check ${RD_PROG} for the ones with spring deadlines.`, RN('s', 'Line up something for this summer too.')],
      buy: [RN('n', `Apply for banking internships now, since that\u2019s the usual way in. Banks are filling ${RD_SOON.toLowerCase()} this winter and spring.`), RN('s', 'Ask local private equity firms, venture funds, and search funds about this summer. They hire late and informally.'), RD_VC],
      invest: [RN('s', `Apply for this summer at wealth and asset managers. Roles are on the ${RD_JOBS}.`), 'Keep up coffee chats. The big firms open next year\u2019s programs over the summer and fall.'],
      corp: [RN('s', `Apply for this summer. Companies keep posting through spring, and any finance or accounting role counts. They\u2019re on the ${RD_JOBS}.`), 'Keep your r\u00e9sum\u00e9 current. Next year\u2019s internships start posting in the fall.'] },
    Junior: {
      bank: [RY('s', 'If you have an offer, ', 'prepare: accounting, Excel, and modeling. Talk to people who interned there.'), RX('s', 'If you don\u2019t, ', `apply to boutiques, regional banks, and valuation groups on the ${RD_JOBS}, and plan for full-time recruiting this fall.`)],
      buy: [RY('s', 'If you have an offer, ', 'prepare: accounting, Excel, and modeling. Talk to people who interned there.'), RX('s', 'If you don\u2019t, ', 'reach out to local firms directly. They often hire summer interns in spring.'), RD_VC],
      invest: [RN('s', `Many firms are still hiring for this summer. Apply now from the ${RD_JOBS}.`), 'Be ready to pitch a stock in interviews.'],
      corp: [RN('s', `The big programs mostly filled in the fall. Apply to smaller companies and late openings on the ${RD_JOBS} now.`), 'Full-time rotational programs open in the fall, so have your r\u00e9sum\u00e9 ready by August.'] },
    Senior: {
      bank: [RY('j', 'If you have an offer, ', 'get ready for the job.'), RX('j', 'If you don\u2019t, ', `analyst seats are few by now. Apply to boutiques, valuation, corporate banking, and credit roles on the ${RD_JOBS}.`)],
      buy: [RN('j', 'Jobs here are rare straight out of school. Apply to local firms, or start in banking or valuation and move over.'), RN('j', 'For venture capital, a job at a startup is a good way in.', 'Venture capital')],
      invest: [RN('j', `Firms hire year-round. Apply now from the ${RD_JOBS}.`)],
      corp: [RN('j', `Apply for full-time analyst roles now. Companies hire close to the start date, and roles are on the ${RD_JOBS}.`), RO('If you have an offer you haven\u2019t accepted, ', 'keep interviewing so you can compare and negotiate. Base pay, signing bonus, and start date can all move, except in rotational programs where the whole class gets the same package.')] } },
  summer: {
    Freshman: {
      bank: [RN('s', 'Work any job, or the internship if you landed one.'), 'Meet two alumni for coffee, and learn accounting basics.', `Sophomore programs open in late summer. Watch ${RD_PROG}.`],
      buy: [RN('s', 'Work any job, or the internship if you landed one.'), 'Meet two alumni for coffee, and learn accounting basics.', `Sophomore programs open in late summer. Watch ${RD_PROG}.`, RD_VC],
      invest: [RN('s', 'Work any job, or the internship if you landed one.'), 'Meet two alumni for coffee.', 'Build a short list of investments you can talk about.'],
      corp: [RN('s', 'Work any job, or the internship if you landed one.'), 'Meet two alumni for coffee.', 'Get comfortable in Excel.'] },
    Sophomore: {
      bank: [RY('s', '', 'Do your internship well. It\u2019s what you\u2019ll talk about in every interview.'), RX('n', 'If you don\u2019t have an offer for next summer yet, ', `keep applying. Some banks are still open, and they\u2019re on the ${RD_JOBS}.`), 'Keep practicing technical questions.'],
      buy: [RY('s', '', 'Do your internship well. It\u2019s what you\u2019ll talk about in every interview.'), RX('n', 'If you don\u2019t have a banking offer for next summer yet, ', 'keep applying. Some banks are still open.'), ['A summer at a startup counts for venture capital.', 'Venture capital']],
      invest: [RY('s', '', 'Do your internship well.'), 'Next summer\u2019s internships at the big firms start posting in the fall. Update your r\u00e9sum\u00e9 with this summer\u2019s work.'],
      corp: [RY('s', '', 'Do your internship well.'), 'Next summer\u2019s internships start posting in the fall. Update your r\u00e9sum\u00e9 with this summer\u2019s work.'] },
    Junior: {
      bank: [RY('s', '', 'Earn the return offer.'), RX('s', 'If you don\u2019t have an internship, ', 'full-time recruiting comes early in the fall. Prepare and network now.')],
      buy: [RY('s', '', 'Earn the return offer.'), RX('s', 'If you don\u2019t have an internship, ', 'full-time recruiting comes early in the fall. Prepare and network now.')],
      invest: [RY('s', '', 'Earn the return offer.'), RX('s', 'If you don\u2019t have an internship, ', 'full-time applications open in the fall. Prepare now.')],
      corp: [RY('s', '', 'Earn the return offer.'), 'Rotational programs open in the fall. Have your r\u00e9sum\u00e9 ready by August.'] },
    Senior: {
      bank: [RY('j', 'If you\u2019re starting a job, ', 'get ready for it.'), RX('j', 'If you\u2019re still looking, ', `keep applying. Firms hire year-round for openings, and they\u2019re on the ${RD_JOBS}.`)],
      buy: [RY('j', 'If you\u2019re starting a job, ', 'get ready for it.'), RX('j', 'If you\u2019re still looking, ', 'keep applying to local firms, or start in banking or valuation and move over.')],
      invest: [RY('j', 'If you\u2019re starting a job, ', 'get ready for it.'), RX('j', 'If you\u2019re still looking, ', `keep applying. Firms hire year-round, and roles are on the ${RD_JOBS}.`)],
      corp: [RY('j', 'If you\u2019re starting a job, ', 'get ready for it.'), RX('j', 'If you\u2019re still looking, ', `keep applying. Companies hire close to the start date, and roles are on the ${RD_JOBS}.`)] } } };
const RD_UNSURE = 'Not sure yet', RD_MASTERS = 'Master\u2019s or higher';
const roadCap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);
const roadJoin = (a: string[]) => a.length < 2 ? a.join('') : a.length === 2 ? a.join(' and ') : a.slice(0, -1).join(', ') + ', and ' + a[a.length - 1];
// One step's wording for this person, or '' when it doesn't apply. st = what they've lined up ({ s, n, j }, '' = not answered).
// Not answered: everything shows, with its "If you have\u2026" opening. Have it: these steps go, and the card from roadHave takes over.
function roadStep(b: any, st: any, all: boolean, picked: string[]): string {
  if (typeof b === 'string') return b;
  if (Array.isArray(b)) return all || picked.includes(b[1]) ? b[0] : '';
  if (b.only && !all && !picked.includes(b.only)) return '';
  const v = st[b.k] || '';
  if (!v) return b.lead != null ? b.lead + b.t : b.w === 'no' ? b.t : '';
  return b.w === 'no' && v !== 'yes' && v !== 'accepted' ? roadCap(b.t) : '';
}
// The cards for what they've lined up. P = their answers (member_placements), for the firm names.
function roadHave(year: string, sem: string, st: any, P: any) {
  const out: { title: string; todo: string[] }[] = [], at = (f: string) => f ? ' at ' + f : '', sr = year === 'Senior' || year === 'Graduate student';
  if (!sr && st.s === 'yes') out.push({ title: `Your internship ${sem === 'fall' ? 'this coming summer' : 'this summer'}${at(P.summer_firm)}`, todo:
    sem === 'summer' ? [year === 'Junior' ? 'The goal is the return offer. Tell your team you want to come back.' : 'Do it well. It\u2019s what you\u2019ll talk about in every interview.', 'Ask for feedback halfway through, while there\u2019s still time to act on it.', 'Keep a list of what you worked on for your r\u00e9sum\u00e9.']
    : year === 'Freshman' ? ['You\u2019re ahead of most. Ask your manager what to learn before you start.', `Next fall, apply to the sophomore programs on ${RD_PROG}.`]
    : year === 'Sophomore' ? ['Prepare for it. Ask your manager what to learn before you start.', ...(st.n === 'yes' ? [] : ['Keep going on next year\u2019s applications. This summer\u2019s work is what you\u2019ll talk about in those interviews.'])]
    : ['Prepare: accounting, Excel, and modeling.', 'Talk to people who interned there.', 'The goal this summer is the return offer.'] });
  if (year === 'Sophomore' && st.n === 'yes') out.push({ title: `Your internship the summer after junior year${at(P.next_firm)}`,
    todo: ['The hard part is done. Keep your GPA where the offer requires.', 'Learn accounting and modeling before you start.', 'Help classmates who are still recruiting.'] });
  if (sr && st.j === 'accepted') out.push({ title: `Your job${at(P.job_firm)}`,
    todo: ['Get the offer in writing, and finish the background check and paperwork quickly.', 'Meet its conditions: graduate on time and keep the GPA it requires.', 'Find out what exams or training your firm expects before you start.',
      'Stay in touch with the firm, and keep your network warm and your r\u00e9sum\u00e9 current.', 'If the start date gets pushed, or the firm announces layoffs or a hiring freeze, start looking again right away.'] });
  if (sr && st.j === 'offer') out.push({ title: `Your offer${P.job_firm ? ' from ' + P.job_firm : ''}`,
    todo: ['Compare it with anything else you have in progress.', 'Negotiate if it isn\u2019t a rotational program. Base pay, signing bonus, and start date can all move.', 'Decide before the deadline. Once you accept, stop interviewing.'] });
  return out;
}
// One person's roadmap: the groups to show (in the order of their interests, top picks first) and what to do in each.
// groupOf(title) says which of the four groups a career path belongs to.
function roadFor(year: string, interests: string[], top: string[], sem: string, st: any, groupOf: (t: string) => string | null) {
  const ints = (interests || []).filter(x => x !== RD_UNSURE), first = (top || []).filter(x => ints.includes(x));
  const picked = [...first, ...ints.filter(x => !first.includes(x))], groups: string[] = [];
  picked.forEach(x => { const g = groupOf(x); if (g && !groups.includes(g)) groups.push(g); });
  const all = !groups.length, rows = (ROAD[sem] || {})[year === 'Graduate student' ? 'Senior' : year] || null, shown = all ? Object.keys(ROAD_GROUPS) : groups;
  const sections = !rows ? [] : shown.map(g => ({ g, title: all ? ROAD_NAMES[g] : roadJoin(picked.filter(x => groupOf(x) === g)),
    todo: [...rows[g].map((b: any) => roadStep(b, st, all, picked)).filter(Boolean),
      ...(year === 'Graduate student' && sem !== 'summer' && st.j !== 'accepted' ? [`Look for associate programs for master\u2019s students, and check the ${RD_JOBS} for listings marked ${RD_MASTERS}.`] : [])] as string[] })).filter(x => x.todo.length);
  return { all, banking: shown.includes('bank') || shown.includes('buy'), sections };
}
// One member's roadmap email. P = what they've lined up this school year (member_placements), if they answered.
// kind: 'full' (their sections), 'unsure' (picked "Not sure yet"), 'profile' (no year or no interests).
function roadmapEmail(m: { first?: string; year?: string; interests?: string[]; interest_top?: string[] }, sem: string, site: string, careers: { title: string; category: string }[], panel: { id: string; title: string; day: string } | null, P: any = {}) {
  const season = sem, hello = `Hi ${m.first || 'there'},`, years = Object.keys(ROAD_WHO), year = years.includes(m.year || '') ? m.year! : '';
  const groupOf = (title: string) => { const g = Object.keys(ROAD_GROUPS).find((k) => ROAD_GROUPS[k].includes(title)); if (g) return g;
    const c = careers.find((x) => x.title === title); return c ? (c.category === 'corporate' ? 'corp' : 'bank') : null; };
  const ints = m.interests || [], st = { s: P.summer || '', n: P.next_summer || '', j: P.job || '' };
  const r = year ? roadFor(year, ints, m.interest_top || [], sem, st, groupOf) : { all: true, banking: false, sections: [] };
  const have = year ? roadHave(year, sem, st, P) : [];
  const abs = (h: string) => h.replace(/href="#/g, `style="color:#185C33" href="${site}/#`);
  const plain = (h: string) => h.replace(/<a href="#([^"]*)">([^<]*)<\/a>/g, `$2 (${site}/#$1)`);
  const footer = `You're getting this because you're a Wolverine Finance Association member. To stop these emails, turn off club emails in My account: <a href="${site}/#account" style="color:#185C33">${site}/#account</a>`;
  const p = (s: string) => `<p style="margin:0 0 12px">${s}</p>`;
  if (!year || !ints.length) {
    const subject = `Get your WFA roadmap for ${season} semester`, body = `Add your ${!year && !ints.length ? 'year in school and career interests' : !year ? 'year in school' : 'career interests'} to your WFA profile, and we\u2019ll show you what to work on this ${season}: when to apply, who to talk to, and what to prepare.`;
    return { kind: 'profile', subject, html: htmlEmail(p(escHtml(hello)) + p(body), { label: 'Update my profile', url: `${site}/#account` }, footer), text: `${hello}\n\n${body}\n\nUpdate my profile: ${site}/#account` };
  }
  const subject = `Your WFA roadmap for ${season} semester`, link = `${site}/#roadmap`;
  const close = 'If your year or interests have changed, update your profile and your roadmap changes with it.';
  const sr = year === 'Senior' || year === 'Graduate student', asked = sr ? !!st.j : !!st.s || !!st.n;
  const tell = asked ? '' : sr ? 'Already have a job lined up? Tell us on your roadmap, and it changes to match.' : 'Already have an internship lined up? Tell us on your roadmap, and it changes to match.';
  const secHtml = (list: { title: string; todo: string[] }[]) => list.map((s) => `<p style="margin:16px 0 6px;font-weight:bold">${escHtml(s.title)}</p><ul style="margin:0 0 12px;padding-left:20px">${s.todo.map((x) => `<li style="margin-bottom:6px">${abs(x)}</li>`).join('')}</ul>`).join('');
  const secText = (list: { title: string; todo: string[] }[]) => list.map((s) => `${s.title}\n${s.todo.map((x) => '- ' + plain(x)).join('\n')}`).join('\n\n');
  const after = p(close) + (tell ? p(tell) : ''), afterText = close + (tell ? '\n\n' + tell : '');
  if (r.all) {
    const lead = `You told us you\u2019re not sure yet which area of finance is for you. That\u2019s normal.`;
    const next = panel ? [`Come to <a href="#event/${panel.id}">${escHtml(panel.title)}</a> on ${panel.day}. It covers every area in one sitting.`, `Come to ${panel.title} on ${panel.day} (${site}/#event/${panel.id}). It covers every area in one sitting.`]
      : ['Come to one event in each area this semester, and read about each path on <a href="#resources">Resources</a>.', `Come to one event in each area this semester, and read about each path on Resources (${site}/#resources).`];
    const more = `Your roadmap shows what students in your year are doing this ${season} in each area.`;
    return { kind: 'unsure', subject, html: htmlEmail(p(escHtml(hello)) + p(lead + ' ' + abs(next[0])) + secHtml(have) + p(more), { label: 'See my roadmap', url: link }, footer, after),
      text: `${hello}\n\n${lead} ${next[1]}\n\n${have.length ? secText(have) + '\n\n' : ''}${more}\n\nSee my roadmap: ${link}\n\n${afterText}` };
  }
  const based = 'based on the careers on your WFA profile.';
  const intro = sem !== 'summer' || year === 'Graduate student' ? `Here\u2019s what to work on this ${season} as a ${year.toLowerCase()}, ${based}`
    : `${year === 'Senior' ? 'You\u2019ve graduated.' : `You\u2019ve finished your ${year.toLowerCase()} year.`} Here\u2019s what to work on this summer, ${based}`;
  const list = [...have, ...r.sections];
  return { kind: 'full', subject, html: htmlEmail(p(escHtml(hello)) + p(intro) + secHtml(list), { label: 'See my roadmap', url: link }, footer, after),
    text: `${hello}\n\n${intro}\n\n${secText(list)}\n\nSee my roadmap: ${link}\n\n${afterText}` };
}

// The email with a virtual event's join link (142-virtual-events.sql). Only the parts that fit the person are included:
// guests don't earn points, and events another organization hosts need a screenshot instead of a code.
type LinkRow = { event_id: string; email: string; first: string; guest: boolean; earns: boolean; changed: boolean; url: string;
  title: string; cat: string; date: string; start_time: string; end_time: string; host: string; points: number };
function linkEmail(r: LinkRow, site: string) {
  const start = mtMs(r.date, r.start_time), page = `${site}/#event/${r.event_id}`, hello = `Hi ${r.first.trim() || 'there'},`;
  const when = `${fmtDay(start)} at ${fmtTime(start)} MT`;
  const lead = r.changed ? `The link for ${r.title} on ${when} has changed. Here's the new one to join:`
    : `You're signed up for ${r.title} on ${when}. It's virtual, so here's your link to join:`;
  const pts = !r.earns || !(r.points > 0) ? '' : r.host
    ? `To get your ${r.points} points, take a screenshot during the event that shows the event name and your name. Upload it on the event page within 48 hours after it ends.`
    : 'To get your points, type in the code we share during the call on the event page.';
  const cancel = r.guest ? '' : `Can't make it anymore? Cancel your ${r.cat === 'case_competition' ? 'registration' : 'RSVP'} on the event page.`;
  const after = [pts, cancel].filter(Boolean);
  const p = (x: string) => `<p style="margin:0 0 12px">${x}</p>`;
  const pageLink = (x: string) => escHtml(x).replace('event page', `<a href="${escHtml(page)}" style="color:#185C33">event page</a>`);
  const footer = `You're getting this because you signed up for this event on the Wolverine Finance Association site. Please don't share the link.`;
  return { to: [r.email], subject: r.changed ? `New link for ${r.title}` : `Your link for ${r.title}`,
    html: htmlEmail(p(escHtml(hello)) + p(escHtml(lead)), { label: 'Join the event', url: r.url }, footer, after.map((x) => p(pageLink(x))).join('')),
    text: `${hello}\n\n${lead}\n\n${r.url}${after.map((x) => `\n\n${x}`).join('')}\n\nEvent page: ${page}` };
}

// What a firm gets after registering for a career fair ('waiting' for approval, or on 'standby' when the fair was full),
// and when an officer approves it ('approved'). '' is the wording from before approvals (147-fair-approval.sql not run yet).
type FairKind = '' | 'waiting' | 'standby' | 'approved';
type FairFirm = { org: string; name: string; reps: number; people: { name: string }[]; edit_token: string };
type FairEvent = { title: string; date: string; start_time: string; end_time: string; loc: string };
function fairConfirmEmail(f: FairFirm, ev: FairEvent, intro: string, site: string, kind: FairKind = '') {
  const start = mtMs(ev.date, ev.start_time), end = mtMs(ev.date, ev.end_time), url = `${site}/#fair/edit/${f.edit_token}`, contact = `${site}/#contact`;
  const names = (f.people || []).map((p) => p.name), more = Math.max(0, f.reps - names.length);
  const list = [...names, ...(more && names.length ? [`${more} more not named yet`] : [])];
  const who = !names.length ? 'no names yet' : list.length > 2 ? `${list.slice(0, -1).join(', ')}, and ${list[list.length - 1]}` : list.join(' and ');
  const facts = [['When', `${fmtDay(start)}, ${fmtTime(start)} to ${fmtTime(end)} (Mountain Time)`], ['Where', ev.loc || 'To be announced'], ['People coming', `${f.reps} (${who})`]];
  const hello = `Hi ${f.name.trim().split(/\s+/)[0]},`;
  const thanks = kind === 'approved' ? `Good news! ${f.org}'s spot at ${ev.title} is confirmed.`
    : `Thank you for registering ${f.org} for ${ev.title}.` + (kind === 'waiting' ? " An officer will review your registration, and we'll email you once it's approved."
      : kind === 'standby' ? ` The fair is full right now, so ${f.org} is on standby. We'll email you if a spot opens.` : " We're glad to have you!");
  const use = `Use your private link to ${kind === 'waiting' || kind === 'standby' ? 'check your status or ' : ''}update your registration, any time until the fair. You can change who's coming (up to 3 people) and what you're hiring for, or cancel if you can't make it.`;
  if (kind === 'waiting' || kind === 'standby') intro = '';   // the page's message (cost, parking, setup) goes out once they're approved
  const lead = kind === 'approved' ? "You're approved" : kind === 'standby' ? "You're on standby" : kind === 'waiting' ? 'We received your registration' : "You're registered";
  const share = 'Anyone with this link can change your registration, so please only share it with your team.';
  const bye = kind === 'waiting' ? "We'll be in touch soon." : kind === 'standby' ? 'Thank you for your interest in meeting our students.' : 'We look forward to seeing you there!', sign = 'Wolverine Finance Association';
  const note = "You're getting this because this email address was used to register for a WFA career fair. If that wasn't you, please tell us on our Contact page.";
  const p = (html: string) => `<p style="margin:0 0 12px">${html}</p>`;
  return {
    subject: `${lead}: ${ev.title} on ${fmtDay(start).replace(/^\w+, /, '')}`.replace(/[\r\n]+/g, ' '),
    html: htmlEmail(p(escHtml(hello)) + p(escHtml(thanks)) + p(facts.map(([k, v]) => `<strong>${k}:</strong> ${escHtml(v)}`).join('<br>'))
      + (intro ? `<p style="margin:0 0 12px;white-space:pre-wrap">${escHtml(intro)}</p>` : '') + p(escHtml(use)), { label: 'Update Registration', url }, escHtml(note),
      p(escHtml(share)) + p(`If you have a question, reach us through our <a href="${escHtml(contact)}" style="color:#185C33">Contact page</a>.`) + p(escHtml(bye)) + p(escHtml(sign))),
    text: [hello, thanks, facts.map(([k, v]) => `${k}: ${v}`).join('\n'), intro, use, `Update Registration: ${url}`, share, `If you have a question, reach us through our Contact page: ${contact}`, bye, sign, note].filter(Boolean).join('\n\n'),
  };
}
// The reminder a speaker or panelist gets the working day after a due date (148-speaker-nudges.sql). missing = what they
// still haven't sent (empty for the slides-only note); slides = also ask about slides. The officer running the event is
// copied, and named in the email, because replies to the sending address go nowhere.
function speakerNudge(o: { first: string; email: string; title: string; day: string; url: string; missing: string[]; slides: boolean; lead: string; leadFirst: string; leadName: string; contact: string }) {
  const hello = `Hi ${o.first || 'there'},`, p = (x: string) => `<p style="margin:0 0 12px">${x}</p>`, some = o.missing.length > 0;
  const main = some ? `A quick reminder that we're still missing a few things for ${o.title} on ${o.day}:`
    : `If you're planning to use slides for ${o.title} on ${o.day}, we'd love a first draft when you have one. You can upload it or paste a link on your page.`;
  const slides = !o.slides ? '' : some ? `If you're planning to use slides, we'd also love a first draft when you have one. If you're not using any, tick "I'm not using slides" on the same page.`
    : `If you're not using slides, tick "I'm not using slides" on that page and you're all set.`;
  const send = some ? 'You can send them on your page whenever you have a moment.' : '';
  const help = o.lead ? `If anything is holding you up, reply all or email ${o.leadFirst || 'us'} directly at ${o.lead} (copied here).`
    : `If anything is holding you up, reach us through our Contact page: ${o.contact}`;
  const sign = ['Thank you,', o.leadName, 'Wolverine Finance Association'].filter(Boolean);
  const footer = "You're getting this because you're a confirmed speaker for a Wolverine Finance Association event.";
  const list = some ? `<ul style="margin:0 0 12px;padding-left:20px">${o.missing.map((m) => `<li>${escHtml(m)}</li>`).join('')}</ul>` : '';
  return {
    to: [o.email], ...(o.lead && o.lead !== o.email ? { cc: [o.lead] } : {}),
    subject: (some ? `A quick reminder for ${o.title}` : `Slides for ${o.title}`).replace(/[\r\n]+/g, ' '),
    html: htmlEmail(p(escHtml(hello)) + p(escHtml(main)) + list + [slides, send].filter(Boolean).map((x) => p(escHtml(x))).join(''), { label: 'Open your page', url: o.url }, escHtml(footer),
      p(escHtml(help)) + p(sign.map(escHtml).join('<br>'))),
    text: [hello, main, some ? o.missing.map((m) => `- ${m}`).join('\n') : '', slides, send, `Open your page: ${o.url}`, help, sign.join('\n')].filter(Boolean).join('\n\n'),
  };
}
// Sends up to 100 separate emails in one request.
async function resendBatch(emails: Record<string, unknown>[]) {
  const from = Deno.env.get('MAIL_FROM');
  const r = await fetch('https://api.resend.com/emails/batch', {
    method: 'POST',
    headers: { Authorization: `Bearer ${Deno.env.get('RESEND_API_KEY')}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(emails.map((e) => ({ from, ...e }))),
  });
  return { ok: r.ok, detail: r.ok ? '' : await r.text() };
}
// Phone/computer notifications, sent straight to each signed-up device. Returns who it reached, so anyone it didn't
// reach can get an email instead. Devices that have expired or been turned off are removed.
let vapidReady: boolean | null = null;
function vapid() {
  if (vapidReady === null) {
    const pub = Deno.env.get('VAPID_PUBLIC_KEY'), priv = Deno.env.get('VAPID_PRIVATE_KEY');
    vapidReady = !!(pub && priv);
    if (vapidReady) webpush.setVapidDetails((Deno.env.get('SITE_URL') || 'https://wolverinefinanceassociation.org').replace(/\/+$/, ''), pub!, priv!);
  }
  return vapidReady;
}
// deno-lint-ignore no-explicit-any
async function sendPush(db: any, to: string[], title: string, body: string, url: string, tag: string) {
  const reached = new Set<string>();
  if (!to.length || !vapid()) return reached;
  const { data: subs } = await db.from('push_subscriptions').select('endpoint, email, p256dh, auth').in('email', to);
  const payload = JSON.stringify({ title, body, url, tag });
  await Promise.all((subs || []).map(async (s: { endpoint: string; email: string; p256dh: string; auth: string }) => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 86400 });
      reached.add(s.email);
    } catch (err) {
      const code = (err as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await db.from('push_subscriptions').delete().eq('endpoint', s.endpoint);
    }
  }));
  return reached;
}

// Scheduled emails from the email builder (89-email-drafts-and-scheduling.sql): each one's emails were prepared when
// it was scheduled (one per person). Sends any that are due, 100 at a time, skipping anyone who has since turned off
// club emails. Claiming a draft ("scheduled" -> "sending") first means it can't go out twice, and an officer who
// cancels it before then stops it.
// deno-lint-ignore no-explicit-any
async function sendScheduled(db: any) {
  const { data: due } = await db.from('email_drafts').update({ status: 'sending' }).eq('status', 'scheduled')
    .lte('send_at', new Date().toISOString()).select('id, subject');
  let total = 0;
  for (const d of due || []) {
    const { data: rows } = await db.from('email_outbox').select('id, to_email, subject, text, html, check_opt_out').eq('draft_id', d.id).is('sent_at', null);
    const list = rows || [];
    const { data: off } = await db.from('members').select('email').eq('email_opt_in', false).in('email', list.map((r: { to_email: string }) => r.to_email));
    const offSet = new Set((off || []).map((m: { email: string }) => m.email));
    const go = list.filter((r: { to_email: string; check_opt_out: boolean }) => !(r.check_opt_out && offSet.has(r.to_email)));
    let ok = 0, fail = 0, last = '';
    for (let i = 0; i < go.length; i += 100) {
      const chunk = go.slice(i, i + 100);
      const r = await resendBatch(chunk.map((m: { to_email: string; subject: string; text: string; html: string }) => ({ to: [m.to_email], subject: m.subject, text: m.text, html: m.html, tags: [{ name: 'campaign', value: d.id }] })));
      const ids = chunk.map((m: { id: number }) => m.id);
      if (r.ok) { ok += chunk.length; await db.from('email_outbox').update({ sent_at: new Date().toISOString() }).in('id', ids); }
      else { fail += chunk.length; last = r.detail; await db.from('email_outbox').update({ error: r.detail.slice(0, 500) }).in('id', ids); }
      if (i + 100 < go.length) await new Promise((res) => setTimeout(res, 600));
    }
    const skipped = list.length - go.length;
    const detail = [skipped ? `${skipped} turned off club emails` : '', fail ? `${fail} failed: ${last}` : ''].filter(Boolean).join('; ').slice(0, 500);
    await db.from('email_drafts').update({ status: ok || !go.length ? 'sent' : 'failed', sent_at: new Date().toISOString(), sent_count: ok, detail }).eq('id', d.id);
    await db.from('change_log').insert({ who: 'scheduled email', text: `Sent the scheduled email "${d.subject}" to ${ok} ${ok === 1 ? 'person' : 'people'}${fail ? ` (${fail} failed)` : ''}` });
    total += ok;
  }
  return total;
}

Deno.serve(async () => {
  try {
    const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    const site = (Deno.env.get('SITE_URL') || '').replace(/\/+$/, '');
    const { data: st } = await db.from('settings').select('auto_email, lb_prize').eq('id', 1).single();
    const cfg = st?.auto_email;
    // Scheduled emails from the email builder go out first, whether or not the automatic emails are on.
    let scheduled = 0;
    try { scheduled = await sendScheduled(db); } catch (_) { /* not set up yet (89-email-drafts-and-scheduling.sql) */ }

    // Members, their choices, and who has a device signed up for notifications.
    const { data: members } = await db.from('members').select('email, email_opt_in, first, notify, year, interests, interest_top, job_focus');
    const { data: tests } = await db.from('test_accounts').select('email');
    const { data: subs } = await db.from('push_subscriptions').select('email');
    const testSet = new Set((tests || []).map((t) => t.email));
    const hasDevice = new Set((subs || []).map((s) => s.email));
    const byEmail = new Map((members || []).map((m) => [m.email, m]));
    const choice = (email: string, key: string) => ((byEmail.get(email) || {}).notify || {})[key] !== false;   // missing = on
    const pushOn = cfg?.push !== false;
    // A notification for this kind will reach them on a device.
    const getsPush = (email: string, kind: string) => pushOn && hasDevice.has(email) && choice(email, kind + '_push');
    // An email for this kind: club emails on, this kind's email on, and not already covered by a notification
    // (unless they chose to get both).
    const getsEmail = (email: string, kind: string) => {
      const m = byEmail.get(email);
      if (!m || m.email_opt_in === false || testSet.has(email) || !choice(email, kind + '_email')) return false;
      return !(choice(email, 'skip_email_if_push') && getsPush(email, kind));
    };
    const firstName = new Map((members || []).map((m) => [m.email, String(m.first || '').trim()]));
    const hi = (email: string) => `Hi ${firstName.get(email) || 'there'},`;
    const real = (list: string[]) => [...new Set(list)].filter((e) => byEmail.has(e) && !testSet.has(e));

    // Chat alerts: one summary email to people with messages unread for over an hour (even when event emails are off).
    // chat_digest() only counts messages newer than each person's last alert, so nobody gets more than one per batch.
    let chatAlerts = 0;
    if (cfg?.chat_alerts !== false) {
      const { data: digest } = await db.rpc('chat_digest');
      const list = ((digest || []) as { email: string; first: string; unread: number; chats: string }[])
        .filter((d) => !(choice(d.email, 'skip_email_if_push') && getsPush(d.email, 'messages')));
      const chatFooter = `You're getting this because you have unread messages on the Wolverine Finance Association site. To stop these emails, change your Notification settings on the site: <a href="${site}/#account" style="color:#185C33">${site}/#account</a>`;
      for (let i = 0; i < list.length; i += 100) {
        const chunk = list.slice(i, i + 100);
        const r = await resendBatch(chunk.map((d) => {
          const what = `You have ${d.unread} unread message${d.unread === 1 ? '' : 's'} in ${d.chats}.`;
          return { to: [d.email], subject: `You have ${d.unread} unread message${d.unread === 1 ? '' : 's'} on the WFA site`,
            html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(`Hi ${d.first || 'there'},`)}</p><p style="margin:0 0 12px">${escHtml(what)}</p>`, { label: 'Open Messages', url: `${site}/#messages` }, chatFooter),
            text: `Hi ${d.first || 'there'},\n\n${what}\n\nOpen Messages: ${site}/#messages` };
        }));
        if (r.ok) {
          await db.from('chat_alerts').upsert(chunk.map((d) => ({ email: d.email, last_alert_at: new Date().toISOString() })));
          chatAlerts += chunk.length;
        }
        await new Promise((res) => setTimeout(res, 600));
      }
    }

    // Event scheduling (see 52-event-scheduling.sql; works even when the event emails are off). Each step tells the
    // people it's waiting on: branch presidents, presidents, or schedulers (right away, then a reminder), and the
    // officer who sent it hears when it's sent back, submitted to UVU, or published.
    // As a notification on a device if they have one signed up, otherwise by email.
    let schedNotes = 0;
    const tell = async (to: string[], subject: string, body: string, label: string, url: string, tag: string) => {
      to = [...new Set(to)].filter((e) => e && !testSet.has(e));
      // A notification where they have a device signed up; an email for everyone it didn't reach.
      const reached = await sendPush(db, to.filter((e) => pushOn && hasDevice.has(e)), subject, body, url, tag);
      const viaEmail = to.filter((e) => !reached.has(e));
      let n = reached.size;
      if (viaEmail.length) {
        const footer = `You're getting this because you're an officer on the Wolverine Finance Association site.`;
        const r = await resendBatch(viaEmail.map((e) => ({ to: [e], subject,
          html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(e))}</p><p style="margin:0 0 12px;white-space:pre-wrap">${escHtml(body)}</p>`, { label, url }, footer),
          text: `${hi(e)}\n\n${body}\n\n${label}: ${url}` })));
        if (r.ok) n += viaEmail.length;
      }
      schedNotes += n;
      return n > 0 || !to.length;
    };
    await db.rpc('request_timeouts');   // presidents' reviews that waited 48 hours move on
    await db.rpc('apply_point_rules');  // automatic point rules: new qualifiers get points, no-shows lose them (56-point-rules.sql)
    const { data: reqs } = await db.from('event_requests').select('event_id, status, status_by, note, signoff_note, sent_by, sent_at, status_at, nudged_at, branch, votes, history').in('status', ['branch', 'review', 'sent', 'returned', 'submitted', 'approved', 'signoff', 'adminok', 'published']);
    if (reqs?.length) {
      const { data: evs } = await db.from('events').select('id, title, cat, date').in('id', reqs.map((r) => r.event_id));
      const titleOf = new Map((evs || []).map((e) => [e.id, e.title])), evOf = new Map((evs || []).map((e) => [e.id, e]));
      const BIG = ['case_competition', 'excursion', 'guest_speaker', 'panel', 'career_fair'];
      const { data: sch } = await db.from('event_schedulers').select('email');
      const schedulers = (sch || []).map((s) => s.email);
      const { data: offs } = await db.from('officer_profiles').select('email, tier, branch');
      const { data: acc } = await db.from('access_list').select('email');
      const isOfficer = new Set((acc || []).map((a) => a.email));
      const presidents = (offs || []).filter((o) => o.tier === 'president' && isOfficer.has(o.email));
      const vps = (offs || []).filter((o) => o.tier === 'vice_president' && isOfficer.has(o.email)).map((o) => o.email);
      const branchPres = (b: string | null) => { const p = (offs || []).filter((o) => b && o.branch === b && ['president', 'vice_president'].includes(o.tier) && isOfficer.has(o.email)); return (p.length ? p : presidents).map((o) => o.email); };
      const nowMs = Date.now(), ms = (t: string | null) => (t ? new Date(t).getTime() : 0);
      const who = (e: string) => firstName.get(e) || e || 'An officer';
      const deadline = (r: { status_at: string }) => { const d = businessAdd(ms(r.status_at), 48); return `${fmtDay(d)} at ${fmtTime(d)}`; };
      for (const r of reqs) {
        const t = titleOf.get(r.event_id) || 'an event';
        const link = `${site}/#officer/scheduling/${r.event_id}`, tag = `sched-${r.event_id}`;
        const fresh = ms(r.nudged_at) < ms(r.status_at);
        let to: string[] = [], subject = '', body = '', again = 0;   // again: remind after this long (0 = once)
        if (r.status === 'branch') {
          to = branchPres(r.branch); again = 2 * DAY;
          subject = fresh ? `Review an event: ${t}` : `Still waiting for your review: ${t}`;
          const lastNote = ((r.history || [])[(r.history || []).length - 1] || {}).note || '';
          body = /^Back to branch leadership/.test(lastNote)
            ? `The presidents sent "${t}" back to the branch leadership to fix. Their suggested changes are on the event; make them (or say why not), then approve it again.

${lastNote}`
            : `${who(r.sent_by || '')} made "${t}" and needs approval from their branch president or vice president before it moves on. Edit and approve it, or send it back with notes.`;
        } else if (r.status === 'review' || r.status === 'signoff') {
          const voted = r.votes || {}, ev = evOf.get(r.event_id) || {};
          const presSched = presidents.some((o) => o.email === r.status_by);
          const small = r.status === 'signoff' && !BIG.includes(ev.cat);
          const auto = r.status === 'review' || presSched;              // only these publish/move on by themselves
          const escalated = small && !presSched && nowMs >= businessAdd(ms(r.status_at), 36);
          to = presidents.map((o) => o.email).filter((e) => e !== r.status_by && !(e in voted));
          if (escalated) to = [...to, ...vps.filter((e) => !(e in voted))];
          again = DAY;
          const overdue = !auto && nowMs >= businessAdd(ms(r.status_at), 48);
          const vpsJustAdded0 = escalated && ms(r.nudged_at) < businessAdd(ms(r.status_at), 36);
          const what = r.status === 'review' ? 'every president\'s approval before it goes to UVU'
            : small ? `one approval from a president${escalated ? ' or vice president' : ''} before it is published` : 'one president\'s approval before it is published';
          subject = fresh ? `${r.status === 'review' ? 'Presidents\' review' : 'Sign-off'}: ${t}` : overdue ? `Overdue: ${t} is waiting for approval` : vpsJustAdded0 ? `Sign-off needed: ${t}` : `Reminder: ${t}`;
          body = `"${t}" needs ${what}. Approve it or request changes. `
            + (auto ? `If nobody objects, it moves on automatically on ${deadline(r)}.` : `It won't be published until someone approves it${ev.date ? ` (the event is ${fmtDay(mtMs(ev.date, '12:00'))})` : ''}.`);
          // One reminder a day, plus one right when the vice presidents are brought in.
          const vpsJustAdded = escalated && ms(r.nudged_at) < businessAdd(ms(r.status_at), 36);
          if (!fresh && !vpsJustAdded && nowMs - ms(r.nudged_at) < DAY) to = [];
          if (vpsJustAdded) again = 1;
        } else if (r.status === 'sent') {
          to = schedulers; again = 2 * DAY;
          const days = Math.floor((nowMs - ms(r.status_at)) / DAY);
          subject = fresh ? `Confirm with UVU: ${t}` : `Still waiting to be confirmed with UVU: ${t}`;
          body = fresh ? `"${t}" is ready to confirm with UVU. Mark it confirmed once UVU agrees, or send it back with notes.` : `"${t}" has been waiting ${days} days. Confirm it with UVU, or send it back with notes.`;
        } else if (r.status === 'approved') {
          to = schedulers; again = 2 * DAY;
          subject = r.signoff_note ? `Changes requested: ${t}` : `Finalize and send for sign-off: ${t}`;
          body = r.signoff_note ? `A president asked for changes to "${t}":\n${r.signoff_note}\n\nMake them, then send it to the presidents again.`
            : `UVU confirmed "${t}". Set the final date, times, location, and RSVP timing, then send it to the presidents for sign-off.`;
        } else if (r.status === 'adminok') {
          // Quick scheduling (71-quick-scheduling.sql): the admin who sent it signs off instead of the presidents.
          to = [r.sent_by || '']; again = DAY;
          subject = fresh ? `Sign off on your event: ${t}` : `Reminder: sign off on ${t}`;
          body = `A scheduler confirmed "${t}" with UVU and set the final details. Quick scheduling is on, so you sign off: publish it, or send it back to the scheduler with notes.`;
        } else if (r.status === 'returned') {
          to = [r.sent_by || '']; subject = `Changes needed: ${t}`;
          body = `"${t}" was sent back. What to fix:\n${r.note || '(no note)'}\n\nMake the changes, then send it again.`;
        } else if (r.status === 'published') {
          if (nowMs - ms(r.status_at) > 3 * DAY) continue;
          to = [r.sent_by || '']; subject = `Published: ${t}`;
          body = `"${t}" is approved and on the calendar. You can start promoting it.`;
        }
        // Passed by majority: every president hears about it too.
        const last = (r.history || [])[(r.history || []).length - 1] || {};
        if (fresh && /majority/i.test(last.note || '') && (r.status === 'sent' || r.status === 'published')) {
          to = [...to, ...presidents.map((o) => o.email)];
          body += `\n\n${last.note}`;
        }
        if (!to.length || !subject) continue;
        if (!fresh && !(again && nowMs - ms(r.nudged_at) >= again)) continue;
        if (await tell(to, subject, body, 'Open it', r.status === 'published' ? `${site}/#event/${r.event_id}` : link, tag))
          await db.from('event_requests').update({ nudged_at: new Date().toISOString() }).eq('event_id', r.event_id);
      }
    }

    // Career fair registrations (see 135-fair-confirmation-email.sql): email each firm its confirmation and private link.
    // Claimed on the row first so it only goes out once; if sending fails, the next run tries again, for up to a day.
    try {
      const { data: firms } = await db.from('fair_firms').select('id, event_id, org, name, email, reps, people, edit_token').is('confirm_sent_at', null).is('canceled_at', null)
        .gte('created_at', new Date(Date.now() - DAY).toISOString()).order('created_at').limit(50);
      for (const f of firms || []) {
        const { data: ev } = await db.from('events').select('title, date, start_time, end_time, loc').eq('id', f.event_id).single();
        const { data: reg } = await db.from('fair_reg').select('intro').eq('event_id', f.event_id).maybeSingle();
        if (!ev) continue;
        const { data: st } = await db.rpc('fair_status_of', { p_id: f.id });   // null until 147-fair-approval.sql is run
        const mail = fairConfirmEmail(f, ev, String(reg?.intro || '').trim(), site, st === 'standby' ? 'standby' : st ? 'waiting' : '');
        const { data: mine } = await db.from('fair_firms').update({ confirm_sent_at: new Date().toISOString() }).eq('id', f.id).is('confirm_sent_at', null).select('id');
        if (!mine?.length) continue;   // another run has it
        const r = await resendBatch([{ to: [f.email], subject: mail.subject, html: mail.html, text: mail.text }]);
        if (!r.ok) await db.from('fair_firms').update({ confirm_sent_at: null }).eq('id', f.id);
        await new Promise((res) => setTimeout(res, 600));   // stay under Resend's rate limit
      }
    } catch (_) { /* not set up yet (135-fair-confirmation-email.sql) */ }

    // Career fair approvals (see 147-fair-approval.sql): email each firm once when an officer approves it. Claimed the same way.
    try {
      const { data: firms } = await db.from('fair_firms').select('id, event_id, org, name, email, reps, people, edit_token').is('approve_sent_at', null).is('canceled_at', null)
        .gte('approved_at', new Date(Date.now() - DAY).toISOString()).order('approved_at').limit(50);
      for (const f of firms || []) {
        const { data: ev } = await db.from('events').select('title, date, start_time, end_time, loc').eq('id', f.event_id).single();
        const { data: reg } = await db.from('fair_reg').select('intro').eq('event_id', f.event_id).maybeSingle();
        if (!ev) continue;
        const mail = fairConfirmEmail(f, ev, String(reg?.intro || '').trim(), site, 'approved');
        const { data: mine } = await db.from('fair_firms').update({ approve_sent_at: new Date().toISOString() }).eq('id', f.id).is('approve_sent_at', null).select('id');
        if (!mine?.length) continue;   // another run has it
        const r = await resendBatch([{ to: [f.email], subject: mail.subject, html: mail.html, text: mail.text }]);
        if (!r.ok) await db.from('fair_firms').update({ approve_sent_at: null }).eq('id', f.id);
        await new Promise((res) => setTimeout(res, 600));   // stay under Resend's rate limit
      }
    } catch (_) { /* not set up yet (147-fair-approval.sql) */ }

    // New questions (Contact page) and partner inquiries (Partner with us): tell the presidents and the Communications
    // branch once each (see 54-question-notifications.sql). Works even when the event emails are off.
    const { data: newQs } = await db.from('questions').select('id, kind, name, email, company, job_title, topic, ways, availability').eq('status', 'new').is('notified_at', null).limit(50);
    if (newQs?.length) {
      const { data: offs } = await db.from('officer_profiles').select('email, tier, branch');
      const { data: acc } = await db.from('access_list').select('email');
      const isOfficer = new Set((acc || []).map((a) => a.email));
      const to = (offs || []).filter((o) => isOfficer.has(o.email) && (o.tier === 'president' || o.branch === 'communications')).map((o) => o.email);
      const link = `${site}/#officer/questions`;
      // "When works best" from the Partner form: months, and half-hour weekday slots like "mon-540" (9:00 AM).
      const clock = (m: number) => { const h = Math.floor(m / 60), mm = m % 60; return `${h % 12 || 12}:${String(mm).padStart(2, '0')} ${h >= 12 ? 'PM' : 'AM'}`; };
      const whenText = (a: { months?: string[]; slots?: string[] } | null) => {
        if (!a) return '';
        const days = [['mon', 'Mon'], ['tue', 'Tue'], ['wed', 'Wed'], ['thu', 'Thu'], ['fri', 'Fri']].map(([k, l]) => {
          const mins = (a.slots || []).filter((x) => x.startsWith(k + '-')).map((x) => +x.split('-')[1]).sort((x, y) => x - y);
          const out: number[][] = [];
          mins.forEach((m) => { const r = out[out.length - 1]; if (r && r[1] === m) r[1] = m + 30; else out.push([m, m + 30]); });
          return out.length ? `${l} ${out.map(([x, y]) => clock(x) + '-' + clock(y)).join(', ')}` : '';
        }).filter(Boolean).join('; ');
        return [(a.months || []).length ? '\nMonths: ' + a.months!.join(', ') : '', days ? '\nTimes: ' + days : ''].join('');
      };
      for (const q of newQs) {
        const who = q.name || q.email || 'Someone';
        const partner = q.kind === 'partner';
        const subject = partner ? `New partner inquiry: ${q.company || who}` : `New question from ${who}`;
        const body = partner
          ? `${who}${q.job_title ? ', ' + q.job_title : ''}${q.company ? ' at ' + q.company : ''} reached out through Partner with us.${(q.ways || []).length ? '\nInterested in: ' + q.ways.join(', ') : ''}${whenText(q.availability)}\n\nReply from Officer tools -> Questions.`
          : `${who} asked a question${q.topic ? ' about ' + q.topic.toLowerCase() : ''} on the Contact page.\n\nReply from Officer tools -> Questions.`;
        if (await tell(to, subject, body, 'Open Questions', link, `question-${q.id}`))
          await db.from('questions').update({ notified_at: new Date().toISOString() }).eq('id', q.id);
      }
    }

    // Membership milestones (see 115-member-milestones.sql): tell every officer once each time the club passes another
    // 50 members. Claimed in member_milestones first so it only goes out once. Works even when the event emails are off.
    try {
      const total = real((members || []).map((m) => m.email)).length, mark = Math.floor(total / 50) * 50;
      if (mark >= 50) {
        const claim = await db.from('member_milestones').insert({ count: mark }).select('count').single();
        if (!claim.error) {
          const { data: acc } = await db.from('access_list').select('email');
          await tell((acc || []).map((x) => x.email), `\u{1F389} We did it: ${mark} members!`,
            `Time to celebrate! The Wolverine Finance Association just passed ${mark} members, and we're now ${total} strong. \u{1F973}\n\nEvery event you planned, every flyer you posted, and every student you invited got us here. This one belongs to the whole officer team. Thank you!\n\nNext stop: ${mark + 50} members. Let's go! \u{1F680}`,
            'See the members', `${site}/#officer/members`, `members-${mark}`);
          await db.from('change_log').insert({ who: 'automatic emails', text: `Told the officers WFA passed ${mark} members` });
        }
      }
    } catch (_) { /* not set up yet (115-member-milestones.sql) */ }

    // Class visits (see 116-class-visits.sql): remind the officer doing a visit the morning of (7 AM) and again two
    // hours before. A visit nobody has claimed goes to every officer instead. Each reminder is claimed on the visit
    // first so it only goes out once. Works even when the event emails are off.
    try {
      const { data: visits } = await db.from('class_visits').select('*').eq('date', isoDay(Date.now()));
      let everyone: string[] | null = null;
      for (const v of visits || []) {
        const at = Date.now(), start = mtMs(v.date, v.start_time);
        if (at >= start) continue;
        const kind = !v.soon_reminded_at && at >= start - 2 * HOUR ? 'soon'
          : !v.soon_reminded_at && !v.day_reminded_at && at >= mtMs(v.date, '07:00') ? 'day' : '';
        if (!kind) continue;
        const col = kind === 'soon' ? 'soon_reminded_at' : 'day_reminded_at';
        const claim = await db.from('class_visits').update({ [col]: new Date().toISOString() }).eq('id', v.id).is(col, null).select('id');
        if (claim.error || !(claim.data || []).length) continue;
        const what = `${v.course}${v.professor ? ' (' + v.professor + ')' : ''}`, time = fmtTime(start);
        const where = `${time}${v.end_time ? ' to ' + fmtTime(mtMs(v.date, v.end_time)) : ''}${v.room ? ', ' + v.room : ''}`;
        const notes = String(v.notes || '').trim() ? `\n\nNotes: ${String(v.notes).trim()}` : '';
        let to: string[], subject: string, body: string, label = 'See class visits';
        if (v.officer) {
          to = [v.officer];
          subject = kind === 'soon' ? `In 2 hours: class visit to ${v.course}` : `Today at ${time}: class visit to ${v.course}`;
          body = `You're visiting ${what} today.\n\nWhen and where: ${where}${notes}\n\nCan't make it? Give it up in Officer tools -> Class visits so another officer can take it.`;
        } else {
          if (!everyone) { const { data: acc } = await db.from('access_list').select('email'); everyone = (acc || []).map((x) => x.email); }
          to = everyone; label = 'Claim this visit';
          subject = kind === 'soon' ? `Still open, in 2 hours: class visit to ${v.course}` : `Open class visit today: ${v.course} at ${time}`;
          body = `Nobody has claimed today's class visit to ${what} yet.\n\nWhen and where: ${where}${notes}\n\nIf you can go, claim it in Officer tools -> Class visits.`;
        }
        await tell(to, subject, body, label, `${site}/#officer/visits`, `visit-${v.id}-${kind}`);
      }
    } catch (_) { /* not set up yet (116-class-visits.sql) */ }

    // Checklist reminders (see 119-task-reminders.sql): the day before a planning-checklist task is due (from 9 AM),
    // its owner gets one message listing what's due tomorrow, grouped by event. Each task is claimed first so it's
    // only reminded once. Works even when the event emails are off.
    try {
      const nowMs = Date.now(), tomorrow = isoDay(nowMs + DAY);
      if (nowMs >= mtMs(isoDay(nowMs), '09:00')) {
        const claim = await db.from('tasks').update({ reminded_at: new Date().toISOString() }).eq('done', false).eq('due', tomorrow).is('reminded_at', null).select('id, title, owner, event_id');
        const due = claim.error ? [] : (claim.data || []);
        if (due.length) {
          const evIds = [...new Set(due.map((x) => x.event_id).filter(Boolean))];
          const { data: evs } = evIds.length ? await db.from('events').select('id, title').in('id', evIds) : { data: [] };
          const evTitle = new Map((evs || []).map((x) => [x.id, String(x.title || '')]));
          const byOwner = new Map<string, typeof due>();
          due.forEach((x) => { const o = String(x.owner || '').toLowerCase(); if (o) byOwner.set(o, [...(byOwner.get(o) || []), x]); });
          let told = 0;
          for (const [owner, list] of byOwner) {
            const groups = new Map<string, string[]>();
            list.forEach((x) => { const k = evTitle.get(x.event_id) || 'Other tasks'; groups.set(k, [...(groups.get(k) || []), String(x.title)]); });
            const lines = [...groups].map(([ev, items]) => `${ev}:\n` + items.map((i) => `- ${i}`).join('\n')).join('\n\n');
            const subject = list.length === 1 ? `Due tomorrow: ${list[0].title}` : `${list.length} checklist items are due tomorrow`;
            const body = `${list.length === 1 ? 'This checklist item is' : 'These checklist items are'} due tomorrow, ${fmtDay(nowMs + DAY)}:\n\n${lines}\n\nTick ${list.length === 1 ? 'it' : 'them'} off when ${list.length === 1 ? "it's" : "they're"} done, or change the due date if the plan has moved.`;
            if (await tell([owner], subject, body, 'Open the checklist', `${site}/#officer/plan`, `tasks-${tomorrow}`)) told++;
          }
          if (told) await db.from('change_log').insert({ who: 'automatic emails', text: `Reminded ${told} officer${told === 1 ? '' : 's'} about checklist items due tomorrow` });
        }
      }
    } catch (_) { /* not set up yet (119-task-reminders.sql) */ }

    // Volunteers (see 122-volunteers.sql): when a member gives up a volunteer spot, the officer in charge of the
    // event is told once, so they can fill it. Each cancellation is claimed first so it's only sent once.
    try {
      const claim = await db.from('volunteer_log').update({ told: true }).in('status', ['cancelled', 'late_cancel']).eq('told', false).select('event_id, email, role, status');
      const gone = claim.error ? [] : (claim.data || []);
      if (gone.length) {
        const evIds = [...new Set(gone.map((x) => x.event_id))];
        const { data: evs } = await db.from('events').select('id, title, date').in('id', evIds).gte('date', isoDay(Date.now()));
        const { data: gds } = await db.from('event_guides').select('event_id, data').in('event_id', evIds);
        const { data: ppl } = await db.from('members').select('email, first, last').in('email', gone.map((x) => x.email));
        const nameOfVol = new Map((ppl || []).map((p) => [String(p.email).toLowerCase(), `${p.first || ''} ${p.last || ''}`.trim()]));
        const lead = new Map((gds || []).map((g) => [g.event_id, String((g.data || {}).lead || '').toLowerCase()]));
        for (const ev of (evs || [])) {
          const to = lead.get(ev.id); if (!to) continue;
          const list = gone.filter((x) => x.event_id === ev.id);
          const lines = list.map((x) => `- ${nameOfVol.get(String(x.email).toLowerCase()) || x.email} gave up ${x.role}${x.status === 'late_cancel' ? ' (less than 48 hours before)' : ''}`).join('\n');
          await tell([to], `A volunteer spot reopened for ${ev.title}`, `${lines}\n\nThe spot is open again on the event page for other members to take, or you can assign an officer.`, 'Open the event', `${site}/#event/${ev.id}`, `vol-${ev.id}`);
        }
      }
    } catch (_) { /* not set up yet (122-volunteers.sql) */ }

    // Put in charge of an event (see 120-event-guides.sql): the officer is told once, with a link to the guides. The
    // guide remembers who it has told, so handing the event to someone else tells the new person. Someone who put
    // themselves in charge is marked as told by the site, and gets nothing.
    try {
      const { data: gds } = await db.from('event_guides').select('event_id, data');
      const due = (gds || []).filter((g) => { const d = g.data || {}, l = String(d.lead || '').toLowerCase(); return l && String(d.lead_told || '').toLowerCase() !== l; });
      if (due.length) {
        const { data: evs } = await db.from('events').select('id, title, date').in('id', due.map((g) => g.event_id)).gte('date', isoDay(Date.now()));
        const evOfGuide = new Map((evs || []).map((x) => [x.id, x]));
        for (const g of due) {
          const lead = String(g.data.lead).toLowerCase(), ev = evOfGuide.get(g.event_id);
          const claim = await db.from('event_guides').update({ data: { ...g.data, lead_told: lead } }).eq('event_id', g.event_id).select('event_id');
          if (claim.error || !(claim.data || []).length || !ev) continue;
          await tell([lead], `You're running ${ev.title}`, `You've been put in charge of planning "${ev.title}" on ${fmtDay(mtMs(ev.date, '12:00'))}.

Its guide lists every step with a due date, and you'll get a reminder the day before each one is due.`, 'Open the event guide', `${site}/#officer/guide/${ev.id}`, `lead-${ev.id}`);
        }
      }
    } catch (_) { /* not set up yet (120-event-guides.sql) */ }

    // Waitlists (see 62-rsvp-waitlist.sql): tell people who just got a seat. Works even when the event emails are off.
    const { data: promoted } = await db.from('waitlist').select('event_id, email').not('promoted_at', 'is', null).is('notified_at', null).limit(200);
    if (promoted?.length) {
      const { data: wevs } = await db.from('events').select('id, title, date, start_time, loc').in('id', [...new Set(promoted.map((w) => w.event_id))]);
      const evOf = new Map((wevs || []).map((e) => [e.id, e]));
      const footer = `You're getting this because you joined the waitlist for this event on the Wolverine Finance Association site.`;
      for (const w of promoted) {
        const ev = evOf.get(w.event_id);
        if (ev && !testSet.has(w.email)) {
          const start = mtMs(ev.date, ev.start_time), link = `${site}/#event/${ev.id}`;
          const subject = `You're in: ${ev.title}`;
          const body = `A seat opened up for ${ev.title}, so you're off the waitlist and RSVP'd. It's ${fmtDay(start)} at ${fmtTime(start)}${ev.loc ? ', ' + ev.loc : ''}. Can't make it anymore? Cancel your RSVP on the event page so the next person gets the seat.`;
          const reached = await sendPush(db, pushOn && hasDevice.has(w.email) ? [w.email] : [], subject, `${fmtDay(start)}, ${fmtTime(start)}`, link, `waitlist-${ev.id}`);
          if (!reached.size) await resendBatch([{ to: [w.email], subject, html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(w.email))}</p><p style="margin:0 0 12px">${escHtml(body)}</p>`, { label: 'View the event', url: link }, footer), text: `${hi(w.email)}\n\n${body}\n\nView the event: ${link}` }]);
        }
        await db.from('waitlist').update({ notified_at: new Date().toISOString() }).eq('event_id', w.event_id).eq('email', w.email);
      }
    }

    // Speaker reminders (148-speaker-nudges.sql): from 9 AM on a working day, a speaker or panelist whose due date passed
    // in the last week gets one email listing what's still missing, with the officer running the event copied. Speakers
    // who haven't sent slides (or said they aren't using any) get one gentle note after the slides date. Each is claimed
    // first so it only goes out once, and released if the email didn't send.
    try {
      const nowMs = Date.now(), today = isoDay(nowMs), since = shiftIso(today, -7);
      if (isWorkDay(today) && nowMs >= mtMs(today, '09:00')) {
        const got = await db.from('speaker_pages').select('token, event_id, person_id, due, info, headshot_path, slides_path, nudged_at, slides_nudged_at').not('due', 'is', null).lt('due', today);
        const pages = (got.error ? [] : got.data || []).filter((s) => !s.nudged_at || !s.slides_nudged_at);
        if (pages.length) {
          const ids = [...new Set(pages.map((s) => s.event_id))];
          const { data: evs } = await db.from('events').select('id, title, cat, date, is_virtual, test').in('id', ids).gt('date', today);
          const { data: gds } = await db.from('event_guides').select('event_id, data').in('event_id', ids);
          const evOf = new Map((evs || []).map((e) => [e.id, e])), guideOf = new Map((gds || []).map((g) => [g.event_id, g.data || {}]));
          const leads = [...new Set((gds || []).map((g) => String((g.data || {}).lead || '').trim().toLowerCase()).filter(Boolean))];
          const { data: lp } = leads.length ? await db.from('members').select('email, first, last').in('email', leads) : { data: [] };
          const leadOf = new Map((lp || []).map((m) => [String(m.email).toLowerCase(), m]));
          for (const s of pages) {
            const ev = evOf.get(s.event_id), g = guideOf.get(s.event_id);
            if (!ev || ev.test || !g) continue;
            const who = (Array.isArray(g.people) ? g.people : []).find((x: { id?: string }) => x && x.id === s.person_id);
            const email = String(who?.email || '').trim().toLowerCase();
            if (!who || who.status !== 'confirmed' || !/^\S+@\S+\.\S+$/.test(email) || testSet.has(email)) continue;
            const i = s.info || {}, panel = ev.cat === 'panel', virt = !!ev.is_virtual, sdue = slidesDue(ev.date, s.due);
            const missing = [!i.bio && 'Your bio', !s.headshot_path && 'Your headshot',
              !(i.needs || i.needs_none) && (virt ? 'Any accommodations you need' : 'Dietary restrictions or accommodations'),
              !i.linkedin_ok && (virt ? 'Whether we can share your LinkedIn with students' : 'Whether we can show your LinkedIn QR code'),
              (!i.photos || !i.record) && (virt ? 'Whether screenshots and recording are okay' : 'Whether photos and recording are okay'),
              !panel && !i.topic && 'Your topic'].filter(Boolean) as string[];
            const doMain = !s.nudged_at && s.due >= since && missing.length > 0;
            const doSlides = !panel && !s.slides_nudged_at && !(s.slides_path || i.slides_link || i.slides_none) && sdue < today && sdue >= since;
            if (!doMain && !doSlides) continue;
            const stamp = new Date().toISOString();
            let q = db.from('speaker_pages').update({ ...(doMain ? { nudged_at: stamp } : {}), ...(doSlides ? { slides_nudged_at: stamp } : {}) }).eq('token', s.token);
            if (doMain) q = q.is('nudged_at', null);
            if (doSlides) q = q.is('slides_nudged_at', null);
            const claim = await q.select('token');
            if (claim.error || !(claim.data || []).length) continue;
            const lead = String(g.lead || '').trim().toLowerCase(), lm = leadOf.get(lead), leadFirst = String(lm?.first || '').trim();
            const r = await resendBatch([speakerNudge({ first: String(who.first || '').trim(), email, title: String(ev.title || 'our event'), day: fmtDay(mtMs(ev.date, '12:00')),
              url: `${site}/#speaker/${s.token}`, missing: doMain ? missing : [], slides: doSlides, lead, leadFirst, leadName: `${leadFirst} ${String(lm?.last || '').trim()}`.trim(), contact: `${site}/#contact` })]);
            if (!r.ok) await db.from('speaker_pages').update({ ...(doMain ? { nudged_at: null } : {}), ...(doSlides ? { slides_nudged_at: null } : {}) }).eq('token', s.token);
            else await db.from('change_log').insert({ who: 'automatic emails', text: `Reminded ${`${who.first || ''} ${who.last || ''}`.trim() || email} about ${doMain ? "what's still missing" : 'slides'} for "${ev.title}"` });
            await new Promise((res) => setTimeout(res, 600));
          }
        }
      }
    } catch (_) { /* not set up yet (148-speaker-nudges.sql) */ }

    // Virtual events (142-virtual-events.sql). Everyone who signs up is emailed the join link, whatever their email
    // settings, since they need it to attend. Each one is recorded first, and cleared again if the email doesn't go out.
    const { data: linkRows } = await db.rpc('virtual_links_due');
    const links = ((linkRows || []) as LinkRow[]).filter((r) => !testSet.has(r.email));
    for (let i = 0; i < links.length; i += 100) {
      const chunk = links.slice(i, i + 100);
      const rec = await db.from('event_link_sent').upsert(chunk.map((r) => ({ event_id: r.event_id, email: r.email, url: r.url, sent_at: new Date().toISOString() })));
      if (rec.error) break;
      const r = await resendBatch(chunk.map((x) => linkEmail(x, site)));
      // One bad address can fail the whole batch, so try them one at a time. Any that still fail are tried again next run.
      if (!r.ok) for (const x of chunk) {
        await new Promise((res) => setTimeout(res, 600));
        const one = chunk.length > 1 ? await resendBatch([linkEmail(x, site)]) : r;
        if (!one.ok) await db.from('event_link_sent').delete().eq('event_id', x.event_id).eq('email', x.email);
      }
      await new Promise((res) => setTimeout(res, 600));
    }
    // Carpool (145-carpool.sql): requests, answers, changes, and the day-before plan. As a notification on a device if they
    // have one signed up, otherwise by email. Each is claimed first so it only goes out once, and released if it didn't send.
    const { data: rides } = await db.rpc('carpool_due');
    for (const c of (rides || []) as { id: string; event_id: string; to_email: string; subject: string; body: string }[]) {
      const { data: got } = await db.from('carpool_notes').update({ sent_at: new Date().toISOString() }).eq('id', c.id).is('sent_at', null).select('id');
      if (!got?.length || testSet.has(c.to_email)) continue;
      const link = `${site}/#event/${c.event_id}`;
      const reached = await sendPush(db, pushOn && hasDevice.has(c.to_email) ? [c.to_email] : [], c.subject, c.body, link, `carpool-${c.id}`);
      if (reached.size) continue;
      const r = await resendBatch([{ to: [c.to_email], subject: c.subject,
        html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(c.to_email))}</p><p style="margin:0 0 12px;white-space:pre-wrap">${escHtml(c.body)}</p>`, { label: 'Open the event page', url: link }, `You're getting this because you're part of a carpool on the Wolverine Finance Association site.`),
        text: `${hi(c.to_email)}\n\n${c.body}\n\nEvent page: ${link}` }]);
      if (!r.ok) await db.from('carpool_notes').update({ sent_at: null }).eq('id', c.id);
      await new Promise((res) => setTimeout(res, 600));
    }
    // Screenshots an officer didn't approve: tell the member why, and that they can send another one.
    const { data: turned } = await db.from('attendance_claims').select('event_id, email, reason, reviewed_at').eq('status', 'denied').neq('proof', '').is('told_at', null).limit(100);
    if (turned?.length) {
      const { data: tevs } = await db.from('events').select('id, title, date, end_time').in('id', [...new Set(turned.map((c) => c.event_id))]);
      const evOf = new Map((tevs || []).map((e) => [e.id, e]));
      for (const c of turned) {
        const { data: got } = await db.from('attendance_claims').update({ told_at: new Date().toISOString() }).eq('event_id', c.event_id).eq('email', c.email).eq('status', 'denied').is('told_at', null).select('email');
        const ev = evOf.get(c.event_id);
        if (!got?.length || !ev || testSet.has(c.email)) continue;
        const due = Math.max(mtMs(ev.date, ev.end_time), Date.parse(c.reviewed_at)) + 48 * HOUR, link = `${site}/#event/${ev.id}`;
        const subject = `Your screenshot for ${ev.title} wasn't approved`;
        const body = `An officer couldn't approve your screenshot for ${ev.title}.${c.reason ? `\n\nWhy: ${c.reason}` : ''}\n\nYou can send another one on the event page until ${fmtDay(due)} at ${fmtTime(due)}. It needs to show the event name and your name.`;
        const reached = await sendPush(db, pushOn && hasDevice.has(c.email) ? [c.email] : [], subject, c.reason || 'Tap to send another one.', link, `proof-no-${ev.id}`);
        if (!reached.size) await resendBatch([{ to: [c.email], subject, html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(c.email))}</p><p style="margin:0 0 12px;white-space:pre-wrap">${escHtml(body)}</p>`, { label: 'Send another screenshot', url: link }, `You're getting this because you sent a screenshot for this event on the Wolverine Finance Association site.`), text: `${hi(c.email)}\n\n${body}\n\nSend another screenshot: ${link}` }]);
      }
    }
    // Once a night: delete screenshots from past leaderboard seasons (they may show other people). Kept at least 14 days,
    // so nothing still waiting for review is lost.
    { const p = mtParts(Date.now());
      if (p.hour === 3 && p.minute < 10) {
        const { data: ls } = await db.from('settings').select('lb_since').eq('id', 1).single();
        const before = Math.min(ls?.lb_since ? Date.parse(ls.lb_since) : 0, Date.now() - 14 * DAY), box = db.storage.from('event-proofs');
        const { data: folders } = await box.list('', { limit: 1000 });
        for (const f of folders || []) {
          const { data: files } = await box.list(f.name, { limit: 1000 });
          const old = (files || []).filter((x) => Date.parse(x.updated_at || x.created_at || '') < before).map((x) => `${f.name}/${x.name}`);
          if (old.length) await box.remove(old);
        }
        // Car pictures, two weeks after the event.
        const cars = db.storage.from('carpool-cars'), { data: evFolders } = await cars.list('', { limit: 1000 });
        if (evFolders?.length) {
          const { data: evDates } = await db.from('events').select('id, date').in('id', evFolders.map((f) => f.name));
          const keep = new Set((evDates || []).filter((e) => mtMs(e.date, '23:59') > Date.now() - 14 * DAY).map((e) => e.id));
          for (const f of evDates ? evFolders.filter((x) => !keep.has(x.name)) : []) {
            const { data: files } = await cars.list(f.name, { limit: 1000 });
            if (files?.length) await cars.remove(files.map((x) => `${f.name}/${x.name}`));
          }
        }
      }
    }

    // Start-of-semester profile check (see 67-profile-reminders.sql): January 8 and August 1 at 10 AM Mountain Time (or
    // the first run after). August is early so years are moved up before the roadmap email on the 8th. Claimed in
    // profile_reminders first so it only goes out once.
    if (cfg?.profile_reminders !== false) {
      const p = mtParts(Date.now());
      const startDay = p.month === 8 ? 1 : 8;
      if ([1, 8].includes(p.month) && (p.day > startDay || (p.day === startDay && p.hour >= 10))) {
        const period = `${p.year}-${String(p.month).padStart(2, '0')}`;
        const claim = await db.from('profile_reminders').insert({ period }).select('period').single();
        if (!claim.error) {
          const season = p.month === 1 ? 'spring' : p.month === 5 ? 'summer' : 'fall';
          const link = `${site}/#account`, subject = `New semester: update your WFA profile`;
          const body = `A new ${season} semester is starting, and each part of your profile you save or confirm earns leaderboard points (up to 11). Take a minute to make sure your WFA profile is up to date, so we can match you with the right events, firms, and opportunities:\n\n- Your year in school\n- Your majors and minor\n- The finance careers you're interested in\n- Your resume, and whether to include it in the resume book we share with recruiters`;
          const to = real((members || []).map((m) => m.email));
          const reached = await sendPush(db, to.filter((e) => pushOn && hasDevice.has(e)), subject, 'Check your year, majors, career interests, and resume.', link, `profile-${period}`);
          const viaEmail = to.filter((e) => !reached.has(e) && (byEmail.get(e) || {}).email_opt_in !== false);
          const footer = `You're getting this because you're a Wolverine Finance Association member. To stop these emails, turn off club emails in My account: <a href="${link}" style="color:#185C33">${link}</a>`;
          let sent = reached.size;
          for (let i = 0; i < viaEmail.length; i += 100) {
            const chunk = viaEmail.slice(i, i + 100);
            const r = await resendBatch(chunk.map((e) => ({ to: [e], subject,
              html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(e))}</p><p style="margin:0 0 12px;white-space:pre-wrap">${escHtml(body)}</p>`, { label: 'Update my profile', url: link }, footer),
              text: `${hi(e)}\n\n${body}\n\nUpdate my profile: ${link}` })));
            if (r.ok) sent += chunk.length;
            await new Promise((res) => setTimeout(res, 600));
          }
          await db.from('profile_reminders').update({ sent }).eq('period', period);
        }
      }
    }

    // My roadmap (see roadmapEmail): what to work on this semester, by year and career interests. January 5, May 5, and
    // August 8 at 10 AM Mountain Time (or the first run after). August waits a week after the profile check. Claimed in
    // profile_reminders under its own period ('2027-01-roadmap') so it only goes out once.
    if (cfg?.roadmap_emails !== false) {
      const p = mtParts(Date.now());
      const startDay = p.month === 8 ? 8 : 5;
      if ([1, 5, 8].includes(p.month) && (p.day > startDay || (p.day === startDay && p.hour >= 10))) {
        const period = `${p.year}-${String(p.month).padStart(2, '0')}-roadmap`;
        const claim = await db.from('profile_reminders').insert({ period }).select('period').single();
        if (!claim.error) {
          const sem = p.month === 1 ? 'spring' : p.month === 5 ? 'summer' : 'fall';
          const { data: careers } = await db.from('careers').select('title, category');
          const { data: pan } = await db.from('events').select('id, title, date').eq('all_areas', true).eq('draft', false).eq('test', false).gte('date', isoDay(Date.now())).order('date').limit(1);
          const panel = pan && pan[0] ? { id: pan[0].id, title: pan[0].title, day: new Date(pan[0].date + 'T12:00:00Z').toLocaleDateString('en-US', { weekday: 'long', month: 'long', day: 'numeric', timeZone: 'UTC' }) } : null;
          const to = real((members || []).map((m) => m.email)).filter((e) => (byEmail.get(e) || {}).email_opt_in !== false);
          // What each member said they've lined up this school year (151-placements.sql). Only used for their own email.
          const { data: placed } = await db.from('member_placements').select('*').eq('cycle', p.month >= 8 ? p.year : p.year - 1);
          const placedBy = new Map((placed || []).map((x: any) => [x.email, x]));
          let sent = 0;
          for (let i = 0; i < to.length; i += 100) {
            const chunk = to.slice(i, i + 100);
            const r = await resendBatch(chunk.map((e) => { const m = roadmapEmail(byEmail.get(e) || {}, sem, site, careers || [], panel, placedBy.get(e) || {}); return { to: [e], subject: m.subject, html: m.html, text: m.text }; }));
            if (r.ok) sent += chunk.length;
            await new Promise((res) => setTimeout(res, 600));
          }
          await db.from('profile_reminders').update({ sent }).eq('period', period);
        }
      }
    }

    // Leaderboard seasons (141-season-end-dates.sql). Ends a season once its last day is over, then tells the presidents
    // who finished first. Each message is claimed in leaderboard_plan first so it only goes out once.
    const { data: over } = await db.rpc('end_due_season');
    if (over?.name) {
      const { data: offs } = await db.from('officer_profiles').select('email, tier');
      const { data: acc } = await db.from('access_list').select('email');
      const isOfficer = new Set((acc || []).map((a) => a.email)), w: string[] = over.winners || [];
      const result = !w.length ? 'Nobody earned points this season.'
        : w.length === 1 ? `${w[0]} finished first with ${over.points} points.`
        : `${w.length} members tied for first with ${over.points} points, so it goes to a raffle:\n${w.join('\n')}`;
      await tell((offs || []).filter((o) => o.tier === 'president' && isOfficer.has(o.email)).map((o) => o.email), `${over.name} leaderboard: ${w.length === 1 ? `${w[0]} won` : w.length ? 'tie for first' : 'season over'}`,
        `The ${over.name} leaderboard season is over. ${result}\n\nThe final standings are saved under Past seasons, and the new season has started.`, 'See the standings', `${site}/#leaderboard`, 'season-over');
    }
    // The last call (a week before) and the notification the day before, between 10 AM and 9 PM Mountain Time.
    if (cfg?.season_reminders !== false) {
      const today = isoDay(Date.now()), hour = mtParts(Date.now()).hour;
      const { data: plan } = await db.from('leaderboard_plan').select('ends_on, name, last_call_at, last_day_at').is('ended_at', null).gte('ends_on', today).order('ends_on').limit(1);
      const season = plan?.[0], left = season ? Math.round((Date.parse(season.ends_on) - Date.parse(today)) / DAY) : 99;
      const field = left >= 2 && left <= 7 ? 'last_call_at' : left === 1 ? 'last_day_at' : '';
      if (season && field && !season[field] && hour >= 10 && hour < 21) {
        const { data: claimed } = await db.from('leaderboard_plan').update({ [field]: new Date().toISOString() }).eq('ends_on', season.ends_on).is(field, null).select('ends_on');
        const { data: info } = claimed?.length ? await db.rpc('season_last_call', { p_ends: season.ends_on }) : { data: null };
        if (info) {
          const lastDay = fmtDay(mtMs(season.ends_on, '12:00')), link = `${site}/#leaderboard`, at = Date.now();
          const standing = new Map<string, SeasonMember>((info.members || []).map((m: SeasonMember) => [m.email, m]));
          const to = real([...standing.keys()]);
          type SeasonEvent = { title: string; date: string; start: string; points: number };
          const evs = (info.events || []) as SeasonEvent[];
          const evWays = evs.slice(0, 8).map((e) => { const t = mtMs(e.date, e.start); return { text: `${e.title} (${fmtDay(t)} at ${fmtTime(t)})`, points: e.points, exact: true }; });
          // Open surveys each member hasn't answered, with the points they'd get.
          const { data: svs } = field === 'last_call_at' ? await db.from('surveys').select('id, title, closes_at, created_by, questions').eq('status', 'open') : { data: [] };
          const svOpen: { sv: { title: string; closes_at: string | null; questions: SurveyQ[] }; done: Set<string>; rules: { points: number; deadline: string }[] }[] = [];
          for (const sv of svs || []) {
            if (testSet.has(sv.created_by) || (sv.closes_at && Date.parse(sv.closes_at) <= at)) continue;
            const { data: answered } = await db.from('survey_responses').select('email').eq('survey_id', sv.id);
            const { data: rules } = await db.from('point_rules').select('points, deadline').eq('kind', 'form').eq('survey_id', sv.id);
            svOpen.push({ sv, done: new Set((answered || []).map((r: { email: string }) => r.email)), rules: rules || [] });
          }
          const copy = (e: string) => {
            const year = String((byEmail.get(e) || {}).year || '');
            const svWays = svOpen.filter((x) => !x.done.has(e)).map((x) => ({ text: `Answer the survey "${x.sv.title}"`, points: surveyReminderCopy(x.sv, x.rules, year, true, at).most })).filter((x) => x.points > 0);
            return seasonCopy(standing.get(e)!, info.top, info.leaders, lastDay, [...evWays, ...svWays], String(st?.lb_prize || '').trim());
          };
          // Notifications, grouped by what they say (the same points and place). The day before is a notification only.
          const reached = new Set<string>(), groups = new Map<string, string[]>();
          for (const e of to.filter((x) => pushOn && hasDevice.has(x))) { const b = copy(e).push; groups.set(b, [...(groups.get(b) || []), e]); }
          const title = field === 'last_call_at' ? 'Last call for leaderboard points' : 'One day left to earn points';
          for (const [b, list] of groups) (await sendPush(db, list, title, b, link, `season-${season.ends_on}`)).forEach((e) => reached.add(e));
          if (field === 'last_call_at') {
            const viaEmail = to.filter((e) => !reached.has(e) && (byEmail.get(e) || {}).email_opt_in !== false);
            const subject = `Last call for points: the ${season.name} leaderboard ends ${lastDay}`;
            const footer = `You're getting this because you're a Wolverine Finance Association member. To stop these emails, turn off club emails in My account: <a href="${site}/#account" style="color:#185C33">${site}/#account</a>`;
            for (let i = 0; i < viaEmail.length; i += 100) {
              await resendBatch(viaEmail.slice(i, i + 100).map((e) => { const c = copy(e); return { to: [e], subject,
                html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(e))}</p>${c.html}`, { label: 'See the leaderboard', url: link }, footer),
                text: `${hi(e)}\n\n${c.text}\n\nSee the leaderboard: ${link}` }; }));
              await new Promise((res) => setTimeout(res, 600));
            }
          }
        }
      }
    }

    // Emails sent automatically in the last 24 hours, one per person (the daily limit, a safety net).
    const sentToday = async () => {
      const since = new Date(Date.now() - DAY).toISOString();
      const { data: a } = await db.from('auto_email_log').select('emails').gte('sent_at', since);
      const { data: b } = await db.from('survey_reminder_log').select('emails').gte('sent_at', since);
      const { data: c } = await db.from('job_digest_log').select('emails').gte('sent_at', since);
      return [...(a || []), ...(b || []), ...(c || [])].reduce((n: number, r: { emails: number }) => n + (r.emails || 0), 0);
    };

    // Survey reminders (see 74-survey-reminders.sql): the times an officer picked for an open survey, to members who
    // haven't answered. Each is claimed in survey_reminder_log first so it only goes out once. Works even when the event
    // emails are off, since an officer scheduled each one by hand.
    const { data: openSurveys } = await db.from('surveys').select('id, title, closes_at, created_by, questions, remind_at').eq('status', 'open');
    for (const sv of openSurveys || []) {
      const at = Date.now(), times: number[] = (sv.remind_at || []).map((t: string) => Date.parse(t));
      if (!times.length || testSet.has(sv.created_by) || (sv.closes_at && Date.parse(sv.closes_at) <= at)) continue;
      const { data: past } = await db.from('survey_reminder_log').select('remind_at').eq('survey_id', sv.id);
      const last = Math.max(0, ...(past || []).map((l: { remind_at: string }) => Date.parse(l.remind_at)));
      const due = times.filter((t) => t <= at && t >= at - STALE && t > last);
      if (!due.length) continue;
      const claim = await db.from('survey_reminder_log').insert({ survey_id: sv.id, remind_at: new Date(Math.max(...due)).toISOString() }).select('id').single();
      if (claim.error) continue;
      const finish = (row: Record<string, unknown>) => db.from('survey_reminder_log').update(row).eq('id', claim.data.id);

      const { data: answered } = await db.from('survey_responses').select('email').eq('survey_id', sv.id);
      const { data: rules } = await db.from('point_rules').select('points, deadline').eq('kind', 'form').eq('survey_id', sv.id);
      const { data: staff } = await db.from('access_list').select('email');
      const done = new Set((answered || []).map((r: { email: string }) => r.email)), unranked = new Set((staff || []).map((r: { email: string }) => r.email));
      const yearOf = (e: string) => String((byEmail.get(e) || {}).year || '');
      // Skip anyone whose year has no questions in this survey.
      const sees = (e: string) => !yearOf(e) || (sv.questions || []).some((q: SurveyQ) => !(q.years || []).length || (q.years || []).includes(yearOf(e)));
      const to = real((members || []).map((m) => m.email)).filter((e) => !done.has(e) && sees(e));
      const copy = (e: string) => surveyReminderCopy(sv, rules || [], yearOf(e), !unranked.has(e), at);
      const link = `${site}/#survey/${sv.id}`;

      // Notifications first, grouped by how many points they mention; anyone they don't reach can get the email.
      const reached = new Set<string>(), groups = new Map<number, string[]>();
      for (const e of to.filter((x) => getsPush(x, 'surveys'))) groups.set(copy(e).most, [...(groups.get(copy(e).most) || []), e]);
      for (const [most, list] of groups) {
        const got = await sendPush(db, list, `Reminder: ${sv.title}`, most ? `Earn up to ${most} leaderboard ${most === 1 ? 'point' : 'points'}.` : 'It only takes a few minutes.', link, `survey-remind-${sv.id}`);
        got.forEach((e) => reached.add(e));
      }
      const viaEmail = to.filter((e) => !reached.has(e) && (byEmail.get(e) || {}).email_opt_in !== false && choice(e, 'surveys_email'));
      if (!to.length) { await finish({ status: 'skipped', detail: 'Everyone has answered' }); continue; }
      const cap = Math.max(0, Math.min(5000, Number(cfg?.daily_cap ?? 500)));
      if (await sentToday() + viaEmail.length > cap) { await finish({ status: 'skipped', recipients: reached.size, detail: `Daily limit of ${cap} automatic emails reached` }); continue; }

      const footer = `You're getting this because you're a Wolverine Finance Association member and haven't answered this survey yet. To stop these emails, turn off club emails in My account: <a href="${site}/#account" style="color:#185C33">${site}/#account</a>`;
      let ok = 0, fail = 0, note = '';
      for (let i = 0; i < viaEmail.length; i += 100) {
        const chunk = viaEmail.slice(i, i + 100);
        const r = await resendBatch(chunk.map((e) => { const c = copy(e); return { to: [e], subject: c.subject,
          html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(e))}</p><p style="margin:0 0 12px">${escHtml(c.body)}</p>`, { label: 'Take the survey', url: link }, footer),
          text: `${hi(e)}\n\n${c.body}\n\nTake the survey: ${link}` }; }));
        if (r.ok) ok += chunk.length; else { fail += chunk.length; note = r.detail; }
        await new Promise((res) => setTimeout(res, 600));
      }
      await finish({ status: ok || reached.size || !fail ? 'sent' : 'failed', recipients: reached.size + ok, emails: ok + fail, detail: note.slice(0, 500) });
    }

    // Job openings (98-job-openings-email.sql): Mondays at 9 AM Mountain Time (or the first run after, that day).
    // Each person gets up to 12 listings that have never been emailed, picked like the newsletter's job picks.
    // Claimed in job_digest_log first so it only goes out once a week. Works even when the event emails are off.
    if (cfg?.jobs_weekly !== false) {
      const p = mtParts(Date.now()), dow = new Date(Date.UTC(p.year, p.month - 1, p.day)).getUTCDay();
      if (dow === 1 && p.hour >= 9) {
        const week = isoDay(Date.now());
        const claim = await db.from('job_digest_log').insert({ week }).select('week').single();
        if (!claim.error) {
          const finish = (row: Record<string, unknown>) => db.from('job_digest_log').update(row).eq('week', week);
          const today = isoDay(Date.now());
          // The database returns 1,000 rows at most per request, so read them in pages.
          const jobRows: unknown[] = [];
          for (let i = 0; i < 20000; i += 1000) {
            const { data: page } = await db.from('job_postings').select('id, kind, company, title, url, opens_on, closes_on, careers, states, remote, masters_only, created_at').is('mailed_at', null).neq('kind', 'employer').order('id').range(i, i + 999);
            jobRows.push(...(page || []));
            if ((page || []).length < 1000) break;
          }
          const { data: careerRows } = await db.from('careers').select('id, title');
          const { data: firmRows } = await db.from('notable_firms').select('name, kind, aliases');
          type JobRow = { id: string; kind: string; company: string; title: string; url: string; opens_on: string | null; closes_on: string | null; careers: string[]; states: string[]; remote: boolean; masters_only: boolean; created_at: string };
          const open = (jobRows as JobRow[]).filter((j) => (!j.closes_on || j.closes_on >= today) && (!j.opens_on || j.opens_on <= today));
          const careerName = new Map((careerRows || []).map((c) => [c.id, c.title]));
          const norm = (x: string) => ' ' + String(x || '').toLowerCase().replace(/&/g, ' and ').replace(/[^a-z0-9]+/g, ' ').trim() + ' ';
          const firmList = (firmRows || []).map((f) => ({ kind: f.kind as string, names: [f.name, ...(f.aliases || [])].filter(Boolean).map(norm) }));
          const firmKind = new Map<string, string>();
          const kindOf = (company: string) => { if (!firmKind.has(company)) { const c = norm(company); firmKind.set(company, (firmList.find((f) => f.names.some((n) => c.includes(n))) || { kind: '' }).kind); } return firmKind.get(company)!; };
          const bigName = (j: JobRow) => ['wall_street', 'buy_side', 'big4', 'consulting', 'big_company'].includes(kindOf(j.company));
          const utah = (j: JobRow) => (j.states || []).includes('UT') || kindOf(j.company) === 'utah';
          const kindsFor = (year: string) => year === 'Senior' ? ['full_time'] : year === 'Graduate student' ? ['full_time', 'internship']
            : ['Freshman', 'Sophomore', 'Junior'].includes(year) ? ['internship'] : ['internship', 'full_time'];
          const picksFor = (m: { year?: string; interests?: string[]; job_focus?: string }) => {
            const kinds = kindsFor(m.year || ''), likes = new Set(m.interests || []), focus = m.job_focus || 'both';
            const score = (j: JobRow) => ((likes.size && (j.careers || []).some((c) => likes.has(careerName.get(c) || '')) ? 100 : 0)
              + (kinds.length > 1 && j.kind === kinds[0] ? 40 : 0) + (({ wall_street: 25, buy_side: 25, big4: 20, consulting: 20, big_company: 18 } as Record<string, number>)[kindOf(j.company)] || 0)
              + (utah(j) ? 10 : 0) + (focus === 'big' && bigName(j) ? 60 : focus === 'utah' && utah(j) ? 60 : 0)
              // Grad students: master's-only openings in their interests, then others in their interests, then other master's-only ones.
              + (m.year === 'Graduate student' ? ((j.careers || []).some((c) => likes.has(careerName.get(c) || '')) ? 400 : 0) + (j.masters_only ? 200 : 0) : 0));
            // Master's-only openings (144-masters-only-jobs.sql) don't go to undergrads.
            const undergrad = ['Freshman', 'Sophomore', 'Junior', 'Senior'].includes(m.year || '');
            const list = open.filter((j) => kinds.includes(j.kind) && !(undergrad && j.masters_only)).map((j) => [j, score(j)] as [JobRow, number])
              .sort((a, b) => b[1] - a[1] || String(b[0].created_at).localeCompare(String(a[0].created_at)));
            // An even spread across career paths: one from each of their career interests in turn (or every career
            // path, if they have none), best-scored first, then any open spots in score order. At most 2 per company.
            const sorted = list.map(([j]) => j), careersOf = (j: JobRow) => (j.careers || []).map((c) => careerName.get(c) || '').filter(Boolean);
            const keys = likes.size ? [...likes] : [...new Set(sorted.flatMap(careersOf))];
            const buckets = keys.map((k) => sorted.filter((j) => careersOf(j).includes(k))), at = buckets.map(() => 0);
            const per: Record<string, number> = {}, out: JobRow[] = [], seen = new Set<string>();
            const take = (j: JobRow) => { const k = j.company.toLowerCase(); if (seen.has(j.id) || (per[k] || 0) >= 2) return false; per[k] = (per[k] || 0) + 1; seen.add(j.id); out.push(j); return true; };
            for (let more = true; more && out.length < 12;) {
              more = false;
              buckets.forEach((b, i) => { if (out.length >= 12) return; while (at[i] < b.length) if (take(b[at[i]++])) { more = true; break; } });
            }
            for (const j of sorted) { if (out.length >= 12) break; take(j); }
            return out;
          };
          const people = real((members || []).filter((m) => m.email_opt_in !== false).map((m) => m.email))
            .map((e) => [e, picksFor(byEmail.get(e) || {})] as [string, JobRow[]]).filter(([, l]) => l.length);
          const cap = Math.max(0, Math.min(5000, Number(cfg?.daily_cap ?? 500)));
          if (!people.length) await finish({ status: 'skipped', detail: open.length ? 'Nobody had new matches' : 'No new listings this week' });
          else if (await sentToday() + people.length > cap) await finish({ status: 'skipped', detail: `Daily limit of ${cap} automatic emails reached` });
          else {
            const subject = `WFA Job Openings - ${new Intl.DateTimeFormat('en-US', { timeZone: TZ, month: 'long', day: 'numeric' }).format(new Date())}`;
            const link = `${site}/#jobs`, KIND: Record<string, string> = { internship: 'Internship', full_time: 'Full-time' };
            const dayOf = (d: string) => fmtDay(mtMs(d, '12:00'));
            const where = (j: JobRow) => [...(j.states || []), ...(j.remote ? ['Remote'] : [])].join(', ');
            const meta = (j: JobRow) => [KIND[j.kind] || '', j.masters_only ? "Master's or higher" : '', where(j), j.closes_on ? 'Apply by ' + dayOf(j.closes_on) : ''].filter(Boolean).join(' - ');
            const chip = (x: string, c: string) => `<span style="display:inline-block;margin-left:6px;padding:1px 7px;border-radius:9px;background:${c};font-size:11px;font-weight:bold;color:#ffffff">${x}</span>`;
            const card = (j: JobRow) => `<tr><td style="padding:10px 0;border-bottom:1px solid #DCDAD5"><div style="font-weight:bold">${escHtml(j.company)}${bigName(j) ? chip('Big name', '#1a1a1a') : ''}${utah(j) ? chip('Utah', '#185C33') : ''}</div>` +
              `<div style="margin:2px 0"><a href="${escHtml(j.url)}" style="color:#185C33;font-weight:bold">${escHtml(j.title)}</a></div><div style="font-size:13px;color:#595959">${escHtml(meta(j))}</div></td></tr>`;
            const intro = 'Here are new finance openings picked for you. Many firms hire on a rolling basis, so apply early.';
            const footer = `You're getting this because you're a Wolverine Finance Association member. Change your year, career interests, and job picks in My account, or turn off club emails there: <a href="${site}/#account" style="color:#185C33">${site}/#account</a>`;
            let ok = 0, fail = 0, last = '';
            const used = new Set<string>();
            for (let i = 0; i < people.length; i += 100) {
              const chunk = people.slice(i, i + 100);
              const r = await resendBatch(chunk.map(([e, l]) => ({ to: [e], subject,
                html: htmlEmail(`<p style="margin:0 0 12px">${escHtml(hi(e))}</p><p style="margin:0 0 12px">${escHtml(intro)}</p><table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0">${l.map(card).join('')}</table>`, { label: 'See every opening', url: link }, footer),
                text: `${hi(e)}\n\n${intro}\n\n` + l.map((j) => `- ${j.company}: ${j.title} (${meta(j)})\n  ${j.url}`).join('\n') + `\n\nSee every opening: ${link}`,
                tags: [{ name: 'campaign', value: 'jobs-' + week }] })));
              if (r.ok) { ok += chunk.length; chunk.forEach(([, l]) => l.forEach((j) => used.add(j.id))); } else { fail += chunk.length; last = r.detail; }
              await new Promise((res) => setTimeout(res, 600));
            }
            const ids = [...used];
            for (let i = 0; i < ids.length; i += 100) await db.from('job_postings').update({ mailed_at: new Date().toISOString() }).in('id', ids.slice(i, i + 100)).is('mailed_at', null);
            await finish({ status: ok ? 'sent' : 'failed', recipients: ok, emails: ok + fail, jobs: ids.length, detail: fail ? `${fail} failed: ${last}`.slice(0, 500) : '' });
            if (ok) await db.from('change_log').insert({ who: 'automatic emails', text: `Sent the Job openings email (${ids.length} listings) to ${ok} ${ok === 1 ? 'person' : 'people'}` });
          }
        }
      }
    }

    if (!cfg?.enabled) return json({ ok: true, sent: 0, chat_alerts: chatAlerts, scheduling: schedNotes, note: 'Automatic emails are off.' });
    const now = Date.now();

    let used = await sentToday();
    const cap = Math.max(0, Math.min(5000, Number(cfg.daily_cap ?? 500)));

    const EV_COLS = 'id, title, cat, date, start_time, end_time, loc, descr, draft, test, reg_mode, dress_code, dress_note, qa_enabled, speakers, rsvp_closes, reg_deadline, cap, host, is_virtual, points';
    const { data: events0 } = await db.from('events').select(EV_COLS)
      .eq('draft', false).eq('test', false).neq('cat', 'officer_meeting')
      .gte('date', isoDay(now - 2 * DAY)).lte('date', isoDay(now + 8 * DAY));
    // Events further out whose sign-up closes in the next two days, for the "last day to sign up" message.
    const soonIso = new Date(now + 2 * DAY).toISOString(), nowIso = new Date(now).toISOString();
    const { data: closing1 } = await db.from('events').select(EV_COLS).eq('draft', false).eq('test', false).neq('cat', 'officer_meeting').gt('rsvp_closes', nowIso).lte('rsvp_closes', soonIso);
    const { data: closing2 } = await db.from('events').select(EV_COLS).eq('draft', false).eq('test', false).eq('cat', 'case_competition').gt('reg_deadline', nowIso).lte('reg_deadline', soonIso);
    const seenEv = new Set<string>();
    const events = [...(events0 || []), ...(closing1 || []), ...(closing2 || [])].filter((e) => { if (seenEv.has(e.id)) return false; seenEv.add(e.id); return true; });
    if (!events?.length) return json({ ok: true, sent: 0, chat_alerts: chatAlerts });
    const ids = events.map((e) => e.id);
    const { data: done } = await db.from('auto_email_log').select('event_id, kind').in('event_id', ids);
    const already = new Set((done || []).map((r) => r.event_id + '|' + r.kind));
    type Role = { phase: string; name: string; arrive: number; qty: number; duties: string; officers: string[] };
    const { data: roleRows } = await db.from('event_roles').select('event_id, roles').in('event_id', ids);
    const rolesBy = new Map<string, Role[]>((roleRows || []).map((x) => [x.event_id, (Array.isArray(x.roles) ? x.roles : []).filter((r: Role) => r && r.name)] as [string, Role[]]));
    const crewAll = [...new Set([...rolesBy.values()].flat().flatMap((r) => r.officers || []))];
    const { data: crewPeople } = crewAll.length ? await db.from('members').select('email, first, last').in('email', crewAll) : { data: [] };
    const crewName = new Map((crewPeople || []).map((p) => [p.email, `${p.first || ''} ${p.last || ''}`.trim()]));
    const nameOf = (email: string) => crewName.get(email) || email.split('@')[0];

    // People signed up for an event: RSVPs, or confirmed teammates on accepted teams for case competitions.
    async function signedUp(ev: { id: string; cat: string }) {
      if (ev.cat === 'case_competition') {
        const { data: tm } = await db.from('case_team_members').select('email, confirmed, case_teams!inner(status)').eq('event_id', ev.id).eq('confirmed', true).eq('case_teams.status', 'in');
        return (tm || []).map((x) => x.email);
      }
      const { data: rs } = await db.from('rsvps').select('email').eq('event_id', ev.id);
      return (rs || []).map((x) => x.email);
    }

    // Join links for virtual events, and who's signed up to see each one.
    const virtualIds = events.filter((e) => e.is_virtual).map((e) => e.id);
    const { data: joinRows } = virtualIds.length ? await db.from('event_links').select('event_id, url').in('event_id', virtualIds) : { data: [] };
    const joinUrl = new Map<string, string>((joinRows || []).map((x) => [x.event_id, x.url]));

    // Work out everything that's due. Each job has an email list and a notification list.
    type Job = { ev: typeof events[number]; kind: string; emailTo: string[]; pushTo: string[]; subject: string;
      html: (greeting: string, email: string) => string; text: (greeting: string, email: string) => string; push: { title: string; body: string; url: string } };
    const jobs: Job[] = [];
    for (const ev of events) {
      if (ev.reg_mode === 'link') continue;   // another organization's event: no WFA reminders or check-in (82-simpler-event-approvals.sql)
      const start = mtMs(ev.date, ev.start_time), end = mtMs(ev.date, ev.end_time);
      const link = `${site}/#event/${ev.id}`, when = `${fmtDay(start)}, ${fmtTime(start)} to ${fmtTime(end)}`;
      const footer = `You're getting this because you're a Wolverine Finance Association member or asked for reminders about this event. Members can change which emails they get in Notification settings on the site, or turn club emails off in My account: <a href="${site}/#account" style="color:#185C33">${site}/#account</a>`;
      const details = `<p style="margin:0 0 4px"><strong>${escHtml(ev.title)}</strong></p><p style="margin:0 0 4px">${escHtml(when)}</p>` +
        (ev.loc ? `<p style="margin:0 0 12px">${escHtml(ev.loc)}</p>` : '') +
        (ev.descr ? `<div style="margin:0 0 6px 18px;color:#3d4a40;white-space:pre-wrap">${escHtml(ev.descr)}</div>` : '');
      // Dress code: one line in every reminder; the day before also gets what to wear and, for bigger events, networking tips.
      const dc = DRESS[ev.dress_code || ''], dnote = String(ev.dress_note || '').trim();
      const dressShort = dc || dnote ? [dc ? dc[0] : '', dnote].filter(Boolean).join('. ') : '';
      const prepHtml = () => dressHtml() + tipsHtml();
      const tipList = (ev.is_virtual && PREP_VIRTUAL[ev.cat]) || PREP[ev.cat];
      const tipsHtml = () => { const tips = tipList;
        return tips ? `<p style="margin:16px 0 4px"><strong>Networking tips</strong></p><ul style="margin:0 0 6px;padding-left:20px">${tips.map((x) => `<li>${escHtml(x)}</li>`).join('')}</ul>` : ''; };
      const dressHtml = () => {
        let h = '';
        if (dc || dnote) h += `<p style="margin:16px 0 4px"><strong>What to wear${dc ? ': ' + escHtml(dc[0]) : ''}</strong></p>` +
          (dc ? `<p style="margin:0 0 6px">${escHtml(dc[1])}</p>` : '') +
          (dc && dc[2].length ? `<ul style="margin:0 0 6px;padding-left:20px">${dc[2].map(([w, x]) => `<li><strong>${escHtml(w)}:</strong> ${escHtml(x)}</li>`).join('')}</ul>` : '') +
          (dnote ? `<p style="margin:0 0 6px">${escHtml(dnote)}</p>` : '');
        return h;
      };
      const prepText = () => dressText() + tipsText();
      const dressText = () => (dc || dnote) ? `\n\nWHAT TO WEAR${dc ? ': ' + dc[0] + '. ' + dc[1] : ''}` + (dc ? dc[2].map(([w, x]) => `\n- ${w}: ${x}`).join('') : '') + (dnote ? `\n${dnote}` : '') : '';
      const tipsText = () => { const tips = tipList; return tips ? `\n\nNETWORKING TIPS` + tips.map((x) => `\n- ${x}`).join('') : ''; };

      // Officer roles: each officer on one gets their own email the day before (instead of the regular day-before
      // reminder), with what to do, when to arrive, and who's doing what. Roles saved later that day still go out,
      // up to 3 hours before the start.
      const roles = rolesBy.get(ev.id) || [];
      const crew = [...new Set(roles.flatMap((r) => r.officers || []))].filter((e) => !testSet.has(e));
      let crewOut = crew.length > 0 && already.has(ev.id + '|crew_1d');
      if (crew.length && !crewOut && now >= start - DAY && now < start - 3 * HOUR) {
        crewOut = true;
        const PHASES: [string, string][] = [['before', ev.is_virtual ? 'Before people join' : 'Before people arrive'], ['during', 'During the event'], ['after', 'After the event']];
        const arr = ev.is_virtual ? 'join' : 'arrive';
        const at = (r: Role) => fmtTime(start - (Number(r.arrive) || 0) * 60000);
        const early = (r: Role) => Number(r.arrive) ? `${at(r)}, ${r.arrive} minutes early` : `${at(r)}, when it starts`;
        const mine = (email: string) => roles.filter((r) => (r.officers || []).includes(email));
        const arriveBy = (email: string) => fmtTime(start - Math.max(0, ...mine(email).map((r) => Number(r.arrive) || 0)) * 60000);
        const who = (r: Role) => { const n = (r.officers || []).map(nameOf), open = Math.max(0, (Number(r.qty) || 1) - n.length);
          return [n.join(', '), open ? `${open} open` : ''].filter(Boolean).join(', '); };
        const crewHtml = PHASES.map(([p, label]) => { const l = roles.filter((r) => r.phase === p); return l.length ? `<p style="margin:10px 0 2px;color:#3d4a40"><em>${label}</em></p><ul style="margin:0 0 6px;padding-left:20px">${l.map((r) => `<li><strong>${escHtml(r.name)}</strong> (${escHtml(at(r))}): ${escHtml(who(r))}</li>`).join('')}</ul>` : ''; }).join('');
        const crewText = PHASES.map(([p, label]) => { const l = roles.filter((r) => r.phase === p); return l.length ? `\n\n${label}:` + l.map((r) => `\n- ${r.name} (${at(r)}): ${who(r)}`).join('') : ''; }).join('');
        const crewFooter = `You're getting this because you're on an officer role for this event. See or change the roles on the event page: <a href="${link}" style="color:#185C33">${link}</a>`;
        jobs.push({ ev, kind: 'crew_1d', subject: `Tomorrow: your role at ${ev.title}`, emailTo: crew, pushTo: [],
          html: (g, email) => htmlEmail(`<p style="margin:0 0 12px">${escHtml(g)}</p><p style="margin:0 0 12px">Thanks for helping with ${escHtml(ev.title)} tomorrow! Please ${arr} by <strong>${escHtml(arriveBy(email))}</strong>.</p>` +
            mine(email).map((r) => `<p style="margin:12px 0 4px"><strong>Your role: ${escHtml(r.name)}</strong> (${arr} by ${escHtml(early(r))})</p>` + (r.duties ? `<p style="margin:0 0 6px;white-space:pre-wrap">${escHtml(r.duties)}</p>` : '')).join('') +
            `<p style="margin:16px 0 4px"><strong>Who's doing what</strong></p>${crewHtml}<p style="margin:16px 0 8px"><strong>The event</strong></p>${details}${dressHtml()}`, { label: 'View the event', url: link }, crewFooter),
          text: (g, email) => `${g}\n\nThanks for helping with ${ev.title} tomorrow! Please ${arr} by ${arriveBy(email)}.` +
            mine(email).map((r) => `\n\nYOUR ROLE: ${r.name} (${arr} by ${early(r)})` + (r.duties ? `\n${r.duties}` : '')).join('') +
            `\n\nWHO'S DOING WHAT${crewText}\n\nTHE EVENT\n${when}\n${ev.loc || ''}` + dressText() + `\n\nView the event: ${link}`,
          push: { title: '', body: '', url: link } });
      }
      const crewSet = new Set(crewOut ? crew : []);

      for (const r0 of (cfg.reminders || [])) {
        const r = r0.key === '2h' ? { ...r0, key: 'same', at: '2h' } : r0;   // older settings called the day-of reminder "2h"
        if (!r.on || !['7d', '1d', 'same'].includes(r.key)) continue;
        const kind = 'remind_' + r.key;
        if (already.has(ev.id + '|' + kind) || (r.key === 'same' && already.has(ev.id + '|remind_2h'))) continue;
        let sendAt: number;
        if (r.key === '7d') sendAt = start - 7 * DAY;
        else if (r.key === '1d') sendAt = start - DAY;
        else if (r.at === '9am') { const nine = mtMs(ev.date, '09:00'); sendAt = nine < start - HOUR ? nine : start - HOUR; }
        else sendAt = start - (r.at === '1h' ? 1 : 2) * HOUR;
        if (now < sendAt || now >= start || now - sendAt > STALE) continue;
        // Case competitions: only accepted teams (unless an admin chose otherwise). Everything else: everyone, or RSVPs.
        const teamsOnly = ev.cat === 'case_competition' && cfg.case_teams_only !== false;
        const base = real(teamsOnly || r.to === 'rsvp' ? await signedUp(ev) : (members || []).map((m) => m.email));
        const phrase = r.key === '7d' ? `is coming up next week, on ${fmtDay(start)}` : r.key === '1d' ? `is tomorrow at ${fmtTime(start)}` : `starts today at ${fmtTime(start)}`;
        const subject = r.key === '7d' ? `Coming up: ${ev.title} on ${fmtDay(start)}` : r.key === '1d' ? `Tomorrow: ${ev.title}` : `Today at ${fmtTime(start)}: ${ev.title}`;
        const toEveryone = !teamsOnly && r.to !== 'rsvp';
        // When sign-ups close before the event starts, a reminder sent to everyone says so.
        const closesAt = ev.cat === 'case_competition' ? 0 : (ev.rsvp_closes ? Date.parse(ev.rsvp_closes) : 0);
        const closeNote = toEveryone && ev.reg_mode !== 'none' && closesAt && now < closesAt && closesAt < start ? ` RSVPs close ${fmtDay(closesAt)} at ${fmtTime(closesAt)}.` : '';
        const lead = (teamsOnly ? `Just a reminder that ${ev.title}, which your team is competing in, ${phrase}.`
          : toEveryone ? `${ev.title} ${phrase}.` : `Just a reminder that ${ev.title}, which you signed up for, ${phrase}.`) + closeNote;
        const label = toEveryone && ev.reg_mode !== 'none' ? 'View the event and RSVP' : 'View the event';
        // Guests who RSVP'd without an account and asked for reminders about this event.
        let guestTo: string[] = [];
        if (ev.cat !== 'case_competition') {
          const { data: gr } = await db.from('guest_rsvps').select('email, first').eq('event_id', ev.id).eq('reminders', true);
          (gr || []).forEach((g) => { if (!byEmail.has(g.email)) { guestTo.push(g.email); firstName.set(g.email, String(g.first || '').trim()); } });
          guestTo = [...new Set(guestTo)];
        }
        // Virtual events: the join link goes only to people who signed up, since this reminder can go to everyone.
        const join = ev.is_virtual ? joinUrl.get(ev.id) || '' : '', joinSet = new Set(join ? [...await signedUp(ev), ...guestTo] : []);
        const joinHtml = (email: string) => joinSet.has(email) ? `<p style="margin:0 0 12px"><strong>Join here:</strong> <a href="${escHtml(join)}" style="color:#185C33">${escHtml(join)}</a></p>` : '';
        const joinText = (email: string) => joinSet.has(email) ? `\nJoin here: ${join}` : '';
        // Day of: people whose question was starred (picked to be asked) get it back, with a heads-up that the host will call on
        // them to ask it themselves (so the speaker can see who's asking).
        const asked = new Map<string, string[]>();
        if (r.key === 'same' && ev.qa_enabled) {
          const { data: qs } = await db.from('event_questions').select('email, question, created_at').eq('event_id', ev.id).eq('starred', true).not('email', 'is', null).order('created_at');
          (qs || []).forEach((q) => { const e = String(q.email).toLowerCase(); asked.set(e, [...(asked.get(e) || []), String(q.question)]); });
        }
        const sp = Array.isArray(ev.speakers) ? ev.speakers.map((x: { name?: string }) => String(x?.name || '').trim()).filter(Boolean) : [];
        const spName = sp.length === 1 ? sp[0] : sp.length ? 'the speakers' : 'the speaker';
        const qaNote = `Your question was picked for the Q&A. The emcee will call on you to ask your question yourself, so ${spName} can see who's asking. It's a great chance to introduce yourself and make a connection, so have ${'{n}'} ready:`;
        const qaHtml = (email: string) => { const l = asked.get(email); return l ? `<div style="margin:16px 0 6px;padding:12px 14px;background:#F2F0EB;border-left:3px solid #185C33"><p style="margin:0 0 6px"><strong>Get ready to be called on</strong></p><p style="margin:0 0 6px">${escHtml(qaNote.replace('{n}', l.length === 1 ? 'it' : 'them'))}</p><ul style="margin:0;padding-left:20px">${l.map((q) => `<li style="margin:0 0 4px">${escHtml(q)}</li>`).join('')}</ul></div>` : ''; };
        const qaText = (email: string) => { const l = asked.get(email); return l ? `\n\nGET READY TO BE CALLED ON\n${qaNote.replace('{n}', l.length === 1 ? 'it' : 'them')}` + l.map((q) => `\n- ${q}`).join('') : ''; };
        const askers = real([...asked.keys()]).filter((e) => byEmail.has(e) && getsEmail(e, 'events'));
        const emailTo = [...new Set([...base.filter((e) => getsEmail(e, 'events') && !(r.key === '1d' && crewSet.has(e))), ...guestTo, ...askers])];
        jobs.push({ ev, kind, subject, emailTo, pushTo: base.filter((e) => getsPush(e, 'events')),
          html: (g, email) => htmlEmail(`<p style="margin:0 0 12px">${escHtml(g)}</p><p style="margin:0 0 16px">${escHtml(lead)}</p>${qaHtml(email)}${joinHtml(email)}${details}` +
            (r.key === '1d' ? prepHtml() : dressShort ? `<p style="margin:0 0 6px"><strong>Dress:</strong> ${escHtml(dressShort)}</p>` : ''), { label, url: link }, footer),
          text: (g, email) => `${g}\n\n${lead}${qaText(email)}\n\n${when}\n${ev.loc || ''}${joinText(email)}\n\n${ev.descr || ''}` +
            (r.key === '1d' ? prepText() : dressShort ? `\n\nDress: ${dressShort}` : '') + `\n\n${label}: ${link}`,
          push: { title: subject, body: `${fmtTime(start)}${ev.loc ? ' - ' + ev.loc : ''}`, url: link } });
      }

      // Last day to sign up: one message the morning RSVPs (or a case competition's team registration) close, to members
      // who haven't signed up yet. A closing time early in the day is announced the evening before instead.
      const closeIso = ev.cat === 'case_competition' ? ev.reg_deadline : ev.rsvp_closes;
      if (closeIso && cfg.deadline !== false && ev.reg_mode !== 'none' && !already.has(ev.id + '|deadline')) {
        const closes = Date.parse(closeIso), nine = mtMs(isoDay(closes), '09:00');
        const sendAt = closes - nine >= 3 * HOUR ? nine : closes - 15 * HOUR;
        if (closes < start && now >= sendAt && now < closes - 30 * 60000 && now - sendAt <= STALE) {
          const inSet = new Set(await signedUp(ev));
          // A full event isn't announced: there would be nothing to sign up for. (Officers on a role don't take seats.)
          let full = false;
          if (ev.cat !== 'case_competition' && Number(ev.cap) > 0) {
            const { count: taken } = await db.from('rsvps').select('email', { count: 'exact', head: true }).eq('event_id', ev.id).not('by_role', 'is', true);
            const { count: guests } = await db.from('guest_rsvps').select('email', { count: 'exact', head: true }).eq('event_id', ev.id);
            full = (taken || 0) + (guests || 0) >= Number(ev.cap);
          }
          const base = full ? [] : real((members || []).map((m) => m.email)).filter((e) => !inSet.has(e));
          const team = ev.cat === 'case_competition', dayWord = isoDay(now) === isoDay(closes) ? 'today' : 'tomorrow';
          const subject = `Last day to ${team ? 'register' : 'RSVP'}: ${ev.title}`;
          const lead = `${team ? 'Team registration' : 'RSVPs'} for ${ev.title} close${team ? 's' : ''} ${dayWord} at ${fmtTime(closes)}.`;
          const label = team ? 'View the event and register' : 'View the event and RSVP';
          if (!full) jobs.push({ ev, kind: 'deadline', subject, emailTo: base.filter((e) => getsEmail(e, 'events')), pushTo: base.filter((e) => getsPush(e, 'events')),
            html: (g) => htmlEmail(`<p style="margin:0 0 12px">${escHtml(g)}</p><p style="margin:0 0 16px">${escHtml(lead)}</p>${details}` +
              (dressShort ? `<p style="margin:0 0 6px"><strong>Dress:</strong> ${escHtml(dressShort)}</p>` : ''), { label, url: link }, footer),
            text: (g) => `${g}\n\n${lead}\n\n${when}\n${ev.loc || ''}\n\n${ev.descr || ''}` + (dressShort ? `\n\nDress: ${dressShort}` : '') + `\n\n${label}: ${link}`,
            push: { title: subject, body: `Closes ${dayWord} at ${fmtTime(closes)}`, url: link } });
        }
      }

      // Check-in is open (15 minutes before the start): a notification only, to people signed up who haven't checked in.
      const codeWhere = ev.is_virtual ? 'the code shared on the call' : 'the code on screen';
      if (pushOn && !ev.host && !already.has(ev.id + '|checkin_open')) {
        const sendAt = start - 15 * 60000;
        if (now >= sendAt && now < end) {
          const { data: att } = await db.from('attendance').select('email').eq('event_id', ev.id);
          const here = new Set((att || []).map((x) => x.email));
          const base = real(await signedUp(ev)).filter((e) => !here.has(e));
          jobs.push({ ev, kind: 'checkin_open', subject: '', emailTo: [], pushTo: base.filter((e) => getsPush(e, 'checkin')),
            html: () => '', text: () => '', push: { title: `Check-in is open: ${ev.title}`, body: `Tap to check in with ${codeWhere}.`, url: link } });
        }
      }
      // A second nudge when the event starts, to people signed up who still haven't checked in. Only after the
      // 15-minute one went out on an earlier run, so nobody gets both at once.
      if (pushOn && !ev.host && already.has(ev.id + '|checkin_open') && !already.has(ev.id + '|checkin_start') && now >= start && now < end) {
        const { data: att } = await db.from('attendance').select('email').eq('event_id', ev.id);
        const here = new Set((att || []).map((x) => x.email));
        const base = real(await signedUp(ev)).filter((e) => !here.has(e));
        jobs.push({ ev, kind: 'checkin_start', subject: '', emailTo: [], pushTo: base.filter((e) => getsPush(e, 'checkin')),
          html: () => '', text: () => '', push: { title: `Starting now: ${ev.title}`, body: `You haven't checked in yet. Tap to check in with ${codeWhere}.`, url: link } });
      }

      // A virtual event someone else hosted: 30 minutes after it ends, remind people who signed up to send their screenshot.
      if (ev.is_virtual && ev.host && !already.has(ev.id + '|proof') && now >= end + 30 * 60000 && now - end <= STALE) {
        const { data: worth } = await db.rpc('event_points_of', { p_cat: ev.cat, p_points: ev.points });
        const { data: att } = await db.from('attendance').select('email').eq('event_id', ev.id);
        const { data: sentIn } = await db.from('attendance_claims').select('email').eq('event_id', ev.id);
        const { data: offs } = await db.from('access_list').select('email');
        const skip = new Set([...(att || []), ...(sentIn || []), ...(offs || [])].map((x) => x.email));
        const base = Number(worth) > 0 ? real(await signedUp(ev)).filter((e) => !skip.has(e)) : [], due = end + 48 * HOUR;
        const body = `Did you make it to ${ev.title}? Upload the screenshot you took by ${fmtDay(due)} at ${fmtTime(due)} to get your ${worth} points. It needs to show the event name and your name.`;
        jobs.push({ ev, kind: 'proof', subject: `Send your screenshot from ${ev.title}`, emailTo: base.filter((e) => getsEmail(e, 'events')), pushTo: base.filter((e) => getsPush(e, 'events')),
          html: (g) => htmlEmail(`<p style="margin:0 0 12px">${escHtml(g)}</p><p style="margin:0 0 12px">${escHtml(body)}</p>`, { label: 'Upload my screenshot', url: link }, footer),
          text: (g) => `${g}\n\n${body}\n\nUpload my screenshot: ${link}`,
          push: { title: `Send your screenshot from ${ev.title}`, body: `Get your ${worth} points. Due ${fmtDay(due)} at ${fmtTime(due)}.`, url: link } });
      }

      if (cfg.survey && !already.has(ev.id + '|survey')) {
        const sendAt = end + 30 * 60000;
        if (now >= sendAt && now - sendAt <= STALE) {
          const { data: att } = await db.from('attendance').select('email').eq('event_id', ev.id);
          const { data: sv } = await db.from('event_surveys').select('email').eq('event_id', ev.id);
          const answered = new Set((sv || []).map((x) => x.email));
          const base = real((att || []).map((x) => x.email)).filter((e) => !answered.has(e));
          const body = `Thanks for coming to ${ev.title}! We'd love to hear what you thought. The survey is one star rating and an optional comment, it earns you 2 leaderboard points, and you can answer anonymously. It's open for 7 days.`;
          jobs.push({ ev, kind: 'survey', subject: `How was ${ev.title}?`, emailTo: base.filter((e) => getsEmail(e, 'surveys')), pushTo: base.filter((e) => getsPush(e, 'surveys')),
            html: (g) => htmlEmail(`<p style="margin:0 0 12px">${escHtml(g)}</p><p style="margin:0 0 12px">${escHtml(body)}</p><p style="margin:0 0 12px">Event: <a href="${escHtml(link)}" style="color:#185C33">${escHtml(ev.title)}</a></p>`, { label: 'Take the 1-minute survey', url: `${site}/#account` }, footer),
            text: (g) => `${g}\n\n${body}\n\nEvent: ${link}\nTake the survey: ${site}/#account`,
            push: { title: `How was ${ev.title}?`, body: 'Take the 1-minute survey for 2 leaderboard points.', url: `${site}/#account` } });
        }
      }
    }

    // Send. Claim each job in the log first (the unique key stops a second run from sending it again).
    const results: string[] = [];
    for (const j of jobs) {
      const claim = await db.from('auto_email_log').insert({ event_id: j.ev.id, kind: j.kind, recipients: j.emailTo.length, emails: 0, status: 'sending' }).select('id').single();
      if (claim.error) continue;   // already claimed by another run
      const id = claim.data.id;
      const pushed = (await sendPush(db, j.pushTo, j.push.title, j.push.body, j.push.url, `${j.kind}-${j.ev.id}`)).size;
      if (!j.emailTo.length) {
        await db.from('auto_email_log').update({ status: pushed ? 'sent' : 'skipped', detail: pushed ? `Notified ${pushed} ${pushed === 1 ? 'person' : 'people'}; no emails needed` : 'Nobody to send to' }).eq('id', id);
        continue;
      }
      if (used + j.emailTo.length > cap) { await db.from('auto_email_log').update({ status: 'skipped', detail: `Daily limit of ${cap} automatic emails reached` }).eq('id', id); continue; }
      let ok = 0, fail = 0, last = '';
      for (let i = 0; i < j.emailTo.length; i += 100) {
        const chunk = j.emailTo.slice(i, i + 100);
        const r = await resendBatch(chunk.map((email) => ({ to: [email], subject: j.subject, html: j.html(hi(email), email), text: j.text(hi(email), email), tags: [{ name: 'campaign', value: 'auto-' + id }] })));
        if (r.ok) ok += chunk.length; else { fail += chunk.length; last = r.detail; }
        await new Promise((res) => setTimeout(res, 600));   // stay under Resend's rate limit
      }
      used += ok + fail;
      const note = [pushed ? `also notified ${pushed} ${pushed === 1 ? 'person' : 'people'}` : '', fail ? `${fail} of ${ok + fail} people didn't get it: ${last}` : ''].filter(Boolean).join('; ');
      await db.from('auto_email_log').update({ status: ok ? 'sent' : 'failed', emails: ok + fail, detail: note.slice(0, 500) }).eq('id', id);
      await db.from('change_log').insert({ who: 'automatic emails', text: `Sent "${j.subject}" to ${j.emailTo.length} ${j.emailTo.length === 1 ? 'person' : 'people'}${fail ? ' (some failed)' : ''}` });
      results.push(j.kind);
    }
    return json({ ok: true, sent: results.length, chat_alerts: chatAlerts, scheduled });
  } catch (e) {
    return json({ error: e instanceof Error ? e.message : String(e) }, 500);
  }
});
