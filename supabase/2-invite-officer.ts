// Supabase Edge Function: invite-officer
// Two jobs, picked by `action` in the request body:
//   "invite" (default): creates or updates an officer/admin account with a temporary
//      password, puts them on the access list, and emails their login details.
//   "send": sends an email from the officer email builder, with recipients in BCC. A newsletter from the builder
//      includes its own designed HTML (html), which is sent as is.
//
// Needs these Edge Function secrets (Supabase -> Edge Functions -> Secrets):
//   RESEND_API_KEY   your Resend API key
//   MAIL_FROM        Wolverine Finance Association <noreply@wolverinefinanceassociation.org>
//   SITE_URL         https://wolverinefinanceassociation.org
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided automatically.
// Keep this file plain ASCII: pasting curly quotes into the editor can garble them.

import { createClient } from 'npm:@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const TIERS = ['president', 'vice_president', 'advisor', 'officer', 'honorary'];
const BRANCHES = ['', 'communications', 'operations', 'financial_applications'];

const escHtml = (s: string) => s.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!));
// Email builder formatting: **bold**, *italic*, "- " bullets, "## " headings, links. Same rules as the site.
const MD_COLORS: Record<string, string> = { green: '#275D38', gold: '#8F6E22', gray: '#5E6B60' };
function mdInline(s: string) {
  // [text](link) is set aside first, so the plain-link step below doesn't touch it.
  const links: string[] = [];
  return escHtml(s).replace(/\[([^\]]+)\]\(((?:https?:\/\/|mailto:)[^\s)]+)\)/g, (_, t, u) => { links.push(u); return '\u0001' + (links.length - 1) + '\u0002' + t + '\u0003'; })
    .replace(/\{(green|gold|gray):(.+?)\}/g, (_, c, t) => '<span style="color:' + MD_COLORS[c] + '">' + t + '</span>')
    .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>').replace(/(^|[^*])\*([^*\s][^*]*?)\*/g, '$1<em>$2</em>')
    .replace(/(https?:\/\/[^\s<]+[^\s<.,;:!?)])/g, '<a href="$1" style="color:#275D38">$1</a>')
    .replace(/\u0001(\d+)\u0002/g, (_, i) => '<a href="' + links[+i] + '" style="color:#275D38">').replace(/\u0003/g, '</a>');
}
// Lines starting with "> " are indented (used for event descriptions). Lines starting with "| " get a gold line beside them (signatures).
function mdToHtml(src: string) {
  const groups: { q: string; lines: string[] }[] = [];
  for (const raw of src.split('\n')) {
    const q = /^>\s?/.test(raw) ? 'q' : /^\|\s?/.test(raw) ? 's' : '', line = raw.replace(/^[>|]\s?/, ''), g = groups[groups.length - 1];
    if (g && g.q === q) g.lines.push(line); else groups.push({ q, lines: [line] });
  }
  return groups.map((g) => g.q === 'q' ? '<div style="margin:0 0 6px 24px">' + mdBlock(g.lines, true) + '</div>'
    : g.q === 's' ? '<div style="margin:0 0 6px;padding:2px 0 2px 12px;border-left:3px solid #B8923A">' + mdBlock(g.lines, true) + '</div>' : mdBlock(g.lines)).join('');
}
// "#"/"##" = section heading, "###" = event title (extra space above so events stand apart).
// tight = indented text such as event descriptions, with less space between its paragraphs.
function mdBlock(lines: string[], tight = false) {
  const out: string[] = [], gap = tight ? 6 : 12; let list: string[] | null = null, para: string[] = [];
  const flushP = () => { if (para.length) { out.push(`<p style="margin:0 0 ${gap}px">` + para.join('<br>') + '</p>'); para = []; } };
  const flushL = () => { if (list) { out.push('<ul style="margin:0 0 6px;padding-left:22px">' + list.join('') + '</ul>'); list = null; } };
  for (const raw of lines) {
    const line = raw.trimEnd(), b = line.match(/^\s*[-\u2022*]\s+(.*)$/), h = line.match(/^(#{1,3})\s+(.*)$/);
    if (line === '---') { flushP(); flushL(); out.push('<div style="height:22px"></div>'); }
    else if (b) { flushP(); (list = list || []).push('<li style="margin:0 0 2px">' + mdInline(b[1]) + '</li>'); }
    else if (h) { flushP(); flushL(); out.push(h[1] === '###'
      ? '<p style="margin:32px 0 6px;font-size:16px;font-weight:bold">' + mdInline(h[2]) + '</p>'
      : '<p style="margin:18px 0 8px;font-size:17px;font-weight:bold;color:#275D38">' + mdInline(h[2]) + '</p>'); }
    else if (!line.trim()) { flushP(); flushL(); }
    else { flushL(); para.push(mdInline(line)); }
  }
  flushP(); flushL(); return out.join('');
}
// Wraps plain text (or already-built HTML) in a simple branded HTML email (UVU green header).
function htmlEmail(text: string, button?: { label: string; url: string }, bodyHtml?: string) {
  const body = bodyHtml ?? escHtml(text).replace(/\n/g, '<br>');
  const btn = button
    ? `<p style="margin:24px 0"><a href="${escHtml(button.url)}" style="background:#275D38;color:#ffffff;padding:12px 22px;border-radius:6px;text-decoration:none;font-weight:bold;display:inline-block">${escHtml(button.label)}</a></p>`
    : '';
  return `<div style="font-family:Arial,Helvetica,sans-serif;width:100%;color:#0f1511">
  <div style="background:#275D38;color:#ffffff;padding:14px 20px;font-weight:bold;letter-spacing:.04em;text-align:center">WOLVERINE FINANCE ASSOCIATION</div>
  <div style="padding:20px;font-size:15px;line-height:1.55">${body}${btn}</div>
  <div style="padding:0 20px 20px;font-size:12px;color:#56655a">Wolverine Finance Association &middot; Utah Valley University</div>
</div>`;
}

// The sending address, without the display name.
// Emails have no Reply-To: a no-reply sender with a reply-to on another domain (like @uvu.edu)
// is a common phishing pattern, and university filters delete it.
const fromAddress = () => ((Deno.env.get('MAIL_FROM') || '').match(/<([^>]+)>/)?.[1] || Deno.env.get('MAIL_FROM') || '').trim();

// Up to 100 separate emails in one request (each person gets their own copy).
async function resendBatch(emails: Record<string, unknown>[]) {
  const r = await fetch('https://api.resend.com/emails/batch', {
    method: 'POST',
    headers: { Authorization: `Bearer ${Deno.env.get('RESEND_API_KEY')}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(emails.map((e) => ({ from: Deno.env.get('MAIL_FROM'), ...e }))),
  });
  return { ok: r.ok, detail: r.ok ? '' : await r.text() };
}

async function resend(payload: Record<string, unknown>) {
  const r = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${Deno.env.get('RESEND_API_KEY')}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ from: Deno.env.get('MAIL_FROM'), ...payload }),
  });
  return { ok: r.ok, detail: r.ok ? '' : await r.text() };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
      auth: { persistSession: false },
    });

    const token = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
    const { data: { user } } = await admin.auth.getUser(token);
    if (!user?.email) return json({ error: 'Your session expired. Sign in again.' }, 401);
    const caller = user.email.toLowerCase();
    const { data: me } = await admin.from('access_list').select('role').eq('email', caller).maybeSingle();
    const log = (text: string) => admin.from('change_log').insert({ who: caller, text });
    const b = await req.json();
    const site = (Deno.env.get('SITE_URL') || '').replace(/\/+$/, '');

    // ---------- Email builder ----------
    if (b.action === 'send') {
      if (me?.role !== 'admin' && me?.role !== 'officer') return json({ error: 'Only officers can send club emails.' }, 403);
      const subject = String(b.subject || '').trim(), text = String(b.text || '').trim(), md = String(b.md || '').trim();
      // The designed newsletter sends its own full HTML (made in the email builder); everything else uses the standard look.
      const html = typeof b.html === 'string' && b.html.length < 300000 ? b.html : '';
      // Which email-builder email it is (its draft id), so Resend's delivery/open/click reports can be counted for it
      // (email-events function, 91-email-stats.sql).
      const campaign = /^[A-Za-z0-9_-]{1,100}$/.test(String(b.campaign || '')) ? String(b.campaign) : '';
      const to = [...new Set((Array.isArray(b.to) ? b.to : []).map((e: unknown) => String(e).trim().toLowerCase()))]
        .filter((e) => EMAIL_RE.test(e as string)) as string[];
      if (!to.length) return json({ error: 'No valid recipients.' }, 400);
      if (to.length > 500) return json({ error: 'That is more than 500 recipients. Send to a smaller group.' }, 400);
      if (!subject || !text) return json({ error: 'Add a subject and a message.' }, 400);

      const fromAddr = fromAddress();

      let sent = 0, failed = 0, lastError = '';
      const bodyHtml = html || htmlEmail(text, undefined, md ? mdToHtml(md) : undefined);
      if (campaign) {
        // Tracked emails (from the email builder): everyone gets their own copy, 100 per request, so Resend's
        // delivered/opened/clicked reports count each person (email-events function, 91-email-stats.sql).
        const tags = [{ name: 'campaign', value: campaign }];
        for (let i = 0; i < to.length; i += 100) {
          const chunk = to.slice(i, i + 100);
          const r = await resendBatch(chunk.map((e) => ({ to: [e], subject, text, html: bodyHtml, tags })));
          if (r.ok) sent += chunk.length; else { failed += chunk.length; lastError = r.detail; }
          if (i + 100 < to.length) await new Promise((res) => setTimeout(res, 600));   // stay under Resend's rate limit
        }
      } else for (let i = 0; i < to.length; i += 45) {
        const chunk = to.slice(i, i + 45);
        const r = await resend({ to: [fromAddr], bcc: chunk, subject, text, html: bodyHtml });
        if (r.ok) sent += chunk.length; else { failed += chunk.length; lastError = r.detail; }
        if (i + 45 < to.length) await new Promise((res) => setTimeout(res, 600));   // stay under Resend's rate limit
      }
      await log(`Emailed "${subject}" to ${sent} ${sent === 1 ? 'person' : 'people'}${failed ? ` (${failed} failed)` : ''}`);
      if (!sent) return json({ error: 'The email service refused the message: ' + lastError }, 502);
      return json({ ok: true, sent, failed });
    }

    // ---------- Officer invite ----------
    // Admins can add or change anyone. Faculty advisors can add officers in any branch, and presidents can add officers
    // to their own branch. Those two can only ADD a new person: officer access (never admin), with the setup email.
    const isAdmin = me?.role === 'admin';
    let appoint: { tier: string; branch: string } | null = null;
    if (!isAdmin) {
      const no = 'Only admins, faculty advisors, and presidents can add officers.';
      if (me?.role !== 'officer') return json({ error: no }, 403);
      const { data: mine } = await admin.from('officer_profiles').select('*').eq('email', caller).maybeSingle();
      if (mine?.tier !== 'advisor' && mine?.tier !== 'president') return json({ error: no }, 403);
      // A term that has not started or is over (130-officer-terms.sql) means no officer access.
      const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Denver' }).format(new Date());
      if ((mine.term_start && mine.term_start > today) || (mine.term_end && mine.term_end < today)) return json({ error: no }, 403);
      appoint = { tier: mine.tier, branch: mine.branch || '' };
    }
    const email = String(b.email || '').trim().toLowerCase();
    const first = String(b.first || '').trim(), last = String(b.last || '').trim();
    const role = b.role === 'admin' ? 'admin' : 'officer';
    const tier = TIERS.includes(b.tier) ? b.tier : 'officer';
    const branch = BRANCHES.includes(b.branch) ? b.branch : '';
    // How they sign in the first time:
    //   invite   - account created with a random password nobody sees; email explains how to set one with a reset code
    //   password - temporary password, emailed to them
    //   manual   - temporary password the admin shares in person (no email)
    //   skip     - no account; they sign up themselves
    const MODES = ['invite', 'password', 'manual', 'skip'];
    const mode = MODES.includes(b.mode) ? b.mode : (b.password ? 'password' : 'skip');
    let password = (mode === 'password' || mode === 'manual') ? String(b.password || '') : '';
    if (!EMAIL_RE.test(email)) return json({ error: 'Enter a valid login email.' }, 400);
    if (!first || !last) return json({ error: 'Enter their first and last name.' }, 400);
    if ((mode === 'password' || mode === 'manual') && password.length < 8) return json({ error: 'Temporary password needs at least 8 characters.' }, 400);
    if (appoint) {
      if (b.role === 'admin') return json({ error: 'Only admins can make someone an admin.' }, 403);
      const ranks = appoint.tier === 'advisor' ? ['officer', 'vice_president', 'president'] : ['officer', 'vice_president'];
      if (!ranks.includes(tier)) return json({ error: appoint.tier === 'advisor' ? 'Faculty advisors can add officers, vice presidents, and presidents.' : 'Presidents can add officers and a vice president.' }, 403);
      if (!branch) return json({ error: 'Choose a branch.' }, 400);
      if (appoint.tier === 'president' && branch !== appoint.branch) return json({ error: 'Presidents can add officers to their own branch only.' }, 403);
      if (mode !== 'invite') return json({ error: 'Only admins can set a password for someone.' }, 403);
      const { data: already } = await admin.from('access_list').select('role').eq('email', email).maybeSingle();
      if (already) return json({ error: 'That person is already an officer. Only admins can change or remove an officer.' }, 403);
    }

    const acc = await admin.from('access_list').upsert({ email, role });
    if (acc.error) return json({ error: acc.error.message }, 400);

    const { data: existing } = await admin.from('members').select('id').eq('email', email).maybeSingle();
    let created = false;
    if (existing) {
      if (!appoint) await admin.from('members').update({ first, last }).eq('id', existing.id);   // only admins rename an existing member
      if (password) {
        const { error } = await admin.auth.admin.updateUserById(existing.id, { password, user_metadata: { must_change: true } });
        if (error) return json({ error: error.message }, 400);
      }
    } else if (mode !== 'skip') {
      const { error } = await admin.auth.admin.createUser({
        email, password: password || crypto.randomUUID() + 'Aa1!', email_confirm: true,
        user_metadata: { first, last, uvuid: '', majors: [], minor: '', must_change: !!password },
      });
      if (error) return json({ error: error.message }, 400);
      created = true;
    }

    const prof = await admin.from('officer_profiles').upsert({
      email, name: `${first} ${last}`, title: String(b.title || ''), tier, branch, bio: String(b.bio || ''),
      contact: String(b.contact || ''), hours: String(b.hours || ''), linkedin: String(b.linkedin || ''),
    });
    if (prof.error) return json({ error: prof.error.message }, 400);

    await log(appoint ? `Appointed ${first} ${last} (${email}) as ${tier.replace('_', ' ')}${branch ? ' in ' + branch.replace('_', ' ') : ''}` : `Gave ${email} ${role} access`);
    if (created) await log(`Created an account for ${first} ${last}`);
    else if (password) await log(`Set a temporary password for ${email}`);

    let emailed = false, warning = '';
    const sendEmail = mode === 'invite' || (mode === 'password' && b.send !== false);
    if (sendEmail) {
      const title = String(b.title || '') || (role === 'admin' ? 'an admin' : 'an officer');
      let intro: string, link: string, label: string;
      if (mode === 'invite') {
        link = `${site}/#reset`; label = 'Set up your account';
        intro = `Hi ${first},\n\nYou have been added as ${title} for the Wolverine Finance Association.\n\n` +
          `To set up your account:\n1. Open the club website and choose "Forgot your password?" on the sign-in page.\n` +
          `2. Enter this email address: ${email}\n3. We will email you a 6-digit code. Enter it and choose your password.\n\n` +
          `After that, sign in with your email and the password you chose.`;
      } else {
        link = `${site}/#signin`; label = 'Sign in';
        intro = `Hi ${first},\n\nYou have been added as ${title} for the Wolverine Finance Association.\n\n` +
          `Login email: ${email}\nTemporary password: ${password}\n\n` +
          `The first time you sign in, you will choose your own password.`;
      }
      const r = await resend({
        to: [email], subject: `You've been added to the Wolverine Finance Association officer team`,
        text: `${intro}\n\n${label}: ${link}`,
        html: htmlEmail(intro, { label, url: link }),
      });
      if (r.ok) { emailed = true; await log(mode === 'invite' ? `Emailed setup instructions to ${email}` : `Emailed login details to ${email}`); }
      else warning = 'Saved, but the email did not send: ' + r.detail;
    }
    return json({ ok: true, created, emailed, warning });
  } catch (e) {
    return json({ error: e instanceof Error ? e.message : String(e) }, 400);
  }
});
