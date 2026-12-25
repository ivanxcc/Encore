// Who may use the cloud, moving to approval without shutting anyone out, and what the apps report.
import { test } from "node:test";
import assert from "node:assert/strict";
import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { handle } from "../src/index.js";
import { network } from "../src/members.js";

const migration = (name) => readFileSync(new URL(`../migrations/${name}`, import.meta.url), "utf8");
const USERS = { ivan: "Owner@example.com", sis: "sis@example.com", new: "new@example.com" };

/** `before(db)` runs on the database as it was before this version. */
function world({ owner = "owner@example.com", before } = {}) {
  const db = new DatabaseSync(":memory:");
  for (const f of ["0001_init.sql", "0002_directory.sql"]) db.exec(migration(f));
  before?.(db);
  db.exec(migration("0003_members.sql"));
  const DB = {
    async batch(list) { for (const s of list) await s.run(); },
    prepare(sql) {
      let params = [];
      const s = {
        bind(...v) { assert.ok(!v.includes(undefined), "D1 refuses undefined: " + sql); params = v; return s; },
        async first() { return db.prepare(sql).get(...params) ?? null; },
        async all() { return { results: db.prepare(sql).all(...params) }; },
        async run() { return { meta: { changes: Number(db.prepare(sql).run(...params).changes) } }; },
      };
      return s;
    },
  };
  const w = { db, env: { DB, OWNER_EMAILS: owner, TMDB_API_KEY: "k" }, clock: 1_800_000_000, stremio: "up" };
  const deps = {
    now: () => w.clock,
    fetchStremio: async (_u, init) => {
      if (w.stremio === "down") return new Response("oops", { status: 503 });
      const key = JSON.parse(init.body).authKey;
      return new Response(JSON.stringify(USERS[key] ? { result: { _id: "u-" + key, email: USERS[key] } } : { error: {} }));
    },
    fetchTMDB: async () => new Response(JSON.stringify({ results: [] })),
    cache: { async match() {}, async put() {} },
  };
  w.call = async (method, path, key, body, headers = {}) => {
    const r = await handle(new Request("https://c.test" + path, { method, body: body && JSON.stringify(body), headers: { ...(key ? { authorization: "Stremio " + key } : {}), ...headers } }), w.env, deps);
    return { status: r.status, body: await r.json() };
  };
  w.approve = (email, status = "approved") => w.call("PATCH", "/v1/admin/people/" + encodeURIComponent(email), "ivan", { status });
  return w;
}
const doc = { baseVersion: 0, doc: { name: "Home", profiles: [{ name: "Mum", isKids: false }] } };

test("everyone with a household or a list of households from before keeps access", async () => {
  const w = world({
    before: (db) => {
      db.exec("INSERT INTO households VALUES ('u-sis', 'Sis@Example.com', '{}', 3, 100)");
      db.exec("INSERT INTO households VALUES ('u-odd', NULL, '{}', 1, 100)");
      db.exec("INSERT INTO directories VALUES ('u-new', '{}', 1, 100)");
    },
  });
  assert.equal((await w.call("GET", "/v1/household", "sis")).status, 200);
  assert.equal((await w.call("GET", "/v1/directory", "new")).status, 200);
  assert.equal((await w.call("GET", "/v1/me", "new")).body.status, "approved");
  assert.equal(w.db.prepare("SELECT COUNT(*) n FROM members").get().n, 3);
  assert.equal(w.db.prepare("SELECT email FROM members WHERE user_id = 'u-new'").get().email, "new@example.com");
});

test("two old accounts with one address both keep access", async () => {
  const w = world({ before: (db) => db.exec("INSERT INTO households VALUES ('u-sis', 'sis@example.com', '{}', 3, 100), ('u-old', 'sis@example.com', '{}', 3, 50)") });
  assert.deepEqual(w.db.prepare("SELECT status FROM members").all().map((r) => r.status), ["approved", "approved"]);
  assert.equal((await w.call("GET", "/v1/household", "sis")).status, 200);
});

