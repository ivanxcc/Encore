// Who may use this Encore Cloud. Its owner (the OWNER_EMAILS secret: one or more Stremio addresses)
// approves accounts; until that is set, any Stremio account may use it, as before, and is remembered
// as approved, so turning approval on shuts no one out.
//
//   approved  everything
//   pending   signed in, waiting for the owner. Their app works on the device meanwhile; they can still
//             accept a household someone shares with them and sign in their TV.
//   paused    nothing for now; their data and activity stay
//   removed   nothing but erasing their own data
//
// An account is also approved by a voucher: the owner's relay (Encore Web) signs one for each person let
// in there, so an invitation to the web is an invitation to the apps too.

const PENDING_LIMIT = 200;          // strangers' requests kept at once
const HOME_TTL = 30 * 86400;
const TOUCH = 600;                  // seconds between "last seen" updates

export const owners = (env) => new Set(String(env.OWNER_EMAILS || "").toLowerCase().split(/[\s,;]+/).filter(Boolean));
export const approvalOn = (env) => owners(env).size > 0;

const address = (user) => String(user.email || "").trim().toLowerCase() || `id:${user.id}`;

/** The account's member row, made on its first visit. */
export async function memberFor(env, user, now) {
  const email = address(user);
  const owner = owners(env).has(email);
  // By account first (an address can change), or by address (approved before their first visit). If
  // both exist, the owner's latest decision counts.
  const find = () => env.DB.prepare("SELECT * FROM members WHERE user_id = ? OR email = ? ORDER BY status_at DESC, id LIMIT 1").bind(user.id, email).first();
  let row = await find();
  if (!row) {
    const status = owner || !approvalOn(env) ? "approved" : "pending";
    if (status === "pending") {
      const waiting = await env.DB.prepare("SELECT COUNT(*) AS n FROM members WHERE status = 'pending'").first();
      if (waiting.n >= PENDING_LIMIT) return { id: 0, email, status, owner: false };
    }
    await env.DB.prepare("INSERT OR IGNORE INTO members (email, user_id, status, source, created_at, status_at, seen_at) VALUES (?, ?, ?, ?, ?, ?, ?)")
      .bind(email, user.id, status, owner ? "owner" : status === "approved" ? "open" : "request", now, now, now).run();
    row = await find();
  } else if (row.user_id !== user.id || row.email !== email) {
    // OR IGNORE: if another row already holds the address or the account, this one stays as it is.
    await env.DB.prepare("UPDATE OR IGNORE members SET user_id = ?, email = ? WHERE id = ?").bind(user.id, email, row.id).run();
  }
  return { ...row, status: owner ? "approved" : row.status, owner };
}

/** Why an account may not go on, for the app to show; null when it may. */
export function refusal(member) {
  if (member.status === "approved") return null;
  if (member.status === "paused") return { error: "The owner of this Encore Cloud has paused your access. Everything stays on this device.", paused: true };
  return member.status === "pending"
    ? { error: "Your account is waiting for the owner of this Encore Cloud to approve it. Everything keeps working on this device meanwhile.", pending: true }
    : { error: "The owner of this Encore Cloud has turned off access for this account.", removed: true };
}

/** "Apple TV; 0.2.0 (35)" from the X-Encore-Client header; older apps only say which build they are. */
export function clientOf(request) {
  const header = (request.headers.get("x-encore-client") || "").slice(0, 80);
  if (header) {
    const [device, version] = header.split(";").map((s) => s.trim());
    return { device: device.slice(0, 40), version: version || null };
  }
  const old = (request.headers.get("user-agent") || "").match(/^Encore\/(\S{1,20}) CFNetwork/);
  return old ? { device: "Encore app (older version)", version: `build ${old[1]}` } : null;
}

/** Notes that an approved account was here: when, on which device, from which network. */
export async function touch(request, env, member, now) {
  const work = [];
  if (now - (member.seen_at || 0) > TOUCH) work.push(env.DB.prepare("UPDATE members SET seen_at = ? WHERE id = ?").bind(now, member.id));
  const client = clientOf(request);
  if (client?.device) {
    work.push(env.DB.prepare(`INSERT INTO devices (member_id, device, version, seen_at) VALUES (?, ?, ?, ?)
      ON CONFLICT (member_id, device) DO UPDATE SET version = excluded.version, seen_at = excluded.seen_at WHERE excluded.seen_at - seen_at > ${TOUCH}`)
      .bind(member.id, client.device, client.version, now));
  }
  const home = await homeHash(request, env);
  if (home) {
    work.push(env.DB.prepare(`INSERT INTO homes (hash, seen_at) VALUES (?, ?)
      ON CONFLICT (hash) DO UPDATE SET seen_at = excluded.seen_at WHERE excluded.seen_at - seen_at > 86400`).bind(home, now));
  }
  if (work.length) await env.DB.batch(work);
}

