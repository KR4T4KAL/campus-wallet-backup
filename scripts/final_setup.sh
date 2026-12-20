#!/usr/bin/env bash
# B1: grow the endterm system into the final topology and check it.
#   MinIO + bucket, yb1, then yb2 and yb3 join yb1, then api + two workers.
# Safe to run again at any time: running services are left alone.
# Usage: bash scripts/final_setup.sh
source "$(dirname "$0")/_common.sh"
load_env
require docker curl aws
start_log final-setup

case "$DATABASE_URL" in
  *yb2*yb3*) ;;
  *) echo "WARNING: DATABASE_URL lists only one node. For the final set it to"
     echo "  postgresql://yugabyte:yugabyte@yb1:5433,yb2:5433,yb3:5433/yugabyte?target_session_attrs=any";;
esac

step "MinIO and the private bucket"
run docker compose up -d minio
for _ in $(seq 1 45); do aws_s3 s3api list-buckets >/dev/null 2>&1 && break; sleep 2; done
ensure_bucket

step "yb1, then yb2 and yb3 join it"
run docker compose up -d yb1
until docker compose exec -T yb1 postgres/bin/pg_isready -U yugabyte -h yb1 >/dev/null 2>&1; do sleep 2; done
run docker compose up -d yb2 yb3
printf 'waiting for 3 nodes in yb_servers()'
for _ in $(seq 1 90); do
  n=$(ysql -tAc 'SELECT count(*) FROM yb_servers()' 2>/dev/null | tr -d '\r[:space:]' || true)
  [ "$n" = 3 ] && break
  printf '.'; sleep 4
done; echo " ($n nodes)"
run ysql -c 'SELECT host,port,node_type,cloud,region,zone FROM yb_servers() ORDER BY host;'
run docker compose exec -T yb1 bin/yugabyted status --base_dir=/home/yugabyte/yb_data
echo "Effective isolation level for READ COMMITTED transactions:"
ysql -tAc "SET default_transaction_isolation='read committed'; SHOW yb_effective_transaction_isolation_level;" 2>&1 | tr -d '\r' || true

step "API and both backup workers"
run docker compose up -d --build api backup-worker-1 backup-worker-2
wait_health 180
run docker compose ps
echo
echo "Setup finished. YugabyteDB UI: http://localhost:15433   MinIO console: http://localhost:9001"
echo "Evidence log: $LOG"