test("until an owner is set everyone may use it, and keeps access once one is", async () => {
  const w = world({ owner: "" });
  assert.equal((await w.call("PUT", "/v1/household", "sis", doc)).status, 200);
  assert.equal((await w.call("GET", "/v1/trending")).status, 200);
  const refused = await w.call("GET", "/v1/admin/people", "ivan");
  assert.deepEqual([refused.status, refused.body.approvalOn], [403, false]);
  w.env.OWNER_EMAILS = "owner@example.com";
  assert.equal((await w.call("GET", "/v1/household", "sis")).status, 200);
  assert.equal((await w.call("GET", "/v1/household", "new")).status, 403);
});

test("someone new waits, can still use what others share, and gets in when approved", async () => {
  const w = world();
  const waiting = await w.call("PUT", "/v1/household", "new", doc);
  assert.deepEqual([waiting.status, waiting.body.pending], [403, true]);
  const share = await w.call("POST", "/v1/share", "ivan", { name: "Home" });
  assert.equal((await w.call("POST", "/v1/share/redeem", "new", { code: share.body.code })).status, 200);
  const tv = await w.call("POST", "/v1/pair/start");
  assert.equal((await w.call("POST", "/v1/pair/approve", "new", { code: tv.body.code })).status, 200);
  assert.equal((await w.call("GET", "/v1/admin/overview", "ivan")).body.waiting, 1);
  assert.equal((await w.approve("new@example.com")).status, 200);
  assert.equal((await w.call("PUT", "/v1/household", "new", doc)).status, 200);
  assert.equal((await w.call("GET", "/v1/admin/overview", "ivan")).body.waiting, 0);
});

test("the owner always gets in, whatever the list says, and can't be removed or paused", async () => {
  const w = world();
  await w.call("GET", "/v1/me", "ivan");
  w.db.exec("UPDATE members SET status = 'removed'");
  assert.deepEqual((await w.call("GET", "/v1/me", "ivan")).body, { status: "approved", owner: true });
  for (const s of ["removed", "paused"]) assert.equal((await w.approve("owner@example.com", s)).status, 400);
});

test("only the owner manages people", async () => {
  const w = world();
  await w.approve("sis@example.com");
  assert.equal((await w.call("GET", "/v1/admin/people", "sis")).status, 403);
  assert.equal((await w.call("PATCH", "/v1/admin/people/new%40example.com", "sis", { status: "approved" })).status, 403);
  assert.equal((await w.call("GET", "/v1/admin/people")).status, 401);
  assert.equal((await w.approve("not an address")).status, 400);
});

test("someone can be approved before their first visit; removed keeps their profiles; paused keeps their activity too", async () => {
  const w = world();
  await w.approve("sis@example.com");
  assert.equal((await w.call("PUT", "/v1/household", "sis", doc)).status, 200);
  await w.call("POST", "/v1/report", "sis", { play: { id: "a", title: "Dune", watched: 60 } });
  await w.approve("sis@example.com", "paused");
  assert.equal((await w.call("GET", "/v1/household", "sis")).body.paused, true);
  await w.approve("sis@example.com");
  assert.equal((await w.call("GET", "/v1/admin/people/sis%40example.com", "ivan")).body.plays.length, 1);
  await w.approve("sis@example.com", "removed");
  assert.equal((await w.call("GET", "/v1/household", "sis")).body.removed, true);
  assert.equal((await w.call("GET", "/v1/admin/people/sis%40example.com", "ivan")).body.plays.length, 0);
  await w.approve("sis@example.com");
  assert.equal((await w.call("GET", "/v1/household", "sis")).body.version, 1);
});

test("Stremio being down signs no one out", async () => {
  const w = world();
  await w.call("PUT", "/v1/household", "ivan", doc);
  w.clock += 86400; w.stremio = "down";
  assert.equal((await w.call("GET", "/v1/household", "ivan")).status, 200);
  assert.equal((await w.call("GET", "/v1/household", "sis")).status, 500);   // never seen: an error, not "signed out"
  w.clock += 8 * 86400;
  assert.equal((await w.call("GET", "/v1/household", "ivan")).status, 500);
});

