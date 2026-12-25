-- Who may use this Encore Cloud, and what the apps report about their plays (for its owner).
CREATE TABLE IF NOT EXISTS members (
  id         INTEGER PRIMARY KEY,
  email      TEXT NOT NULL UNIQUE,   -- lower case; "id:<Stremio id>" while the address isn't known
  user_id    TEXT UNIQUE,            -- the Stremio account, once it has signed in
  status     TEXT NOT NULL,          -- approved | pending | removed
  source     TEXT,                   -- existing | open | owner | web | request
  name       TEXT,                   -- what the owner calls them
  created_at INTEGER NOT NULL,
  status_at  INTEGER NOT NULL,       -- when the status was last decided
  seen_at    INTEGER NOT NULL DEFAULT 0
);

-- Everyone who already keeps something here stays welcome.
INSERT OR IGNORE INTO members (email, user_id, status, source, created_at, status_at, seen_at)
  SELECT COALESCE(NULLIF(LOWER(owner_email), ''), 'id:' || owner_id), owner_id, 'approved', 'existing', updated_at, updated_at, updated_at
  FROM households ORDER BY updated_at DESC;
INSERT OR IGNORE INTO members (email, user_id, status, source, created_at, status_at, seen_at)
  SELECT 'id:' || owner_id, owner_id, 'approved', 'existing', updated_at, updated_at, updated_at
  FROM directories WHERE owner_id NOT IN (SELECT user_id FROM members WHERE user_id IS NOT NULL);
-- Two accounts can't share an address, but if an old row says so, neither is dropped.
INSERT OR IGNORE INTO members (email, user_id, status, source, created_at, status_at, seen_at)
  SELECT 'id:' || owner_id, owner_id, 'approved', 'existing', updated_at, updated_at, updated_at
  FROM households WHERE owner_id NOT IN (SELECT user_id FROM members WHERE user_id IS NOT NULL);

CREATE TABLE IF NOT EXISTS devices (
  member_id INTEGER NOT NULL,
  device    TEXT NOT NULL,           -- "Apple TV"
  version   TEXT,                    -- "0.2.0 (35)"
  seen_at   INTEGER NOT NULL,
  PRIMARY KEY (member_id, device)
);

-- One film or episode played in an app. Kept 90 days, then folded into play_totals.
CREATE TABLE IF NOT EXISTS plays (
  member_id INTEGER NOT NULL,
  id        TEXT NOT NULL,
  title     TEXT NOT NULL,
  episode   TEXT,
  type      TEXT,
  meta_id   TEXT,
  profile   TEXT,
  quality   TEXT,
  source    TEXT,
  mode      TEXT,
  device    TEXT,
  at        INTEGER NOT NULL,
  updated   INTEGER NOT NULL,
  ended     INTEGER NOT NULL DEFAULT 0,
  start_ms  INTEGER NOT NULL DEFAULT 0,
  watched   REAL NOT NULL DEFAULT 0,
  stalls    INTEGER NOT NULL DEFAULT 0,
  errors    INTEGER NOT NULL DEFAULT 0,
  switches  INTEGER NOT NULL DEFAULT 0,
  problem   TEXT,
  PRIMARY KEY (member_id, id)
);
CREATE INDEX IF NOT EXISTS plays_at ON plays(at);
CREATE INDEX IF NOT EXISTS plays_updated ON plays(updated);

CREATE TABLE IF NOT EXISTS play_totals (
  member_id INTEGER NOT NULL,
  month     TEXT NOT NULL,           -- "2026-08"
  plays     INTEGER NOT NULL,
  seconds   REAL NOT NULL,
  PRIMARY KEY (member_id, month)
);

-- Networks an approved account was used from lately (salted hashes, 30 days), so app versions from
-- before artwork requests were signed keep their artwork at home.
CREATE TABLE IF NOT EXISTS homes (
  hash    TEXT PRIMARY KEY,
  seen_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS config (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
