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
