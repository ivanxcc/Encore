// What the apps report about their plays, and the owner's view of it: the same picture Encore Web's
// Admin page has of the web, so the two can be shown together.

import { approvalOn, owners, saveSetting, setting } from "./members.js";

const KEEP_DAYS = 90;
const LIVE = 150;                   // the apps report once a minute while playing

const text = (value, max) => (typeof value === "string" && value.trim() ? value.trim().slice(0, max) : null);
const count = (value, max) => (Number.isFinite(value) && value > 0 ? Math.min(value, max) : 0);

/** One report: { play: { id, title, …, watched, ended? } }. Each carries the whole play so far, so a lost
 * one costs nothing. */
export async function saveReport(env, member, device, body, now) {
  const p = body && body.play;
  const id = p && text(p.id, 40), title = p && text(p.title, 200);
  if (!id || !title) return false;
  const watched = count(p.watched, 86400);
  await env.DB.prepare(`INSERT INTO plays (member_id, id, title, episode, type, meta_id, profile, quality, source, mode, device, at, updated, ended,
      start_ms, watched, stalls, errors, switches, problem) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT (member_id, id) DO UPDATE SET updated = excluded.updated, ended = MAX(ended, excluded.ended),
      quality = COALESCE(excluded.quality, quality), source = COALESCE(excluded.source, source), mode = COALESCE(excluded.mode, mode),
      start_ms = CASE WHEN start_ms > 0 THEN start_ms ELSE excluded.start_ms END, watched = MAX(watched, excluded.watched),
      stalls = MAX(stalls, excluded.stalls), errors = MAX(errors, excluded.errors), switches = MAX(switches, excluded.switches),
      problem = COALESCE(excluded.problem, problem)`)
    .bind(member.id, id, title, text(p.episode, 200), text(p.type, 20), text(p.metaId, 100), text(p.profile, 60), text(p.quality, 20),
      text(p.source, 200), text(p.mode, 20), device, Math.floor(now - watched), now, p.ended ? now : 0, Math.round(count(p.startMs, 600_000)), watched,
      Math.round(count(p.stalls, 9999)), Math.round(count(p.errors, 9999)), Math.round(count(p.switches, 9999)), text(p.problem, 200)).run();
  await prune(env, now);
  return true;
}

/** Once a day: old plays become monthly totals, and what is no longer needed goes. */
async function prune(env, now) {
  if (now - Number((await setting(env, "pruned")) || 0) < 86400) return;
  await saveSetting(env, "pruned", String(now));
  const cutoff = now - KEEP_DAYS * 86400;
  await env.DB.batch([
    env.DB.prepare(`INSERT INTO play_totals (member_id, month, plays, seconds)
      SELECT member_id, strftime('%Y-%m', at, 'unixepoch'), COUNT(*), SUM(watched) FROM plays WHERE at < ? GROUP BY 1, 2
      ON CONFLICT (member_id, month) DO UPDATE SET plays = plays + excluded.plays, seconds = seconds + excluded.seconds`).bind(cutoff),
    env.DB.prepare("DELETE FROM plays WHERE at < ?").bind(cutoff),
    env.DB.prepare("DELETE FROM homes WHERE seen_at < ?").bind(now - 30 * 86400),
    env.DB.prepare("DELETE FROM sessions WHERE expires_at < ?").bind(now - 30 * 86400),
    env.DB.prepare("DELETE FROM members WHERE status = 'pending' AND source = 'request' AND seen_at < ? AND status_at < ?").bind(now - 60 * 86400, now - 60 * 86400),
  ]);
}

// MARK: The owner's view

const shape = (p) => ({
  id: p.id, who: p.email, name: p.name || undefined, profile: p.profile || undefined, title: p.title, episode: p.episode || undefined,
  type: p.type || undefined, metaId: p.meta_id || undefined, quality: p.quality || undefined, source: p.source || undefined, mode: p.mode || undefined,
  device: p.device || undefined, at: p.at, updated: p.updated, ended: p.ended || undefined, startMs: p.start_ms || undefined, watched: p.watched,
  stalls: p.stalls, errors: p.errors, switches: p.switches || undefined, problem: p.problem || undefined,
});

const all = async (statement) => (await statement.all()).results;

export async function adminOverview(env, now) {
  const joined = "SELECT p.*, m.email, m.name FROM plays p JOIN members m ON m.id = p.member_id";
  const live = await all(env.DB.prepare(`${joined} WHERE p.ended = 0 AND p.updated > ? ORDER BY p.at DESC LIMIT 50`).bind(now - LIVE));
  const problems = await all(env.DB.prepare(`${joined} WHERE p.problem IS NOT NULL AND p.updated > ? ORDER BY p.updated DESC LIMIT 15`).bind(now - 7 * 86400));
  const waiting = await env.DB.prepare("SELECT COUNT(*) AS n FROM members WHERE status = 'pending'").first();
  return {
    approvalOn: approvalOn(env), waiting: waiting.n, live: live.map(shape),
    problems: problems.map((p) => ({ at: p.updated, who: p.name || p.email, what: `${p.title}: ${p.problem}` })),
  };
}

