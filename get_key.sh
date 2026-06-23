#!/bin/bash

# SerpApi Key Selector — returns ONE key, ready to use.
#
# Reads keys.db (populated by refresh_keys.sh) and hands out a single key using
# uniform rotation: among eligible keys with searches left, it picks the one
# served the fewest times since the last refresh (tie-break: least recently
# served). The pick is decremented atomically so parallel callers don't collide.
#
# Contract (so it composes in command substitution):
#   - stdout = the raw key only, nothing else
#   - logs/errors      -> stderr
#   - exit 0 if a key was delivered, exit 1 if none available
#
# Usage:
#   curl -s -G 'https://serpapi.com/account' --data-urlencode "api_key=$(./get_key.sh)"
#
# Requires: bash, sqlite3
#
# DISCLAIMER: For security research purposes only.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

if [ ! -f "$DB_FILE" ]; then
    echo "Error: $DB_FILE not found. Run ./refresh_keys.sh first." >&2
    exit 1
fi

# Ensure the schema exists even if keys.db was created empty (e.g. a stray
# `touch`), so a missing table surfaces as a clean "no eligible keys" instead
# of a raw SQL error. This is idempotent; it does not repair a corrupted file.
init_db

NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Atomic select-and-decrement in a single immediate transaction.
#   1. Prefer an eligible key with local_left > 0, least served (uniform rotation).
#   2. Fallback: if none has balance left, take any eligible key (least-bad) so a
#      caller still gets something — but DON'T let local_left go negative.
# A TEMP table holds the single picked key so the UPDATE and the returned value
# refer to the exact same row (no same-second ambiguity, no RETURNING needed —
# portable to old sqlite). TEMP is per-connection, so parallel callers don't mix.
key=$(sqlite3 "$DB_FILE" <<SQL
.timeout 5000
BEGIN IMMEDIATE;

CREATE TEMP TABLE pick AS
    SELECT api_key FROM keys
      WHERE eligible = 1 AND local_left > 0
      ORDER BY served_count ASC, last_served ASC
      LIMIT 1;

-- Fallback to least-bad eligible key only if nothing had balance left.
INSERT INTO pick
    SELECT api_key FROM keys
      WHERE eligible = 1 AND NOT EXISTS (SELECT 1 FROM pick)
      ORDER BY served_count ASC, last_served ASC
      LIMIT 1;

UPDATE keys
SET local_left   = CASE WHEN local_left > 0 THEN local_left - 1 ELSE 0 END,
    served_count = served_count + 1,
    last_served  = '$NOW'
WHERE api_key IN (SELECT api_key FROM pick);

SELECT api_key FROM pick;

COMMIT;
SQL
)

if [ -z "$key" ]; then
    echo "Error: no eligible keys available in $DB_FILE." >&2
    exit 1
fi

printf '%s\n' "$key"
