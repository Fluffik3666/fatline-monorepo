-- One row per handle, and nothing else: no log of notes.
-- secret is the SHA-256 of the handle's secret, in hex, so the database alone can't change or delete a handle.
-- token is the device token in lowercase hex. env is the Apple environment, app the bundle ID (Apple's topic).
-- used is the last send, registration, or new token, in Unix seconds; the daily cleanup deletes rows unused for 60 days.
-- hour and sent count this hour's sends for the 60-an-hour limit; the next hour starts the count again.
CREATE TABLE handles (
  handle TEXT PRIMARY KEY,
  secret TEXT NOT NULL,
  token TEXT NOT NULL,
  env TEXT NOT NULL CHECK (env IN ('sandbox', 'production')),
  app TEXT NOT NULL,
  used INTEGER NOT NULL,
  hour INTEGER NOT NULL DEFAULT 0,
  sent INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX handles_by_used ON handles (used);
