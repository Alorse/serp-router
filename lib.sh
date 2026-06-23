#!/bin/bash

# Shared helpers for the SerpApi key router.
#
# Sourced by refresh_keys.sh and get_key.sh. Defines the DB location and the
# schema initializer so both scripts agree on the same store layout.
#
# Requires: sqlite3
#
# DISCLAIMER: For security research purposes only.

# Resolve the directory of the *sourcing* script so DB_FILE is stable no matter
# the caller's CWD. BASH_SOURCE[1] is the script that sourced this file.
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB_FILE="$LIB_DIR/keys.db"

# Create the keys table if missing and set pragmas for concurrent access.
#   - WAL lets readers and a writer coexist (good for parallel get_key calls).
#   - busy_timeout makes a locked DB wait instead of failing immediately.
init_db() {
    # Redirect stdout to /dev/null so the PRAGMA result rows ("wal") don't leak.
    sqlite3 "$DB_FILE" >/dev/null <<'SQL'
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS keys (
    api_key            TEXT PRIMARY KEY,
    account_status     TEXT,
    searches_per_month INTEGER DEFAULT 0,
    plan_searches_left INTEGER DEFAULT 0,
    local_left         INTEGER DEFAULT 0,  -- live counter, decremented by get_key
    served_count       INTEGER DEFAULT 0,  -- deliveries since last refresh (rotation)
    eligible           INTEGER DEFAULT 0,  -- 1 = usable, 0 = invalid/restricted
    last_refresh       TEXT,
    last_served        TEXT
);
SQL
}

# Escape single quotes for safe inlining into SQL string literals.
sql_escape() {
    printf "%s" "$1" | sed "s/'/''/g"
}

# Query SerpApi GET /account for one key and emit its status as a single
# tab-separated line so callers pick the columns they need:
#
#   http_code<TAB>account_status<TAB>plan_name<TAB>searches_per_month<TAB>plan_searches_left
#
# Guarantees:
#   - Never blocks longer than ~15s (--max-time / --connect-timeout).
#   - On any non-200 (timeout, dead network, bad key), emits sensible zeros
#     and an http_NNN-style account_status so callers can treat it uniformly.
#   - Numeric fields are coerced to integers (jq may emit null/non-numeric).
#
# Requires: curl, jq
fetch_account() {
    local key="$1" resp status_code body
    local account_status plan_name searches_per_month plan_searches_left

    resp=$(curl -s --max-time 15 --connect-timeout 5 -w '\n%{http_code}' \
        -G 'https://serpapi.com/account' --data-urlencode "api_key=$key")
    status_code=$(printf '%s' "$resp" | tail -n1)
    body=$(printf '%s' "$resp" | sed '$d')

    if [ "$status_code" = "200" ]; then
        account_status=$(printf '%s' "$body" | jq -r '.account_status // "unknown"')
        plan_name=$(printf '%s' "$body" | jq -r '.plan_name // ""')
        searches_per_month=$(printf '%s' "$body" | jq -r '.searches_per_month // 0')
        plan_searches_left=$(printf '%s' "$body" | jq -r '.plan_searches_left // 0')
    else
        account_status="http_${status_code}"
        plan_name=""
        searches_per_month=0
        plan_searches_left=0
    fi

    # Guard against non-numeric jq output before arithmetic / SQL.
    [[ "$searches_per_month" =~ ^[0-9]+$ ]] || searches_per_month=0
    [[ "$plan_searches_left" =~ ^[0-9]+$ ]] || plan_searches_left=0

    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$status_code" "$account_status" "$plan_name" \
        "$searches_per_month" "$plan_searches_left"
}

# True (0) if an account_status string marks the key as restricted/unusable.
# "verified email" accounts can't run searches, so they are never eligible.
is_restricted() {
    printf '%s' "$1" | grep -qi 'verified email'
}
