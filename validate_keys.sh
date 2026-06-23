#!/bin/bash

# SerpApi Key Validator — reads keys from keys.txt (one per line)
#
# Checks every key in keys.txt against the live SerpApi /account endpoint
# and prints a fresh report to stdout. keys.txt is never modified.
#
# Runs from project root: ./validate_keys.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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

    # --max-time caps the whole request so one slow/hung key can't stall the
    # whole report; --connect-timeout fails fast on dead DNS/network.
    resp=$(curl -s --max-time 15 --connect-timeout 5 -w '\n%{http_code}' -G 'https://serpapi.com/account' --data-urlencode "api_key=$key")
    status_code=$(echo "$resp" | tail -n1)
    body=$(echo "$resp" | sed '$d')

    short="${key:0:12}…"
    if [ "$status_code" = "200" ]; then
        account_status=$(echo "$body" | jq -r '.account_status')
        plan_name=$(echo "$body" | jq -r '.plan_name')
        plan_searches_left=$(echo "$body" | jq -r '.plan_searches_left')

        if echo "$account_status" | grep -qi 'verified email'; then
            N_INVALID=$((N_INVALID + 1))
            printf "  🚫 UNUSABLE %s  restricted: %s\n" "$short" "$account_status"
        elif [ "$plan_searches_left" != "0" ] && [ -n "$plan_searches_left" ] && [ "$plan_searches_left" != "null" ]; then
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
