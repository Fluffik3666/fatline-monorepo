-- What each sending domain sent, one row a day, kept 30 days. Written only while APPROVAL is watch or on.
-- sender is a Worker's domain from Cloudflare's CF-Worker header, or not-a-worker: never an address, a handle or a note.
-- day is Unix days. approved is whether the domain was approved at its last call that day.
CREATE TABLE senders (
  sender TEXT NOT NULL,
  day INTEGER NOT NULL,
  approved INTEGER NOT NULL,
  calls INTEGER NOT NULL,
  notes INTEGER NOT NULL,
  PRIMARY KEY (sender, day)
);
CREATE INDEX senders_by_day ON senders (day);
