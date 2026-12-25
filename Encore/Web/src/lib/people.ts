// One list of people for the Admin page: who uses this server (Encore Web) and who uses Encore Cloud
// (the apps), matched by the address of their Stremio account.
import { type AppPerson, type AppPersonPage, type PersonPage, type Play, type RelayPerson } from "./api";

export interface Person { email: string; name?: string; admin: boolean; you?: boolean; web?: RelayPerson; app?: AppPerson; paused: boolean; watching: number; lastSeen?: number }

const latest = (...times: (number | undefined)[]) => Math.max(0, ...times.map((t) => t || 0)) || undefined;

export function mergePeople(web: RelayPerson[], apps: AppPerson[]): Person[] {
  const all = new Map<string, Person>();
  for (const p of web) all.set(p.email, { email: p.email, name: p.name, admin: p.admin, you: p.you, web: p, paused: !!p.paused, watching: p.watching, lastSeen: p.lastSeen });
  for (const a of apps) {
    const p = all.get(a.email);
    // Waiting and removed accounts have their own lists, unless they still use the web.
    if (!p && (a.status === "pending" || a.status === "removed")) continue;
    all.set(a.email, {
      email: a.email, name: p?.name || a.name, admin: !!p?.admin || a.owner, you: p?.you, web: p?.web, app: a,
      paused: !!p?.paused || a.status === "paused", watching: (p?.watching || 0) + a.watching, lastSeen: latest(p?.lastSeen, a.lastSeen),
    });
  }
  return [...all.values()].sort((a, b) => Number(b.admin) - Number(a.admin) || (b.lastSeen || 0) - (a.lastSeen || 0));
}

/** Where someone can use Encore, in words. */
export function where(p: { web?: unknown; app?: { status: string } }): string {
  const apps = p.app?.status === "approved" || p.app?.status === "paused";
  return p.web && apps ? "Web and apps" : p.web ? "Web only" : "Apps only";
}

/** Everything about one person, from both sides; null when neither knows them. */
export function mergePage(web: PersonPage | null, app: AppPersonPage | null): PersonPage | null {
  if (!web && !app) return null;
  const plays = [...(web?.plays || []), ...(app?.plays || [])].sort((a, b) => b.at - a.at);
  const w = web?.summary, a = app?.summary;
  const add = (key: "plays7" | "hours7" | "plays30" | "hours30" | "errors30" | "converted30") => (w?.[key] || 0) + (a?.[key] || 0);
  const hours30 = add("hours30");
  const months: PersonPage["months"] = {};
  for (const m of [web?.months, app?.months]) for (const [k, t] of Object.entries(m || {})) {
    months[k] = { plays: (months[k]?.plays || 0) + t.plays, seconds: (months[k]?.seconds || 0) + t.seconds };
  }
  const devices: Record<string, number> = { ...web?.devices };
  for (const d of app?.devices || []) devices[`${d.device} · Encore app${d.version ? " " + d.version : ""}`] = d.seen;
  return {
    email: (web || app)!.email, name: web?.name || app?.name, admin: !!web?.admin || !!app?.owner, invitedBy: web?.invitedBy,
    since: Math.min(web?.since || Infinity, app?.since || Infinity) < Infinity ? Math.min(web?.since || Infinity, app?.since || Infinity) : undefined,
    lastSeen: latest(web?.lastSeen, app?.lastSeen), paused: !!web?.paused || app?.status === "paused",
    streams: web?.streams ?? 0, convert: !!web?.convert, direct: !!web?.direct, watching: web?.watching || 0,
    profiles: app?.profiles?.length ? app.profiles : web?.profiles, devices, plays, months,
    summary: {
      plays7: add("plays7"), hours7: add("hours7"), plays30: add("plays30"), hours30, errors30: add("errors30"), converted30: add("converted30"),
      startMs: typicalStart(plays) || w?.startMs || a?.startMs || 0,
      stallsPerHour: hours30 > 0.05 ? ((w?.stallsPerHour || 0) * (w?.hours30 || 0) + (a?.stallsPerHour || 0) * (a?.hours30 || 0)) / hours30 : 0,
    },
  };
}

function typicalStart(plays: Play[]): number {
  const since = Date.now() / 1000 - 30 * 86400;
  const starts = plays.filter((p) => p.at > since && p.startMs).map((p) => p.startMs!).sort((a, b) => a - b);
  return starts[Math.floor(starts.length / 2)] || 0;
}

/** Someone let in on the web may use the apps: approves whoever Encore Cloud hasn't heard about. The
 * owner's own decisions there (paused, removed) stand. */
export function owedApproval(web: RelayPerson[], apps: AppPerson[]): RelayPerson[] {
  const known = new Map(apps.map((a) => [a.email, a.status]));
  return web.filter((p) => !p.paused && (!known.has(p.email) || known.get(p.email) === "pending"));
}
