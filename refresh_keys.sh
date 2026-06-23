#!/bin/bash

# SerpApi Key Refresher — run once per day (cron on the server).
#
# Reads every key from keys.txt, queries the live SerpApi /account endpoint,
# and upserts each key's state into keys.db. The live counter (local_left) is
# RESET to the API's real plan_searches_left, and served_count is reset to 0 —
# this is the daily self-correction that captures consumption from get_key and
# from any other consumer.
#
# Usage (project root):  ./refresh_keys.sh
# Cron example:          0 3 * * * /path/serp-router/refresh_keys.sh >> /path/serp-router/refresh.log 2>&1
#
# Requires: bash, curl, jq, sqlite3
#
# DISCLAIMER: For security research purposes only.
# Uses the non-destructive GET /account endpoint.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

KEYS_FILE="$SCRIPT_DIR/keys.txt"

if [ ! -f "$KEYS_FILE" ]; then
    echo "Error: $KEYS_FILE not found." >&2
    exit 1
fi

init_db

NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
N_TOTAL=0
N_ELIGIBLE=0
N_INELIGIBLE=0
TOTAL_SEARCHES_LEFT=0

echo "SerpApi Key Refresher"
echo "Refreshing keys from keys.txt into $DB_FILE"
echo "=========================================="

while IFS= read -r key; do
    # Skip blank lines and comments.
    [[ -z "$key" || "$key" == \#* ]] && continue
    N_TOTAL=$((N_TOTAL + 1))

    # fetch_account returns one TSV row: http_code, account_status, plan_name,
    # searches_per_month, plan_searches_left (timeouts + numeric coercion built in).
    # Parse with awk re-joining on comma + IFS=',': IFS=$'\t' read collapses empty
    # fields (e.g. plan_name on a non-200), misaligning the numeric columns and
    # breaking the UPSERT. plan_name may contain spaces, never commas.
    IFS=',' read -r status_code account_status _plan_name searches_per_month plan_searches_left \
        < <(fetch_account "$key" | awk -F'\t' '{print $1","$2","$3","$4","$5}')

    # Belt-and-suspenders: guarantee the two SQL-integers are real integers even
    # if fetch_account's coercion is ever bypassed, so the UPSERT can't emit
    # bare commas from an empty value.
    [[ "$searches_per_month" =~ ^[0-9]+$ ]] || searches_per_month=0
    [[ "$plan_searches_left" =~ ^[0-9]+$ ]] || plan_searches_left=0

    short="${key:0:12}…"

    # Eligible = answered 200 AND not a "verified email" restricted account.
    if [ "$status_code" = "200" ] && ! is_restricted "$account_status"; then
        eligible=1
    else
        eligible=0
    fi

    if [ "$eligible" = "1" ]; then
        N_ELIGIBLE=$((N_ELIGIBLE + 1))
        TOTAL_SEARCHES_LEFT=$((TOTAL_SEARCHES_LEFT + plan_searches_left))
        printf "  ✅ %s  %s left / %s  (%s)\n" \
            "$short" "$plan_searches_left" "$searches_per_month" "$account_status"
    else
        N_INELIGIBLE=$((N_INELIGIBLE + 1))
        printf "  ❌ %s  ineligible (%s)\n" "$short" "$account_status"
    fi

    key_esc=$(sql_escape "$key")
    status_esc=$(sql_escape "$account_status")

    # UPSERT: refresh the API-truth columns and RESET the live counters.
    sqlite3 "$DB_FILE" <<SQL
.timeout 5000
INSERT INTO keys (api_key, account_status, searches_per_month, plan_searches_left,
                  local_left, served_count, eligible, last_refresh)
VALUES ('$key_esc', '$status_esc', $searches_per_month, $plan_searches_left,
        $plan_searches_left, 0, $eligible, '$NOW')
ON CONFLICT(api_key) DO UPDATE SET
    account_status     = excluded.account_status,
    searches_per_month = excluded.searches_per_month,
    plan_searches_left = excluded.plan_searches_left,
    local_left         = excluded.plan_searches_left,
    served_count       = 0,
    eligible           = excluded.eligible,
    last_refresh       = excluded.last_refresh;
SQL

    sleep 0.5
done < "$KEYS_FILE"

echo "=========================================="
echo "Refresh complete:"
echo "  Keys processed:        $N_TOTAL"
echo "  Eligible:              $N_ELIGIBLE"
echo "  Ineligible:            $N_INELIGIBLE"
echo "  Total searches left:   $TOTAL_SEARCHES_LEFT"
