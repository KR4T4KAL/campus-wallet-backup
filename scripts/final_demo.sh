#!/usr/bin/env bash
# Final live demonstration and B8 deployment smoke test, in the lab's order:
#   1 RUN_ID, commit, topology, health
#   2 accounts + atomic transfer: balances and two ledger entries
#   3 idempotent retry: same transfer_id, nothing changes
#   4 deterministic receipt: original + verified backup in MinIO, matching hashes
#   5 endterm recovery inside the integrated system: delete original, restore
#   6 reconciliation
# Usage: bash scripts/final_demo.sh            (smoke test, runs straight through)
#        bash scripts/final_demo.sh --pause    (live defense: waits for Enter)
source "$(dirname "$0")/_common.sh"
load_env
require docker curl aws sha256sum cmp
PAUSE=0; [ "${1:-}" = "--pause" ] && PAUSE=1
pause() { [ "$PAUSE" = 1 ] && { read -r -p "[Enter] to continue..." _ </dev/tty; } || true; }
start_log final-demo
S=$(date +%H%M%S)
WORK="demo-work/final-$S"; mkdir -p "$WORK"
FAILED=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; FAILED=1; fi; }

step "1. RUN_ID, commit, topology and health"
echo "RUN_ID $RUN_ID   commit $(git rev-parse --short HEAD)   tag $(git describe --tags --always 2>/dev/null)"
run docker compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
run curl -s "$API/health"; echo
echo "nodes in yb_servers(): $(ysql -tAc 'SELECT count(*) FROM yb_servers()' | tr -d '\r[:space:]')"
pause

step "2. Create two accounts and transfer 25.00 atomically"
SENDER=$(create_account "Alice-$RUN_ID-$S" "1000.00")
RECEIVER=$(create_account "Bob-$RUN_ID-$S" "100.00")
echo "Alice $SENDER  balance $(balance_of "$SENDER")"
echo "Bob   $RECEIVER  balance $(balance_of "$RECEIVER")"
KEY="pay-$RUN_ID-$S"
FIRST=$(post_transfer "$SENDER" "$RECEIVER" "25.00" "$KEY"); echo "$FIRST"
TRANSFER_ID=$(echo "$FIRST" | json_field transfer_id)
RECEIPT_FILE=$(echo "$FIRST" | grep -o '"receipt":{"file_id":"[^"]*"' | cut -d'"' -f6)
echo "Alice balance $(balance_of "$SENDER")   Bob balance $(balance_of "$RECEIVER")"
echo "Ledger entries for transfer $TRANSFER_ID:"
curl -s "$API/ledger/$TRANSFER_ID"; echo
check "Alice 975.00 and Bob 125.00" '[ "$(balance_of "$SENDER")" = 975.00 ] && [ "$(balance_of "$RECEIVER")" = 125.00 ]'
check "one DEBIT and one CREDIT" '[ "$(curl -s "$API/ledger/$TRANSFER_ID" | grep -o "\"direction\":\"[A-Z]*\"" | sort | tr -d "\n")" = "\"direction\":\"CREDIT\"\"direction\":\"DEBIT\"" ]'
pause

step "3. Repeat the same Idempotency-Key: no second transfer"
SECOND=$(post_transfer "$SENDER" "$RECEIVER" "25.00" "$KEY"); echo "$SECOND"
check "same transfer_id, HTTP 200" '[ "$(echo "$SECOND" | json_field transfer_id)" = "$TRANSFER_ID" ] && echo "$SECOND" | grep -q "HTTP 200"'
check "balances unchanged" '[ "$(balance_of "$SENDER")" = 975.00 ] && [ "$(balance_of "$RECEIVER")" = 125.00 ]'
check "still two ledger entries" '[ "$(curl -s "$API/ledger/$TRANSFER_ID" | grep -o entry_id | wc -l | tr -d " ")" = 2 ]'
pause

step "4. Deterministic receipt and its verified backup"
for _ in $(seq 1 60); do
  T=$(curl -s "$API/transfers/$TRANSFER_ID")
  echo "$T" | grep -q '"status":"RECEIPT_READY"' && curl -s "$API/files/$RECEIPT_FILE" | grep -q '"status":"VERIFIED"' && break
  sleep 1
done
echo "$T"; curl -s "$API/files/$RECEIPT_FILE"; echo
curl -s -L "$API/files/$RECEIPT_FILE/download/original" -o "$WORK/receipt-original.json"
curl -s -L "$API/files/$RECEIPT_FILE/download/backup" -o "$WORK/receipt-backup.json"
run sha256sum "$WORK/receipt-original.json" "$WORK/receipt-backup.json"
run cat "$WORK/receipt-original.json"; echo
run aws_s3 s3 ls "s3://$S3_BUCKET/originals/$RUN_ID/receipts/$TRANSFER_ID.json"
run aws_s3 s3 ls "s3://$S3_BUCKET/backups/$RUN_ID/$RECEIPT_FILE/" --recursive
check "transfer RECEIPT_READY" 'echo "$T" | grep -q RECEIPT_READY'
check "original and backup receipt identical" 'cmp -s "$WORK/receipt-original.json" "$WORK/receipt-backup.json"'
check "receipt names RUN_ID and transfer" 'grep -q "$RUN_ID" "$WORK/receipt-original.json" && grep -q "$TRANSFER_ID" "$WORK/receipt-original.json"'
pause

step "5. Endterm recovery inside the integrated system: lose an original, restore it"
printf 'Final recovery evidence for %s at %s\n' "$RUN_ID" "$S" > "$WORK/sample.txt"
UP=$(curl -s -X POST "$API/files?owner_name=final-demo" -H "X-Admin-Token: $ADMIN_TOKEN" -F "file=@$WORK/sample.txt")
echo "$UP"; FILE_ID=$(echo "$UP" | json_field file_id)
for _ in $(seq 1 45); do curl -s "$API/files/$FILE_ID" | grep -q '"status":"VERIFIED"' && break; sleep 1; done
KEY_ORIG=$(aws_s3 s3api list-objects-v2 --bucket "$S3_BUCKET" --prefix "originals/$RUN_ID/$FILE_ID/" \
  --query 'Contents[0].Key' --output text | tr -d '\r')
run docker compose exec -T api python scripts/simulate_loss.py "$KEY_ORIG"
aws_s3 s3api head-object --bucket "$S3_BUCKET" --key "$KEY_ORIG" >/dev/null 2>&1 \
  && echo "original still exists?!" || echo "head-object: original is gone (404)"
curl -s -X POST "$API/files/$FILE_ID/restore" -H "X-Admin-Token: $ADMIN_TOKEN"; echo
curl -s -L "$API/files/$FILE_ID/download/restored" -o "$WORK/restored.txt"
run sha256sum "$WORK/sample.txt" "$WORK/restored.txt"
check "restored file byte-identical" 'cmp -s "$WORK/sample.txt" "$WORK/restored.txt"'
pause

step "6. Reconciliation"
docker compose exec -T api python scripts/reconcile.py || FAILED=1

step "Result"
[ "$FAILED" = 0 ] && echo "SMOKE TEST PASSED" || echo "SMOKE TEST FAILED (see FAIL lines above)"
echo "Evidence log: $LOG"
