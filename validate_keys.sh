#!/bin/bash

# SerpApi Key Validator — reads keys from keys.txt (one per line)
#
# Checks every key in keys.txt against the live SerpApi /account endpoint
# and prints a fresh report to stdout. keys.txt is never modified.
#
# Runs from project root: ./validate_keys.sh
#
# Requires: curl, jq (via lib.sh's fetch_account)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
KEYS_FILE="$SCRIPT_DIR/keys.txt"

if [ ! -f "$KEYS_FILE" ]; then
    echo "Error: $KEYS_FILE not found."
    exit 1
fi

# Count only real keys: skip blank lines and comments (#...), matching the
# skip logic in the loop below so the header reflects what's actually checked.
KEY_COUNT=$(grep -vE '^[[:space:]]*(#|$)' "$KEYS_FILE" | grep -c '[^[:space:]]' || true)
if [ "$KEY_COUNT" = "0" ]; then
    echo "No keys found in $KEYS_FILE"
    exit 0
fi

echo "SerpApi Key Validator (read-only — keys.txt not modified)"
echo "Checking $KEY_COUNT keys against https://serpapi.com/account"
echo "=========================================="
echo ""

N_VALID=0
N_EXHAUSTED=0
N_INVALID=0
TOTAL_SEARCHES_LEFT=0

while IFS= read -r key; do
    # Skip blank lines and comment lines
    [[ -z "$key" || "$key" == \#* ]] && continue

    # fetch_account returns one TSV row: http_code, account_status, plan_name,
    # searches_per_month, plan_searches_left (timeouts + numeric coercion built in).
    # Parse with awk re-joining on comma + IFS=',': IFS=$'\t' read collapses empty
    # fields (e.g. plan_name on a non-200), misaligning the columns. plan_name may
    # contain spaces, never commas.
    IFS=',' read -r status_code account_status plan_name _searches_per_month plan_searches_left \
        < <(fetch_account "$key" | awk -F'\t' '{print $1","$2","$3","$4","$5}')

    short="${key:0:12}…"
    if [ "$status_code" = "200" ]; then
        if is_restricted "$account_status"; then
            N_INVALID=$((N_INVALID + 1))
            printf "  🚫 UNUSABLE %s  restricted: %s\n" "$short" "$account_status"
        elif [ "$plan_searches_left" != "0" ] && [ -n "$plan_searches_left" ]; then
            N_VALID=$((N_VALID + 1))
            TOTAL_SEARCHES_LEFT=$((TOTAL_SEARCHES_LEFT + plan_searches_left))
            printf "  ✅ VALID    %s  %s left on '%s'  (%s)\n" \
                "$short" "$plan_searches_left" "$plan_name" "$account_status"
        else
            N_EXHAUSTED=$((N_EXHAUSTED + 1))
            printf "  ⚠️  EXHAUST  %s  0 left on '%s'  (%s)\n" \
                "$short" "$plan_name" "$account_status"
        fi
    else
        N_INVALID=$((N_INVALID + 1))
        printf "  ❌ INVALID  %s  HTTP %s\n" "$short" "$status_code"
    fi
    sleep 0.5
done < "$KEYS_FILE"

echo ""
echo "=========================================="
echo "Summary:"
echo "  Valid (with searches): $N_VALID"
echo "  Total searches left:   $TOTAL_SEARCHES_LEFT"
echo "  Exhausted:             $N_EXHAUSTED"
echo "  Invalid/unusable:      $N_INVALID"
