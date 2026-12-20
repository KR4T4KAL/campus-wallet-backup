# Deployment guide (B8)

The whole system runs on one machine with Docker Compose. These steps deploy it from the tagged release, not from a working folder.

## 1. Prepare the machine

- Docker Desktop running, about 8 GB of free RAM for three YugabyteDB nodes, MinIO, the API and two workers. Watch `docker stats`.
- Stop any other copy of the stack first (`docker compose down` in that folder) so ports 8000, 9000, 9001, 5433 and 15433 are free.
- Everything is bound to `127.0.0.1`: nothing is reachable from the network.

## 2. Clean checkout of the release tag

Clone into a folder **with the same name** (`campus-wallet-backup`), so Compose uses the same project name and therefore the same persistent volumes:

```bash
mkdir -p /c/deploy && cd /c/deploy
git clone https://github.com/<your-user>/campus-wallet-backup.git
cd campus-wallet-backup
git checkout final-release
cp .env.example .env
notepad .env      # RUN_ID, ADMIN_TOKEN, S3_BUCKET, MinIO credentials, three-node DATABASE_URL
```

`.env` is never committed. All settings live there: `RUN_ID`, `ADMIN_TOKEN`, `S3_BUCKET`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `DATABASE_URL`, `COMPOSE_PROFILES=cluster`.

## 3. Start the full topology

```bash
bash scripts/final_setup.sh
```

Equivalent to `docker compose --profile cluster up -d --build` plus waiting for the bucket, the three nodes and `/health`.

Check: `docker compose ps` shows **7 services** (yb1, yb2, yb3, minio, api, backup-worker-1, backup-worker-2) and `curl http://localhost:8000/health` returns your RUN_ID.

## 4. Smoke test

```bash
bash scripts/final_demo.sh
```

Health, transfer, idempotent retry, receipt backup with matching hashes, loss + restore, reconciliation. It must end with `SMOKE TEST PASSED`.

## 5. Persistent volumes and redeploy

```bash
docker volume ls | grep campus-wallet-backup     # yb1-data, yb2-data, yb3-data, minio-data
docker compose exec -T api python scripts/reconcile.py > evidence/before-redeploy.txt
docker compose --profile cluster down            # removes containers, keeps volumes
docker compose --profile cluster up -d
bash scripts/final_setup.sh                       # waits until everything is healthy again
docker compose exec -T api python scripts/reconcile.py > evidence/after-redeploy.txt
diff evidence/before-redeploy.txt evidence/after-redeploy.txt && echo "DATA SURVIVED REDEPLOY"
```

Never use `down -v`: it deletes the volumes and all data.

## 6. Evidence to keep

Smoke-test log, `git rev-parse HEAD`, `docker compose ps`, `docker compose logs --tail=50 api backup-worker-1 backup-worker-2`, and the before/after reconciliation.

## Limits of this deployment

A Docker volume survives container replacement, not host loss or `down -v`. The receipt backups in MinIO and the restore procedure are a separate recovery mechanism. Three database containers on one host show process/container failure, not host-level high availability. The same Compose file moves to a server unchanged; only the host differs.