export async function adminPeople(env, now) {
  const rows = await all(env.DB.prepare(`SELECT m.*,
      (SELECT COUNT(*) FROM plays p WHERE p.member_id = m.id AND p.ended = 0 AND p.updated > ?) AS watching,
      (SELECT GROUP_CONCAT(device, ', ') FROM devices d WHERE d.member_id = m.id) AS devices
    FROM members m ORDER BY m.status_at DESC LIMIT 1000`).bind(now - LIVE));
  const mine = owners(env);
  return rows.map((m) => ({
    email: m.email, name: m.name || undefined, status: mine.has(m.email) ? "approved" : m.status, source: m.source, owner: mine.has(m.email),
    since: m.created_at, lastSeen: m.seen_at || undefined, watching: m.watching, devices: m.devices || undefined,
  }));
}

export async function adminPerson(env, email, now) {
  const m = await env.DB.prepare("SELECT * FROM members WHERE email = ?").bind(email).first();
  if (!m) return null;
  const recent = await all(env.DB.prepare("SELECT * FROM plays WHERE member_id = ? ORDER BY at DESC LIMIT 2000").bind(m.id));
  const totals = await all(env.DB.prepare("SELECT * FROM play_totals WHERE member_id = ?").bind(m.id));
  const devices = await all(env.DB.prepare("SELECT * FROM devices WHERE member_id = ? ORDER BY seen_at DESC LIMIT 20").bind(m.id));
  const home = m.user_id && await env.DB.prepare("SELECT doc FROM households WHERE owner_id = ?").bind(m.user_id).first();
  let profiles = [];
  try {
    profiles = (JSON.parse(home.doc).profiles || []).slice(0, 20)
      .map((p) => ({ name: String(p.name || ""), avatar: p.avatar, kids: !!p.isKids, pin: !!p.pinHash }));
  } catch {}
  const months = Object.fromEntries(totals.map((t) => [t.month, { plays: t.plays, seconds: t.seconds }]));
  for (const p of recent) {
    const month = new Date(p.at * 1000).toISOString().slice(0, 7);
    months[month] = { plays: (months[month]?.plays || 0) + 1, seconds: (months[month]?.seconds || 0) + p.watched };
  }
  const owner = owners(env).has(m.email);
  return {
    email: m.email, name: m.name || undefined, status: owner ? "approved" : m.status, source: m.source, owner, since: m.created_at, lastSeen: m.seen_at || undefined,
    profiles, devices: devices.map((d) => ({ device: d.device, version: d.version || undefined, seen: d.seen_at })),
    plays: recent.slice(0, 300).map((p) => shape({ ...p, email: m.email, name: m.name })), summary: summarize(recent, now), months,
  };
}

function summarize(plays, now) {
  const within = (days) => plays.filter((p) => now - p.at < days * 86400);
  const hours = (list) => list.reduce((n, p) => n + p.watched, 0) / 3600;
  const sum = (list, key) => list.reduce((n, p) => n + p[key], 0);
  const week = within(7), month = within(30);
  const starts = month.map((p) => p.start_ms).filter(Boolean).sort((a, b) => a - b);
  return {
    plays7: week.length, hours7: hours(week), plays30: month.length, hours30: hours(month), startMs: starts[Math.floor(starts.length / 2)] || 0,
    stallsPerHour: hours(month) > 0.05 ? sum(month, "stalls") / hours(month) : 0, errors30: sum(month, "errors"), converted30: 0,
  };
}

const EMAIL = /^(id:\S+|[^\s@]+@[^\s@]+)$/;

/** Approves, declines, or names someone; adds them if they haven't been here yet. */
export async function changePerson(env, email, change, now) {
  if (!EMAIL.test(email) || email.length > 200) return { status: 400, body: { error: "That isn't an email address." } };
  if (change.status !== undefined && !["approved", "paused", "removed"].includes(change.status)) return { status: 400, body: { error: "Unknown status." } };
  if (change.status && change.status !== "approved" && owners(env).has(email)) return { status: 400, body: { error: "The owner always has access." } };
  const row = await env.DB.prepare("SELECT id, status FROM members WHERE email = ?").bind(email).first();
  const name = typeof change.name === "string" ? change.name.trim().slice(0, 60) || null : undefined;
  if (!row) {
    if (change.status !== "approved") return { status: 404, body: { error: "No one by that address." } };
    await env.DB.prepare("INSERT INTO members (email, status, source, name, created_at, status_at) VALUES (?, 'approved', 'owner', ?, ?, ?)")
      .bind(email, name || null, now, now).run();
    return { status: 200, body: { ok: true } };
  }
  const work = [];
  if (name !== undefined) work.push(env.DB.prepare("UPDATE members SET name = ? WHERE id = ?").bind(name, row.id));
  if (change.status && change.status !== row.status) work.push(env.DB.prepare("UPDATE members SET status = ?, status_at = ? WHERE id = ?").bind(change.status, now, row.id));
  if (change.status === "removed") {
    // Their activity goes. Their household stays, so approving them again brings their profiles back.
    for (const table of ["plays", "play_totals", "devices"]) work.push(env.DB.prepare(`DELETE FROM ${table} WHERE member_id = ?`).bind(row.id));
  }
  if (work.length) await env.DB.batch(work);
  return { status: 200, body: { ok: true } };
}