test("artwork is for approved accounts, and older apps on a network one uses", async () => {
  const w = world();
  const from = (ip) => ({ "cf-connecting-ip": ip });
  assert.equal((await w.call("GET", "/v1/trending", null, null, from("203.0.113.9"))).status, 401);
  assert.equal((await w.call("GET", "/v1/trending", "new", null, from("203.0.113.9"))).status, 401);
  assert.equal((await w.call("GET", "/v1/trending", "ivan", null, from("203.0.113.9"))).status, 200);
  assert.equal((await w.call("GET", "/v1/trending", null, null, from("203.0.113.9"))).status, 200);
  await w.call("GET", "/v1/me", "ivan", null, from("2001:db8:1:2:aaaa::1"));
  await w.call("GET", "/v1/trending", "ivan", null, from("2001:db8:1:2:aaaa::1"));
  assert.equal((await w.call("GET", "/v1/trending", null, null, from("2001:db8:1:2:bbbb::7"))).status, 200);
  assert.equal((await w.call("GET", "/v1/trending", null, null, from("2001:db8:1:3::1"))).status, 401);
  assert.ok(!JSON.stringify(w.db.prepare("SELECT * FROM homes").all()).includes("203.0.113"));
  w.clock += 31 * 86400;
  assert.equal((await w.call("GET", "/v1/trending", null, null, from("203.0.113.9"))).status, 401);
  assert.equal(network("2001:db8::1"), "2001:db8:0:0::/64");
});

test("a relay the owner trusts vouches for the people it let in, and no one else can", async () => {
  const w = world();
  const pair = () => { const k = generateKeyPairSync("ed25519"); return { ...k, raw: k.publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("base64url") }; };
  const voucher = (k, claims) => { const p = Buffer.from(JSON.stringify(claims)).toString("base64url"); return p + "." + sign(null, Buffer.from(p), k.privateKey).toString("base64url"); };
  const relay = pair(), stranger = pair();
  const good = { email: "new@example.com", name: "Nia", since: w.clock, exp: w.clock + 600 };
  const redeem = async (v) => (await w.call("POST", "/v1/voucher", "new", { voucher: v })).body.status;
  assert.equal(await redeem(voucher(relay, good)), "pending");
  assert.equal((await w.call("PUT", "/v1/admin/relay", "new", { host: "x", publicKey: stranger.raw })).status, 403);
  assert.equal((await w.call("PUT", "/v1/admin/relay", "ivan", { host: "web.example", publicKey: relay.raw })).status, 200);
  assert.equal(await redeem(voucher(stranger, good)), "pending");
  assert.equal(await redeem(voucher(relay, { ...good, exp: w.clock - 1 })), "pending");
  assert.equal(await redeem(voucher(relay, { ...good, email: "sis@example.com" })), "pending");
  assert.equal(await redeem("junk.junk"), "pending");
  assert.equal(await redeem(voucher(relay, good)), "approved");
  assert.equal((await w.call("GET", "/v1/admin/people/new%40example.com", "ivan")).body.name, "Nia");
  // Paused stays paused. Removed stays removed until invited again.
  await w.approve("new@example.com", "paused");
  assert.equal(await redeem(voucher(relay, { ...good, since: w.clock + 5 })), "paused");
  w.clock += 100;
  await w.approve("new@example.com", "removed");
  assert.equal(await redeem(voucher(relay, { ...good, exp: w.clock + 9 })), "removed");
  assert.equal(await redeem(voucher(relay, { ...good, since: w.clock + 1, exp: w.clock + 9 })), "approved");
  // A new key for the same address replaces the old one.
  await w.call("PUT", "/v1/admin/relay", "ivan", { host: "web.example", publicKey: stranger.raw });
  await w.approve("new@example.com", "removed");
  assert.equal(await redeem(voucher(relay, { ...good, since: w.clock + 1, exp: w.clock + 9 })), "removed");
});

