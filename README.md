# Campus Wallet, Receipt Backup and Recovery

CSS4004 Distributed and Cloud Computing reference project.

This repository combines two assessments in one system:

- **Endterm pre-defense (40 points):** file upload, S3 catalogue metadata, SHA-256 verification, backup, simulated original loss, and restore.
- **Final project (100 points):** atomic campus-wallet transfers, double-entry ledger entries, deterministic JSON receipts, receipt backup, three YugabyteDB nodes, two backup workers, lease recovery, Raft failure experiments, and a full local Docker Compose deployment.

## Endterm quick start (Windows + Docker Desktop)

Tools: Docker Desktop (WSL 2 backend), Git for Windows (provides **Git Bash**, `curl`, `sha256sum`, `cmp`), and AWS CLI v2 (`winget install Amazon.AWSCLI`). Run every command below in **Git Bash** from the repository root. WSL, Linux and macOS work the same way.

```bash
cp .env.example .env
# Edit .env: RUN_ID (e.g. CWFB-STUDENT07-RUN01), ADMIN_TOKEN (long random string),
# S3_BUCKET (lowercase, e.g. cwfb-student07), AWS_SECRET_ACCESS_KEY (8+ chars).

bash scripts/endterm_setup.sh          # A1 + A2: MinIO, bucket, yb1, api, backup-worker-1
bash scripts/endterm_demo.sh --pause   # A3 + A4 + A5, waits for Enter between steps
```

The demo writes a complete log to `evidence/endterm-demo-<timestamp>.txt`: upload response, catalogue `BACKED_UP` / job `VERIFIED`, S3 listings, hash comparisons, a failed `head-object` after the loss, the restore response, `RESTORE TEST PASSED`, and the pytest result. The admin token is never printed.

Run the extra validation tests (invalid requests fail clearly):

```bash
docker compose exec api pytest -q tests/test_file_validation.py
```

Useful during the defense: MinIO console http://localhost:9001, API docs http://localhost:8000/docs.

Stop the stack with `docker compose down`. Add `-v` only if you want to delete the data volumes too.

### Changes made to the reference code

Every change is a separate commit (`git log --oneline`).

| Change | File | Why |
|---|---|---|
| LF line endings enforced | `.gitattributes` | Windows checkouts would otherwise turn scripts into CRLF and break them in Linux containers |
| `init_db()` retries for up to 60 s | `app/db.py` | The API and worker start before YSQL accepts connections, or both run DDL at once |
| File name sanitised to one safe key segment | `app/main.py` | `../../x` could otherwise escape the `originals/<RUN_ID>/<file_id>/` prefix |
| `owner_name` must be 1–60 characters | `app/main.py` | Empty owners were accepted |
| 503 / 404 / 409 for S3 failures | `app/main.py` | A lost original, a missing backup or MinIO being down returned a bare 500 |
| Restore returns `restored_sha256` | `app/main.py` | The response itself shows that the hashes match |
| Replayed idempotency key returns 200 | `app/main.py` | The reference returned 201, and its own test expected 200 (final project) |
| Ports bound to `127.0.0.1` | `docker-compose.yml` | MinIO, YSQL and the API are not reachable from the local network |
| Validation test suite | `tests/test_file_validation.py` | Covers each of the above |
| Setup and demo scripts | `scripts/endterm_*.sh` | Repeatable A1–A5 run with saved evidence |

### S3 key layout

```text
<S3_BUCKET>/
├── originals/<RUN_ID>/<file_id>/<file name>   uploaded by POST /files
├── backups/<RUN_ID>/<file_id>/<file name>     server-side copy by the worker, checksum-verified
└── restored/<RUN_ID>/<file_id>/<file name>    copy of the backup by POST /files/{id}/restore
```

## Architecture

FastAPI writes wallet and catalogue data to YugabyteDB YSQL. Ordinary uploads and generated wallet receipts are stored in MinIO, a self-hosted S3-compatible object store running on your own machine, under `originals/`. Backup workers copy objects to `backups/`, download them again, and compare SHA-256 hashes before marking jobs `VERIFIED`. Restore copies a verified backup to `restored/` and verifies the restored bytes.

A wallet transaction and its pending receipt metadata commit together in YugabyteDB. Receipt generation and S3 upload happen afterward in a worker. The receipt key and JSON content are deterministic, so retries do not create another financial transaction. Do not claim that YugabyteDB and S3 commit atomically.

## Prerequisites

- Python 3.12
- Docker with Docker Compose
- AWS CLI (used as an S3-compatible client for your local MinIO)
- A local MinIO object store (one Docker container in the Compose file, no cloud account needed)
- At least 8 GB free RAM for the final three-node local cluster
- Git

