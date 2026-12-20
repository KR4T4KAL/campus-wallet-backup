#!/usr/bin/env bash
# B6 + B7: YugabyteDB/Raft failure experiment with a running transfer workload.
#
#   Phase 1  stop yb2 while transfers run   -> remaining nodes keep serving;
#                                              leaders of affected tablets move
#   Phase 2  stop yb2 AND yb3                -> RF3 majority lost; writes fail
#                                              honestly (503), nothing fake
#   Recovery start the nodes again           -> membership + health come back;
#                                              wallet totals unchanged
# Everything is timestamped and saved to evidence/raft-experiment-<time>.txt.
# Usage: bash scripts/raft_experiment.sh [--pause]   (--pause: stop for UI screenshots)
source "$(dirname "$0")/_common.sh"
load_env
require docker curl
PAUSE=0; [ "${1:-}" = "--pause" ] && PAUSE=1
shot() { [ "$PAUSE" = 1 ] && read -r -p ">>> $1  [Enter] " _ </dev/tty || true; }
start_log raft-experiment
WORK="demo-work/raft-$(stamp)"; mkdir -p "$WORK"    # inside the project: native Windows curl cannot open /tmp paths

nodes_up() { ysql -tAc 'SELECT count(*) FROM yb_servers()' 2>/dev/null | tr -d '\r[:space:]'; }
membership() { echo "$(now) yb_servers() through yb1:"; ysql -c 'SELECT host,node_type,zone FROM yb_servers() ORDER BY host;' || echo "  (query failed / timed out)"; }
total_balance() { docker compose exec -T api python scripts/reconcile.py > "$WORK/rec.txt" 2>&1 || true; grep 'total balance' "$WORK/rec.txt" | awk '{print $3}' | tr -d '\r'; }
reconcile() { docker compose exec -T api python scripts/reconcile.py || true; }
timed_health() {  # a timeout is a result here, not a reason to stop the experiment
  curl -s -m 30 -o "$WORK/h" -w "%{http_code} in %{time_total}s" "$API/health" \
    || printf ' (no answer: curl exit %s)' "$?"
  echo "  $(cat "$WORK/h" 2>/dev/null)"
}
start_load() {  # start_load <seconds> <file>
  docker compose exec -T -e API_URL=http://localhost:8000 -e ADMIN_TOKEN="$ADMIN_TOKEN" \
    -e SENDER_ID="$LS" -e RECEIVER_ID="$LR" -e DURATION_SECONDS="$1" -e CONCURRENCY=3 -e PAUSE_MS=200 \
    api python scripts/load_transfers.py > "$2" 2>&1 &
  LOAD_PID=$!
  echo "$(now) workload started: $1 s, 3 clients pausing 200 ms, 1.00 transfers"
}
wait_recovered() {  # prints seconds until 3 nodes + healthy
  local t0=$SECONDS
  until [ "$(nodes_up)" = 3 ] && curl -sf -m 10 "$API/health" >/dev/null; do
    (( SECONDS - t0 > 300 )) && { echo "not recovered after 300 s"; return 1; }
    sleep 3
  done
  echo "$(now) recovered: 3 nodes in yb_servers() and /health OK after $((SECONDS - t0)) s"
}

step "Baseline"
run docker compose ps
membership
S=$(date +%H%M%S)
LS=$(create_account "Raft-Sender-$S" "20000.00"); LR=$(create_account "Raft-Receiver-$S" "0.00")
echo "workload sender $LS  receiver $LR"
reconcile
TOTAL0=$(total_balance); echo "total balance before experiment: $TOTAL0"
bash scripts/tablet_leaders.sh accounts transfers 2>&1
shot "Screenshot the YugabyteDB UI (http://localhost:15433) nodes/tablets view: BEFORE failure"

step "Phase 1: one node down (yb2) during reads/writes"
start_load 60 "$WORK/phase1.txt"
sleep 15
echo "$(now) STOP yb2"; docker compose stop yb2
sleep 10
membership
echo "$(now) health:"; timed_health
bash scripts/tablet_leaders.sh accounts transfers 2>&1
shot "Screenshot the UI now: yb2 down, leaders moved"
wait "$LOAD_PID" || true
echo "--- workload during phase 1 (one line per second, UTC) ---"; cat "$WORK/phase1.txt"
echo "$(now) START yb2"; docker compose start yb2
wait_recovered
reconcile

step "Phase 2: two nodes down (yb2 + yb3) -> RF3 majority lost"
TOTAL1=$(total_balance); echo "total balance before phase 2: $TOTAL1"
start_load 50 "$WORK/phase2.txt"
sleep 10
echo "$(now) STOP yb2 and yb3"; docker compose stop yb2 yb3
sleep 5
echo "$(now) single transfer attempt while majority is lost:"
curl -s -m 40 -w "  [HTTP %{http_code} after %{time_total}s]\n" -X POST "$API/transfers" \
  -H "X-Admin-Token: $ADMIN_TOKEN" -H "Idempotency-Key: raft-$S-majority-lost" \
  -H 'Content-Type: application/json' -d "{\"from_account\":\"$LS\",\"to_account\":\"$LR\",\"amount\":\"1.00\"}" \
  || echo "  (no answer within 40 s: the client timed out, nothing was confirmed)"
echo "$(now) health:"; timed_health
YSQL_TIMEOUT=20 membership
shot "Screenshot the UI / terminal now: two nodes down"
wait "$LOAD_PID" || true
echo "--- workload during phase 2 (one line per second, UTC) ---"; cat "$WORK/phase2.txt"

step "Recovery: start yb2 and yb3"
echo "$(now) START yb2 and yb3"; docker compose start yb2 yb3
wait_recovered
membership
bash scripts/tablet_leaders.sh accounts transfers 2>&1
shot "Screenshot the UI now: AFTER recovery"

step "B7 reconciliation after the experiment"
reconcile
TOTAL2=$(total_balance)
echo "total balance: before=$TOTAL0  before-phase-2=$TOTAL1  after=$TOTAL2"
[ "$TOTAL0" = "$TOTAL2" ] && echo "TOTAL BALANCE UNCHANGED - transfers moved value, none created or lost" \
                          || echo "TOTAL BALANCE CHANGED - investigate"
echo "Idempotent retry of the transfer attempted while majority was lost:"
curl -s -m 40 -w "  [HTTP %{http_code}]\n" -X POST "$API/transfers" \
  -H "X-Admin-Token: $ADMIN_TOKEN" -H "Idempotency-Key: raft-$S-majority-lost" \
  -H 'Content-Type: application/json' -d "{\"from_account\":\"$LS\",\"to_account\":\"$LR\",\"amount\":\"1.00\"}" \
  || echo "  (no answer)"
rm -rf "$WORK"
echo "Evidence log: $LOG"