test("a flood of strangers can't fill the list or keep an invited person out", async () => {
  const w = world();
  const add = w.db.prepare("INSERT INTO members (email, status, created_at, status_at) VALUES (?, 'pending', 1, 1)");
  for (let i = 0; i < 200; i++) add.run(`x${i}@x`);
  assert.equal((await w.call("GET", "/v1/household", "new")).body.pending, true);
  assert.equal(w.db.prepare("SELECT COUNT(*) n FROM members").get().n, 200);
  await w.approve("new@example.com");
  assert.equal((await w.call("GET", "/v1/household", "new")).status, 404);
});

test("the apps' plays reach the owner: live, history, devices, problems", async () => {
  const w = world();
  await w.approve("sis@example.com");
  await w.call("PUT", "/v1/household", "sis", doc);
  const tv = { "x-encore-client": "Apple TV; 0.2.0 (35)" };
  const play = { id: "p1", title: "Dune", type: "movie", metaId: "tt1", profile: "Mum", quality: "4K", mode: "direct", startMs: 1800, watched: 0 };
  assert.equal((await w.call("POST", "/v1/report", "sis", { play }, tv)).status, 200);
  let live = (await w.call("GET", "/v1/admin/overview", "ivan")).body.live;
  assert.deepEqual([live.length, live[0].who, live[0].device, live[0].profile], [1, "sis@example.com", "Apple TV", "Mum"]);
  w.clock += 1800;
  assert.equal((await w.call("GET", "/v1/admin/overview", "ivan")).body.live.length, 0);
  await w.call("POST", "/v1/report", "sis", { play: { ...play, watched: 1800, stalls: 2, problem: "Stopped", ended: true } }, tv);
  await w.call("POST", "/v1/report", "sis", { play: { ...play, watched: 600 } }, tv);   // late: nothing shrinks
  const p = (await w.call("GET", "/v1/admin/people/SIS%40example.com", "ivan")).body;
  assert.deepEqual([p.plays[0].watched, p.plays[0].stalls, p.summary.plays7, p.summary.hours7, p.summary.startMs], [1800, 2, 1, 0.5, 1800]);
  assert.ok(p.plays[0].ended);
  assert.deepEqual(p.devices, [{ device: "Apple TV", version: "0.2.0 (35)", seen: p.devices[0].seen }]);
  assert.equal(p.profiles[0].name, "Mum");
  assert.equal((await w.call("GET", "/v1/admin/overview", "ivan")).body.problems[0].what, "Dune: Stopped");
  assert.equal((await w.call("POST", "/v1/report", "sis", { play: { id: "x" } })).status, 400);
  assert.equal((await w.call("POST", "/v1/report", "new", { play })).status, 403);
  // One person can't write over another's play.
  await w.call("POST", "/v1/report", "ivan", { play: { ...play, title: "Other" } });
  assert.equal((await w.call("GET", "/v1/admin/people/sis%40example.com", "ivan")).body.plays[0].title, "Dune");
});

test("after 90 days only monthly totals stay", async () => {
  const w = world();
  await w.call("POST", "/v1/report", "ivan", { play: { id: "old", title: "Old", watched: 3600 } });
  const month = new Date((w.clock - 3600) * 1000).toISOString().slice(0, 7);
  w.clock += 95 * 86400;
  await w.call("POST", "/v1/report", "ivan", { play: { id: "now", title: "Now" } });
  const p = (await w.call("GET", "/v1/admin/people/owner%40example.com", "ivan")).body;
  assert.deepEqual(p.plays.map((x) => x.id), ["now"]);
  assert.deepEqual(p.months[month], { plays: 1, seconds: 3600 });
});

test("erasing a household erases its activity, even for someone removed", async () => {
  const w = world();
  await w.approve("sis@example.com");
  await w.call("PUT", "/v1/household", "sis", doc);
  await w.call("POST", "/v1/report", "sis", { play: { id: "a", title: "A" } });
  await w.approve("sis@example.com", "paused");
  assert.equal((await w.call("DELETE", "/v1/household", "sis")).status, 200);
  for (const t of ["households", "plays"]) assert.equal(w.db.prepare(`SELECT COUNT(*) n FROM ${t}`).get().n, 0, t);
  assert.equal((await w.call("GET", "/v1/me", "sis")).body.status, "paused");
});
