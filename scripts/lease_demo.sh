#!/usr/bin/env bash
# B5: backup-worker lease recovery with two workers.
#
#   crash  worker-1 claims a job and is killed (SIGKILL) mid-job. Its 15 s lease
#          expires, worker-2 reclaims the job (attempts 1 -> 2) and verifies it.
#   stale  worker-1 claims a job and is frozen (docker pause). worker-2 reclaims
#          and completes it. worker-1 is then unfrozen and finishes its copy, but
#          its completion UPDATE requires worker_id='worker-1' AND status='RUNNING',
#          matches 0 rows, and is ignored: no duplicate completion.
#
# Workers run with WORKER_DELAY_SECONDS=10 during the demo (time to interrupt
# them) and are reset to the .env value afterwards.
# `docker compose kill` is used instead of `stop`: the worker is PID 1 in its
# container and ignores SIGTERM, so `stop` would let it finish the job during
# Docker's 10 s grace period, which is not a crash.
# Usage: bash scripts/lease_demo.sh [crash|stale|both]   (default both)
source "$(dirname "$0")/_common.sh"
load_env
require docker curl
MODE="${1:-both}"
start_log "lease-demo-$MODE"
DELAY=10

job_line() {  # one line describing the backup job of file $1
  local body; body=$(curl -s -m 10 "$API/files/$1")
  local st; st=$(echo "$body" | statuses | tail -n 1)
  local wk; wk=$(echo "$body" | json_field worker_id)
  local at; at=$(echo "$body" | grep -o '"attempts":[0-9]*' | cut -d: -f2)
  echo "$st ${wk:-none} ${at:-0}"
}

snapshot() {
  ysql -c "SELECT j.status, j.worker_id, j.attempts, j.lease_until, now() AS db_now, j.last_error
           FROM backup_jobs j WHERE j.file_id='$1';" || true
}

workers_with_delay() {
  WORKER_DELAY_SECONDS=$1 docker compose up -d --force-recreate backup-worker-1 backup-worker-2 >/dev/null
  sleep 6   # let both workers start and run init_db
  echo "$(now) workers recreated with WORKER_DELAY_SECONDS=$1"
}

claim_by_worker1() {  # uploads files until worker-1 is the one holding a job; prints the file_id
  for try in 1 2 3 4 5 6; do
    printf 'lease demo %s try %s %s\n' "$RUN_ID" "$try" "$(date +%s%N)" > "$WORK/lease.txt"
    local resp fid
    resp=$(curl -sS -m 30 -X POST "$API/files?owner_name=lease-demo" \
      -H "X-Admin-Token: $ADMIN_TOKEN" -F "file=@$WORK/lease.txt" 2>&1)
    fid=$(echo "$resp" | json_field file_id)
    [ -n "$fid" ] || { echo "upload failed: $resp" >&2; return 1; }
    local taken=""
    for _ in $(seq 1 30); do
      read -r st wk at <<<"$(job_line "$fid")"
      if [ "$st" = RUNNING ]; then
        if [ "$wk" = worker-1 ]; then echo "$fid"; return 0; fi
        # worker-2 is now busy for DELAY seconds, so the next upload goes to worker-1
        echo "$(now) try $try: worker-2 took file $fid first; uploading another" >&2
        taken=yes; break
      fi
      sleep 0.5
    done
    [ -n "$taken" ] || sleep 3
  done
  return 1
}

watch_until_verified() {  # print every change of status/worker/attempts until VERIFIED
  local fid=$1 last="" line
  for _ in $(seq 1 60); do
    line=$(job_line "$fid")
    [ "$line" != "$last" ] && { echo "$(now)  status/worker/attempts: $line"; last=$line; }
    [[ "$line" == VERIFIED* ]] && return 0
    sleep 1
  done
  return 1
}

run_phase() {  # run_phase crash|stale
  local phase=$1
  step "Phase '$phase': wait until worker-1 holds a job"
  FILE=$(claim_by_worker1) || { echo "worker-1 never claimed a job"; return 1; }
  echo "$(now)  file $FILE claimed: $(job_line "$FILE")"
  snapshot "$FILE"

  if [ "$phase" = crash ]; then
    step "Crash worker-1 mid-job (SIGKILL)"
    run docker compose kill backup-worker-1
  else
    step "Freeze worker-1 mid-job (docker pause = a stalled process)"
    run docker compose pause backup-worker-1
  fi
  echo "$(now)  worker-1 is out; its lease runs out within ${LEASE_SECONDS:-15} s"

  step "Watch worker-2 reclaim the stale job"
  watch_until_verified "$FILE" || echo "job not VERIFIED within 60 s"
  snapshot "$FILE"
  echo "worker-2 log lines for this file:"
  docker compose logs --no-log-prefix backup-worker-2 2>&1 | grep "$FILE" || true

  if [ "$phase" = stale ]; then
    step "Unfreeze worker-1: its late completion must be ignored"
    run docker compose unpause backup-worker-1
    for _ in $(seq 1 25); do
      docker compose logs --no-log-prefix backup-worker-1 2>&1 | grep -q "completion ignored.*" && break
      sleep 1
    done
    docker compose logs --no-log-prefix --since 2m backup-worker-1 2>&1 | grep -E "completion ignored|backup verified" || true
    echo "Job after worker-1 finished its stale copy (must still be VERIFIED by worker-2):"
    snapshot "$FILE"
  else
    step "Bring worker-1 back (both workers recreated with the demo delay)"
    workers_with_delay "$DELAY"
  fi
}

drain_queue() {  # the demo job must be the only work, so let old jobs finish first
  local n
  for _ in $(seq 1 60); do
    n=$(ysql -tAc "SELECT (SELECT count(*) FROM backup_jobs WHERE status IN ('PENDING','RUNNING'))
                        + (SELECT count(*) FROM files WHERE file_kind='RECEIPT' AND original_key IS NULL)" \
        | tr -d '\r[:space:]')
    [ "$n" = 0 ] && { echo "$(now) backup queue is empty"; return 0; }
    echo "$(now) waiting for $n queued backup/receipt jobs to finish"
    sleep 5
  done
  echo "queue did not drain; continuing anyway"
}

WORK="demo-work/lease-$(stamp)"; mkdir -p "$WORK"   # inside the project: native Windows curl cannot open /tmp paths
step "Make sure the backup queue is empty (workers at normal speed)"
workers_with_delay "${WORKER_DELAY_SECONDS:-0}"
drain_queue
workers_with_delay "$DELAY"
case "$MODE" in
  crash) run_phase crash ;;
  stale) run_phase stale ;;
  *)     run_phase crash; run_phase stale ;;
esac

step "Reset the workers to normal speed"
workers_with_delay "${WORKER_DELAY_SECONDS:-0}"
rm -rf "$WORK"
echo "Evidence log: $LOG"
