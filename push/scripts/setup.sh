#!/bin/bash
# One-time setup. Logs Wrangler in to Cloudflare and saves the APNs key, its key ID, and the team ID to
# push/.dev.vars, which Git ignores, for `wrangler deploy --secrets-file`. Nothing here prints the key.
#
#   scripts/setup.sh <path to AuthKey_ABCDE12345.p8> <key ID> <team ID>
set -euo pipefail
cd "$(dirname "$0")/.."

export WRANGLER_SEND_METRICS=false

if [ $# -ne 3 ]; then
  echo "Usage: scripts/setup.sh <path to the .p8 file> <key ID> <team ID>" >&2
  exit 2
fi
p8=$1
key_id=$2
team_id=$3

if ! grep -q -- "-----BEGIN PRIVATE KEY-----" "$p8" 2>/dev/null; then
  echo "$p8 isn't an APNs key file (.p8)." >&2
  exit 1
fi
if ! [[ $key_id =~ ^[A-Z0-9]{10}$ && $team_id =~ ^[A-Z0-9]{10}$ ]]; then
  echo "The key ID and team ID are each 10 capital letters and digits." >&2
  exit 1
fi

if npx --no-install wrangler whoami 2>/dev/null | grep -q "associated with the email"; then
  echo "Cloudflare: already logged in."
else
  echo "Cloudflare: a browser window will open. Click Allow, then come back here."
  npx --no-install wrangler login
fi

# Only the base64 between the BEGIN and END lines, on one line; the Worker reads either form.
umask 077
{
  printf 'APNS_KEY=%s\n' "$(grep -v -- '-----' "$p8" | tr -d '[:space:]')"
  printf 'APNS_KEY_ID=%s\n' "$key_id"
  printf 'APNS_TEAM_ID=%s\n' "$team_id"
} > .dev.vars
chmod 600 .dev.vars

echo "Done. The key is saved in push/.dev.vars for the deploy."
