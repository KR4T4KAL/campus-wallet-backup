#!/usr/bin/env bash
# B9: load test at three levels: 1, 5 and 10 concurrent clients, 50 requests each,
# 1.00 transfers, unique Idempotency-Keys, same sender/receiver for every level.
# Saves the environment, raw results and a CSV to evidence/.
# Usage: bash scripts/load_levels.sh
source "$(dirname "$0")/_common.sh"
load_env
require docker curl
start_log load-levels
S=$(date +%H%M%S)

step "Environment"
docker version --format 'Docker {{.Server.Version}} ({{.Server.Os}}/{{.Server.Arch}})'
docker info --format 'CPUs for Docker: {{.NCPU}}  memory for Docker: {{.MemTotal}} bytes'
docker compose ps --format '{{.Service}}: {{.Status}}'
echo "WORKER_DELAY_SECONDS=${WORKER_DELAY_SECONDS:-0}  LEASE_SECONDS=${LEASE_SECONDS:-15}"
echo "nodes in yb_servers(): $(ysql -tAc 'SELECT count(*) FROM yb_servers()' | tr -d '\r[:space:]')"

step "Dedicated load accounts"
SENDER=$(create_account "Load-Sender-$S" "10000.00"); RECEIVER=$(create_account "Load-Receiver-$S" "0.00")
echo "sender $SENDER  receiver $RECEIVER"

CSV="evidence/load-levels-$S.csv"
echo "concurrency,requests,seconds,requests_per_second,median_ms,p95_ms,errors" > "$CSV"
for C in 1 5 10; do
  step "Level: $C concurrent client(s), 50 requests"
  OUT=$(docker compose exec -T -e API_URL=http://localhost:8000 -e ADMIN_TOKEN="$ADMIN_TOKEN" \
        -e SENDER_ID="$SENDER" -e RECEIVER_ID="$RECEIVER" -e REQUEST_COUNT=50 -e CONCURRENCY="$C" \
        api python scripts/load_transfers.py | tr -d '\r')
  echo "$OUT"
  v() { echo "$OUT" | grep -o "'$1': [0-9.]*" | head -n 1 | awk '{print $2}'; }
  echo "$C,$(v requests),$(v seconds),$(v requests_per_second),$(v median_ms),$(v p95_ms),$(v errors)" >> "$CSV"
  sleep 3
done

step "Summary ($CSV)"
column -s, -t < "$CSV" 2>/dev/null || cat "$CSV"
echo "sender balance after 150 x 1.00: $(balance_of "$SENDER")  (expected 9850.00 if no errors)"
docker compose exec -T api python scripts/reconcile.py || true
echo "Evidence log: $LOG"
