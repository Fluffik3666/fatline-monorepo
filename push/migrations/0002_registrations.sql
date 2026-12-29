-- New handles today per address, for the daily cap (REGISTRATIONS_PER_DAY in src/wire.ts).
-- address is the SHA-256 of the day and the address (an IPv6 address by its /64), so the table holds no addresses.
-- day is Unix days. The daily cleanup deletes every day before today.
CREATE TABLE registrations (
  address TEXT NOT NULL,
  day INTEGER NOT NULL,
  count INTEGER NOT NULL,
  PRIMARY KEY (address, day)
);
