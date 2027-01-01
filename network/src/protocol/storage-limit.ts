/** STORAGE_LIMIT_GB in bytes, a GB being a billion, or null for none. */
export function storageLimit(text: string | undefined): number | null {
  const given = text?.trim() ?? "";
  return /^\d{1,6}(\.\d{1,6})?$/.test(given) ? Math.floor(Number(given) * 1e9) : null;
}
