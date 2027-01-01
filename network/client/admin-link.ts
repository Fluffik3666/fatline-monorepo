/**
 * Writes a one-time link to the admin pages, by its token's SHA-256, as the server's own does
 * (src/server/adminpages.ts, adminLink). It's tied to one of the admin's keys and stops with it: the newest
 * still live. Writes nothing, and answers no row, while the network has no admin signed in.
 */
export function adminLinkSql(hash: string, seconds: number): string {
  if (!/^[0-9a-f]{64}$/.test(hash)) throw new Error("Not a SHA-256.");
  return `INSERT INTO admin_links (token, fid, expires, network_key)
  SELECT '${hash}', n.fid, unixepoch() + ${Math.floor(seconds)}, n.key FROM network_keys n JOIN device_keys d ON d.key = n.device_key
  WHERE n.fid = (SELECT CAST(value AS INTEGER) FROM settings WHERE key = 'admin_fid') AND n.revoked IS NULL AND d.revoked IS NULL
  ORDER BY n.issued DESC LIMIT 1 RETURNING fid`;
}
