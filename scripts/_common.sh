# Shared helpers for endterm_setup.sh and endterm_demo.sh.
# Works in Git Bash (Windows), WSL, Linux and macOS.

set -euo pipefail
export MSYS_NO_PATHCONV=1          # stop Git Bash rewriting "originals/..." args
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"   # AWS CLI needs a region, MinIO ignores it
API="http://localhost:8000"
S3_LOCAL="http://localhost:9000"

cd "$(dirname "$0")/.."

load_env() {
  if [ ! -f .env ]; then
    echo "ERROR: .env not found. Run: cp .env.example .env  and fill in your values." >&2
    exit 1
  fi
  # tr strips Windows CRLF endings, which would otherwise end up inside the values.
  set -a; source <(tr -d '\r' < .env); set +a
  case "$RUN_ID" in
    CWFB-STUDENT01-RUN01|CWFB-DEFAULT-RUN|"")
      echo "ERROR: set your own RUN_ID in .env (not the example value)." >&2; exit 1;;
  esac
  case "$ADMIN_TOKEN" in
    replace-with-a-long-random-secret|"")
      echo "ERROR: set a real ADMIN_TOKEN in .env." >&2; exit 1;;
  esac
}

require() {
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: '$tool' is not installed or not on PATH." >&2; exit 1; }
  done
}

step() { printf '\n\033[1;36m=== %s ===\033[0m\n' "$*"; }
run()  { printf '\033[2m$ %s\033[0m\n' "$*"; "$@"; }

# Read one "key":"value" string field from a flat JSON response (no jq/python needed).
json_field() { { grep -o "\"$1\":\"[^\"]*\"" || true; } | head -n 1 | cut -d'"' -f4; }

# All "status" values in order: first is file.status, last is backup_job.status.
statuses() { { grep -o '"status":"[A-Z_]*"' || true; } | cut -d'"' -f4; }

aws_s3() { aws --endpoint-url "$S3_LOCAL" "$@"; }

# ---------- final-project helpers ----------
# The cluster profile adds yb2, yb3 and backup-worker-2 to every compose command.
export COMPOSE_PROFILES="${COMPOSE_PROFILES:-cluster}"

now() { date '+%H:%M:%S'; }
stamp() { date '+%Y%m%d-%H%M%S'; }

# SQL through yb1 with a hard time limit, so a cluster without quorum cannot hang the script.
ysql() { timeout "${YSQL_TIMEOUT:-25}" docker compose exec -T yb1 bin/ysqlsh -h yb1 -U yugabyte -d yugabyte "$@"; }

ensure_bucket() {
  if aws_s3 s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1; then
    echo "bucket $S3_BUCKET already exists"
  else
    run aws_s3 s3api create-bucket --bucket "$S3_BUCKET"
  fi
  run aws_s3 s3api put-bucket-versioning --bucket "$S3_BUCKET" --versioning-configuration Status=Enabled
}

wait_health() {   # wait_health [seconds] -> prints the health response
  local limit="${1:-120}" start=$SECONDS
  until curl -sf -m 10 "$API/health" >/dev/null; do
    (( SECONDS - start > limit )) && { echo "health not OK after ${limit}s"; return 1; }
    sleep 2
  done
  curl -s -m 10 "$API/health"; echo
}

# create_account <name> <balance> -> prints the account_id
create_account() {
  curl -s -m 30 -X POST "$API/accounts" -H "X-Admin-Token: $ADMIN_TOKEN" \
    -H 'Content-Type: application/json' \
    -d "{\"owner_name\":\"$1\",\"initial_balance\":\"$2\"}" | json_field account_id
}

# post_transfer <from> <to> <amount> <key> -> prints body + [HTTP code]
post_transfer() {
  curl -s -m 60 -w "  [HTTP %{http_code}]" -X POST "$API/transfers" \
    -H "X-Admin-Token: $ADMIN_TOKEN" -H "Idempotency-Key: $4" -H 'Content-Type: application/json' \
    -d "{\"from_account\":\"$1\",\"to_account\":\"$2\",\"amount\":\"$3\"}"
}

balance_of() { curl -s -m 30 "$API/accounts/$1" | json_field balance; }

# Start a tee'd evidence log: start_log <name>
start_log() {
  mkdir -p evidence
  LOG="evidence/$1-$(stamp).txt"
  exec > >(tee "$LOG") 2>&1
  echo "RUN_ID=$RUN_ID  commit=$(git rev-parse --short HEAD 2>/dev/null || echo n/a)  started=$(date '+%Y-%m-%d %H:%M:%S %z')"
}