/** A request that names no account, from a network an approved account uses. */
export async function fromKnownHome(request, env, now) {
  const home = await homeHash(request, env);
  return !!home && !!(await env.DB.prepare("SELECT 1 AS yes FROM homes WHERE hash = ? AND seen_at > ?").bind(home, now - HOME_TTL).first());
}

async function homeHash(request, env) {
  const ip = network(request.headers.get("cf-connecting-ip") || "");
  if (!ip) return null;
  let salt = await setting(env, "salt");
  if (!salt) {
    const made = [...crypto.getRandomValues(new Uint8Array(24))].map((b) => b.toString(16).padStart(2, "0")).join("");
    await env.DB.prepare("INSERT OR IGNORE INTO config (key, value) VALUES ('salt', ?)").bind(made).run();
    salt = await setting(env, "salt");
  }
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(salt + "|" + ip));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** A home's devices share an IPv4 address, but only the first half of an IPv6 one. */
export function network(ip) {
  if (!ip.includes(":")) return ip;
  const [head, tail] = ip.split("::");
  const first = head ? head.split(":") : [];
  const last = tail ? tail.split(":") : [];
  const all = tail === undefined ? first : [...first, ...Array(Math.max(0, 8 - first.length - last.length)).fill("0"), ...last];
  return all.slice(0, 4).map((g) => parseInt(g, 16).toString(16)).join(":") + "::/64";
}

export async function setting(env, key) {
  const row = await env.DB.prepare("SELECT value FROM config WHERE key = ?").bind(key).first();
  return row ? row.value : null;
}

export const saveSetting = (env, key, value) =>
  env.DB.prepare("INSERT INTO config (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value").bind(key, value).run();

// MARK: Vouchers from the owner's relay

const bytes = (text) => Uint8Array.from(atob(String(text).replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

/** The owner's web app says which key their relay signs with: one per address, so a new key replaces the old. */
export async function trustRelay(env, host, key) {
  try { if (bytes(key).length !== 32) return false; } catch { return false; }
  if (typeof host !== "string" || !host || host.length > 200) return false;
  const known = JSON.parse((await setting(env, "relays")) || "{}");
  if (known[host] !== key) await saveSetting(env, "relays", JSON.stringify({ ...known, [host]: key }));
  return true;
}

/** "payload.signature" -> { email, name, since } if a trusted relay signed it and it hasn't run out. */
async function readVoucher(env, voucher, now) {
  const [payload, signature] = String(voucher || "").split(".");
  if (!payload || !signature) return null;
  try {
    for (const key of Object.values(JSON.parse((await setting(env, "relays")) || "{}"))) {
      const imported = await crypto.subtle.importKey("raw", bytes(key), { name: "Ed25519" }, false, ["verify"]);
      if (!(await crypto.subtle.verify({ name: "Ed25519" }, imported, bytes(signature), new TextEncoder().encode(payload)))) continue;
      const v = JSON.parse(new TextDecoder().decode(bytes(payload)));
      return v.exp > now ? v : null;
    }
  } catch {}
  return null;
}

/** Approves the account a voucher is for. Someone paused stays paused, and someone removed stays removed
 * unless they were invited again since. */
export async function redeemVoucher(env, member, voucher, now) {
  const v = await readVoucher(env, voucher, now);
  if (!v || String(v.email).toLowerCase() !== member.email) return member;
  if (member.status !== "pending" && !(member.status === "removed" && v.since > member.status_at)) return member;
  const name = v.name ? String(v.name).slice(0, 60) : null;
  await env.DB.prepare(`INSERT INTO members (email, status, source, name, created_at, status_at) VALUES (?, 'approved', 'web', ?, ?, ?)
    ON CONFLICT (email) DO UPDATE SET status = 'approved', source = 'web', status_at = excluded.status_at, name = COALESCE(name, excluded.name)`)
    .bind(member.email, name, now, now).run();
  return { ...member, status: "approved" };
}