## Local endterm setup

1. Copy `.env.example` to `.env`.
2. Replace `RUN_ID`, `ADMIN_TOKEN`, `S3_BUCKET`, and the MinIO credential placeholders. Never commit `.env`.
3. Start MinIO and create the bucket using the commands in the lab tutorial (A1).
4. Start one database node, the API, and one worker:

```bash
docker compose up -d yb1
until docker compose exec yb1 postgres/bin/pg_isready -U yugabyte -h yb1; do sleep 2; done
docker compose up --build -d api backup-worker-1
docker compose ps
curl http://localhost:8000/health
```

The health response must contain your own `RUN_ID`.

## Final cluster setup

Set the multi-host connection string in `.env`:

```text
DATABASE_URL=postgresql://yugabyte:yugabyte@yb1:5433,yb2:5433,yb3:5433/yugabyte?target_session_attrs=any
```

Then start the remaining database nodes and second worker:

```bash
docker compose --profile cluster up -d yb2 yb3
docker compose --profile cluster up -d --build api backup-worker-1 backup-worker-2
```

Check membership through `yb_servers()`. Inspect Raft leadership in the YugabyteDB tablet UI. Leadership is per tablet; there is not one global database leader.

## Main API routes

| Method | Route | Purpose |
|---|---|---|
| GET | `/health` | Check YugabyteDB, MinIO (S3), and `RUN_ID` |
| POST | `/accounts` | Create a wallet account |
| GET | `/accounts` | List accounts for the current run |
| POST | `/transfers` | Make an idempotent atomic transfer |
| GET | `/transfers/{transfer_id}` | Read a transfer and receipt metadata |
| GET | `/ledger/{transfer_id}` | Read its DEBIT and CREDIT entries |
| POST | `/files` | Upload an ordinary file |
| GET | `/files` | List catalogue records for the current run |
| GET | `/files/{file_id}` | Read file and backup-job status |
| GET | `/files/{file_id}/download/{copy_kind}` | Download `original`, `backup`, or `restored` |
| POST | `/files/{file_id}/restore` | Restore from a verified backup |

Mutating routes require `X-Admin-Token`. Transfers also require a unique `Idempotency-Key` containing 3–100 characters.

## Integration tests

Run tests only against your own environment and test `RUN_ID`:

```bash
docker compose exec api pytest -q tests/test_integration.py
```

For the short endterm defense, run only:

```bash
docker compose exec api pytest -q tests/test_integration.py::test_upload_backup_loss_and_restore
```

The recovery test deletes only the original object in MinIO. Never delete the backup during the loss exercise.

## Load test

Set `SENDER_ID` and `RECEIVER_ID` to funded accounts with enough balance for every request. Use small transfers and unique idempotency keys:

```bash
export API_URL=http://localhost:8000
export SENDER_ID='your-sender-uuid'
export RECEIVER_ID='your-receiver-uuid'
export REQUEST_COUNT=50
export CONCURRENCY=5
docker compose exec -e API_URL -e ADMIN_TOKEN -e SENDER_ID -e RECEIVER_ID \
-e REQUEST_COUNT -e CONCURRENCY \
api python scripts/load_transfers.py
```

Run load tests only against your own local deployment. Save raw output for the report.

## Evidence and submission

Keep these directories in your repository:

- `evidence/`: run manifest, raw test output, SQL results, checksum comparisons, deployment identifiers, and failure experiment records.
- `report/`: concise endterm summary or final report.
- `slides/`: five endterm slides or 10–12 final slides.

Every final screenshot and report must be traceable to the same `RUN_ID` and Git commit. Do not invent successful writes during quorum loss or copy performance values from another run.

## Deployment summary

Deploy the same Compose file from your final Git tag on your own machine with docker compose --profile cluster up -d --build and the settings from .env. The MinIO object store ships in the same Compose stack, so no extra services are needed; keep strong MinIO credentials in .env and never commit them. Everything stays local: the API listens on http://localhost:8000, MinIO on http://localhost:9000, and the database and workers communicate over the private Compose network.

Persistent Docker volumes are not backups. The three database containers on one host demonstrate container/process failure, not host-level high availability.

## Security and integrity rules

- Never commit credentials, tokens, private keys, or `.env`.
- Do not expose ports 5433, 7000, 9000, or 15433 publicly.
- Keep the stack local: do not forward or expose its ports beyond your own machine.
- Recover the cluster fully between destructive experiments.
- Record software versions and disclose AI assistance.
- You must understand and be able to modify every part of the submitted code.

The source is syntax-checked reference code. Each student must run their own integration, recovery, failure, and deployment tests and submit actual results.
