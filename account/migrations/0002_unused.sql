-- New accounts from one address a day, for the cap in app.ts. address is the SHA-256 of the day and the address,
-- so the table holds no addresses. day is Unix days. The hourly job deletes every day before today.
CREATE TABLE creations (
  address TEXT NOT NULL,
  day INTEGER NOT NULL,
  count INTEGER NOT NULL,
  PRIMARY KEY (address, day)
);

-- Whether any network may know this account: 0 from the app's create until the passkey or a pass is first used on
-- one. Only accounts at 0 are ever cleaned up (index.ts). The default is 1, so every account from before this, and
-- any made by older code, stays for good.
ALTER TABLE accounts ADD COLUMN kept INTEGER NOT NULL DEFAULT 1;
CREATE INDEX accounts_unused ON accounts (created) WHERE kept = 0;
