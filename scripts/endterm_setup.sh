#!/usr/bin/env bash
# Endterm A1 + A2 in one go: MinIO, bucket, yb1, API and backup-worker-1.
# Usage (from the repository root, in Git Bash / WSL / Linux / macOS):
#   bash scripts/endterm_setup.sh
source "$(dirname "$0")/_common.sh"
load_env
require docker curl aws

step "A1. Start MinIO (S3-compatible object store)"
run docker compose up -d minio
printf 'waiting for MinIO'
until curl -sf "$S3_LOCAL/minio/health/live" >/dev/null; do printf '.'; sleep 2; done; echo ' ready'

step "A1. Create the private bucket and enable versioning"
if aws_s3 s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1; then
  echo "bucket $S3_BUCKET already exists"
else
  run aws_s3 s3api create-bucket --bucket "$S3_BUCKET"
fi
run aws_s3 s3api put-bucket-versioning --bucket "$S3_BUCKET" \
  --versioning-configuration Status=Enabled

step "A2. Start YugabyteDB node yb1"
run docker compose up -d yb1
printf 'waiting for YSQL'
until docker compose exec -T yb1 postgres/bin/pg_isready -U yugabyte -h yb1 >/dev/null 2>&1; do
  printf '.'; sleep 2
done; echo ' ready'

step "A2. Build and start the API and backup-worker-1"
run docker compose up --build -d api backup-worker-1
printf 'waiting for /health'
for _ in $(seq 1 60); do
  curl -sf "$API/health" >/dev/null && break
  printf '.'; sleep 2
done; echo
run docker compose ps
run curl -s "$API/health"; echo
echo
echo "Setup finished. MinIO console: http://localhost:9001 (log in with your .env credentials)"
