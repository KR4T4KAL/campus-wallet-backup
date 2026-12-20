#!/usr/bin/env bash
# B3 (second half): two transfers compete for the last 100.00 of one account.
# Each tries to send 80.00 with its own Idempotency-Key, at the same moment.
# Exactly one may succeed (201); the other must get 409 Insufficient balance,
# and the poor account must end at 20.00, never -60.00.
# Usage: bash scripts/race_demo.sh
source "$(dirname "$0")/_common.sh"
load_env
require curl
start_log race-demo
S=$(date +%H%M%S)

step "Create the poor account (100.00) and two receivers (0.00)"
POOR=$(create_account "Poor-$S" "100.00")
R1=$(create_account "Receiver1-$S" "0.00")
R2=$(create_account "Receiver2-$S" "0.00")
echo "poor      $POOR"
echo "receiver1 $R1"
echo "receiver2 $R2"
[ -n "$POOR" ] && [ -n "$R1" ] && [ -n "$R2" ] || { echo "account creation failed"; exit 1; }

step "Fire both 80.00 transfers concurrently (background jobs, released together)"
TMP="demo-work/race-$S"; mkdir -p "$TMP"
post_transfer "$POOR" "$R1" "80.00" "race-A-$RUN_ID-$S" > "$TMP/a" & PID_A=$!
post_transfer "$POOR" "$R2" "80.00" "race-B-$RUN_ID-$S" > "$TMP/b" & PID_B=$!
wait "$PID_A" "$PID_B"   # only these two: a bare `wait` would also wait for the log's tee
echo "Request A (-> receiver1, key race-A-$RUN_ID-$S):"; cat "$TMP/a"; echo
echo "Request B (-> receiver2, key race-B-$RUN_ID-$S):"; cat "$TMP/b"; echo

step "Result"
echo "poor balance      $(balance_of "$POOR")   (must be 20.00)"
echo "receiver1 balance $(balance_of "$R1")"
echo "receiver2 balance $(balance_of "$R2")"
CODES="$(grep -o 'HTTP [0-9]*' "$TMP/a" "$TMP/b" | awk '{print $2}' | sort | tr '\n' ' ')"
echo "HTTP codes: $CODES (expected: 201 409)"
ysql -c "SELECT count(*) AS transfers_from_poor FROM transfers WHERE from_account='$POOR';" || true
[ "$CODES" = "201 409 " ] && [ "$(balance_of "$POOR")" = "20.00" ] && echo "RACE TEST PASSED" || echo "RACE TEST FAILED"
rm -rf "$TMP"
echo "Evidence log: $LOG"
