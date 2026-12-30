-- Times are Unix seconds. IDs are base64url. README.md says what is kept and why.

CREATE TABLE accounts (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  -- Makes this account's ID on each network (ids.ts). Never changed, and never made again.
  seed TEXT NOT NULL,
  created INTEGER NOT NULL
);

CREATE TABLE credentials (
  id TEXT PRIMARY KEY,
  account TEXT NOT NULL UNIQUE,
  public_key TEXT NOT NULL,
  sign_count INTEGER NOT NULL,
  synced INTEGER NOT NULL,
  label TEXT,
  added INTEGER NOT NULL,
  used INTEGER
);

CREATE TABLE memberships (
  account TEXT NOT NULL,
  host TEXT NOT NULL,
  network_id TEXT NOT NULL,
  name TEXT NOT NULL,
  joined INTEGER NOT NULL,
  PRIMARY KEY (account, host),
  UNIQUE (host, network_id)
);

CREATE TABLE grants (
  account TEXT NOT NULL,
  host TEXT NOT NULL,
  network_id TEXT NOT NULL,
  expires INTEGER NOT NULL,
  PRIMARY KEY (account, host),
  UNIQUE (host, network_id)
);

-- `token` and `passes.id` are SHA-256, so what's here can't be used by whoever reads it.
CREATE TABLE sessions (
  token TEXT PRIMARY KEY,
  account TEXT NOT NULL,
  expires INTEGER NOT NULL
);

CREATE TABLE passes (
  id TEXT PRIMARY KEY,
  account TEXT NOT NULL,
  host TEXT NOT NULL,
  device_key TEXT NOT NULL,
  purpose TEXT NOT NULL,
  expires INTEGER NOT NULL
);

CREATE TABLE used (
  key TEXT PRIMARY KEY,
  expires INTEGER NOT NULL
);
