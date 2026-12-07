#!/usr/bin/env bash
# Endterm A3 + A4 + A5 live demonstration, with evidence saved to evidence/.
#   upload -> catalogue + SHA-256 -> verified backup -> delete original
#   -> restore from backup -> byte-identical check -> integration test
#
# Usage (stack must already be running, see scripts/endterm_setup.sh):
#   bash scripts/endterm_demo.sh            # runs straight through
#   bash scripts/endterm_demo.sh --pause    # waits for Enter between steps (live defense)
source "$(dirname "$0")/_common.sh"
load_env
require docker curl aws sha256sum cmp

PAUSE=0; [ "${1:-}" = "--pause" ] && PAUSE=1
pause() { [ "$PAUSE" = 1 ] && { read -r -p "[Enter] to continue..." _ </dev/tty; } || true; }

STAMP=$(date +%Y%m%d-%H%M%S)
WORK="demo-work/$STAMP"; mkdir -p "$WORK" evidence
LOG="evidence/endterm-demo-$STAMP.txt"
exec > >(tee "$LOG") 2>&1     # everything below is also written to the evidence log

step "Run information"
echo "RUN_ID      : $RUN_ID"
echo "Git commit  : $(git rev-parse --short HEAD 2>/dev/null || echo n/a)"
echo "Started at  : $(date '+%Y-%m-%d %H:%M:%S %z')"
run curl -s "$API/health"; echo
run docker compose ps
pause

step "A3. Create a sample file containing the RUN_ID and upload it"
printf 'Campus recovery evidence for %s\n' "$RUN_ID" > "$WORK/sample.txt"
cat "$WORK/sample.txt"
UPLOAD=$(curl -s -X POST "$API/files?owner_name=student-a" \
  -H "X-Admin-Token: $ADMIN_TOKEN" -F "file=@$WORK/sample.txt")
echo "$UPLOAD"
FILE_ID=$(echo "$UPLOAD" | json_field file_id)
EXPECTED_SHA=$(echo "$UPLOAD" | json_field sha256)
[ -n "$FILE_ID" ] || { echo "Upload failed"; exit 1; }
echo "FILE_ID=$FILE_ID"
run sha256sum "$WORK/sample.txt"
pause

step "A3. Wait for the backup worker: file BACKED_UP, job VERIFIED"
for _ in $(seq 1 45); do
  DETAILS=$(curl -s "$API/files/$FILE_ID")
  FILE_STATUS=$(echo "$DETAILS" | statuses | head -n 1)
  JOB_STATUS=$(echo "$DETAILS" | statuses | tail -n 1)
  [ "$FILE_STATUS" = BACKED_UP ] && [ "$JOB_STATUS" = VERIFIED ] && break
  sleep 1
done
echo "$DETAILS"
echo "file.status=$FILE_STATUS  backup_job.status=$JOB_STATUS"
[ "$JOB_STATUS" = VERIFIED ] || { echo "Backup was not verified in time"; exit 1; }
run docker compose logs --tail=20 backup-worker-1
pause

step "A3. Verify the S3 objects independently with the AWS CLI"
run aws_s3 s3 ls "s3://$S3_BUCKET/originals/$RUN_ID/$FILE_ID/" --recursive
run aws_s3 s3 ls "s3://$S3_BUCKET/backups/$RUN_ID/$FILE_ID/" --recursive
run aws_s3 s3 cp "s3://$S3_BUCKET/backups/$RUN_ID/$FILE_ID/sample.txt" "$WORK/backup-copy.txt" --no-progress
run sha256sum "$WORK/sample.txt" "$WORK/backup-copy.txt"
echo "Anonymous (unsigned) request straight to MinIO must be refused:"
ANON=$(curl -s -o /dev/null -w '%{http_code}' "$S3_LOCAL/$S3_BUCKET/backups/$RUN_ID/$FILE_ID/sample.txt")
echo "HTTP $ANON (403 = private bucket, objects not publicly accessible)"
pause

step "A4. Simulate loss: delete ONLY the original object"
ORIGINAL_KEY=$(aws_s3 s3api list-objects-v2 --bucket "$S3_BUCKET" \
  --prefix "originals/$RUN_ID/$FILE_ID/" --query 'Contents[0].Key' --output text | tr -d '\r')
echo "ORIGINAL_KEY=$ORIGINAL_KEY"
run docker compose exec -T api python scripts/simulate_loss.py "$ORIGINAL_KEY"
echo "head-object on the original (an error here is the expected result):"
aws_s3 s3api head-object --bucket "$S3_BUCKET" --key "$ORIGINAL_KEY" || echo "-> original is gone (expected)"
echo "API download of the original:"
curl -s "$API/files/$FILE_ID/download/original"; echo
echo "Backup is still there:"
run aws_s3 s3 ls "s3://$S3_BUCKET/backups/$RUN_ID/$FILE_ID/" --recursive
pause

step "A4. Restore from the verified backup and prove identical bytes"
curl -s -X POST "$API/files/$FILE_ID/restore" -H "X-Admin-Token: $ADMIN_TOKEN"; echo
run curl -s -L "$API/files/$FILE_ID/download/restored" -o "$WORK/restored-copy.txt"
run sha256sum "$WORK/sample.txt" "$WORK/restored-copy.txt"
echo "catalogue sha256 at upload: $EXPECTED_SHA"
if cmp "$WORK/sample.txt" "$WORK/restored-copy.txt"; then
  echo 'RESTORE TEST PASSED'
else
  echo 'RESTORE TEST FAILED'; exit 1
fi
run curl -s "$API/files/$FILE_ID"; echo
pause

step "A5. Endterm integration test inside the API container"
run docker compose exec -T api pytest -q tests/test_integration.py::test_upload_backup_loss_and_restore

step "Done"
echo "Finished at : $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Evidence log: $LOG"
echo "Work files  : $WORK"
