"""Final-project checks for the wallet, the ledger and receipts.

Runs against the live API inside the api container, like the other tests:
    docker compose exec api pytest -q tests/test_wallet_final.py
Every account it creates has a unique name inside your RUN_ID, so it never
touches the accounts you use for the live demonstration.
"""
import hashlib
import json
import os
import threading
import time
import uuid
from decimal import Decimal

import boto3
import httpx
import psycopg
import pytest

BASE = os.getenv("API_URL", "http://localhost:8000")
TOKEN = os.environ["ADMIN_TOKEN"]
RUN_ID = os.environ["RUN_ID"]
BUCKET = os.environ["S3_BUCKET"]
HEADERS = {"X-Admin-Token": TOKEN}
client = httpx.Client(base_url=BASE, timeout=30)
s3 = boto3.client("s3", endpoint_url=os.getenv("S3_ENDPOINT_URL") or "http://localhost:9000")

def account(name, balance):
    response = client.post("/accounts", headers=HEADERS,
                           json={"owner_name": f"{name}-{uuid.uuid4().hex[:8]}",
                                 "initial_balance": str(balance)})
    assert response.status_code == 201, response.text
    return response.json()["account_id"]

def balance(account_id):
    response = client.get(f"/accounts/{account_id}")
    assert response.status_code == 200, response.text
    return Decimal(response.json()["balance"])

def transfer(sender, receiver, amount, key=None, http=client):
    return http.post("/transfers", headers={**HEADERS, "Idempotency-Key": key or str(uuid.uuid4())},
                     json={"from_account": sender, "to_account": receiver, "amount": str(amount)})

def wait_backed_up(file_id, seconds=60):
    deadline = time.time() + seconds
    while time.time() < deadline:
        body = client.get(f"/files/{file_id}").json()
        if body["file"]["status"] == "BACKED_UP":
            return body
        time.sleep(1)
    pytest.fail(f"Receipt {file_id} was not backed up in {seconds}s")

def test_account_lookup():
    account_id = account("lookup", "12.50")
    assert balance(account_id) == Decimal("12.50")
    assert client.get(f"/accounts/{uuid.uuid4()}").status_code == 404

def test_last_balance_race_cannot_overdraw():
    poor = account("race-poor", 100)
    receivers = [account("race-r1", 0), account("race-r2", 0)]
    start = threading.Barrier(2)
    codes = []

    def send(receiver):
        with httpx.Client(base_url=BASE, timeout=60) as http:
            start.wait()                      # both requests leave at the same moment
            codes.append(transfer(poor, receiver, "80.00", http=http).status_code)

    threads = [threading.Thread(target=send, args=(r,)) for r in receivers]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert sorted(codes) == [201, 409], codes
    assert balance(poor) == Decimal("20.00")
    assert sum(balance(r) for r in receivers) == Decimal("80.00")

def test_idempotent_retry_changes_nothing():
    sender, receiver = account("idem-s", 100), account("idem-r", 0)
    key = f"idem-{uuid.uuid4()}"
    first = transfer(sender, receiver, "25.00", key)
    assert first.status_code == 201, first.text
    before = (balance(sender), balance(receiver))
    second = transfer(sender, receiver, "25.00", key)
    assert second.status_code == 200
    assert second.json()["transfer_id"] == first.json()["transfer_id"]
    assert (balance(sender), balance(receiver)) == before == (Decimal("75.00"), Decimal("25.00"))
    assert len(client.get(f"/ledger/{first.json()['transfer_id']}").json()) == 2

def test_transfers_conserve_total_balance():
    ids = [account("sum-a", 50), account("sum-b", 30), account("sum-c", 20)]
    total_before = sum(balance(a) for a in ids)
    assert transfer(ids[0], ids[1], "12.34").status_code == 201
    assert transfer(ids[1], ids[2], "40.00").status_code == 201
    assert transfer(ids[2], ids[0], "999.00").status_code == 409   # rejected, nothing moves
    assert sum(balance(a) for a in ids) == total_before == Decimal("100.00")

def test_ledger_invariants_hold_for_this_run():
    with psycopg.connect(os.environ["DATABASE_URL"]) as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT t.transfer_id FROM transfers t JOIN ledger_entries l USING(transfer_id) "
            "WHERE t.run_id=%s GROUP BY t.transfer_id "
            "HAVING count(*)<>2 "
            "OR count(*) FILTER (WHERE l.direction='DEBIT')<>1 "
            "OR count(*) FILTER (WHERE l.direction='CREDIT')<>1 "
            "OR sum(CASE WHEN l.direction='DEBIT' THEN l.amount ELSE -l.amount END)<>0",
            (RUN_ID,))
        assert cur.fetchall() == []
        cur.execute("SELECT count(*) FROM transfers t WHERE run_id=%s AND NOT EXISTS "
                    "(SELECT 1 FROM ledger_entries l WHERE l.transfer_id=t.transfer_id)", (RUN_ID,))
        assert cur.fetchone()[0] == 0
        cur.execute("SELECT count(*) FROM accounts WHERE run_id=%s AND balance < 0", (RUN_ID,))
        assert cur.fetchone()[0] == 0

def test_receipt_is_deterministic_and_backed_up():
    sender, receiver = account("rcpt-s", 10), account("rcpt-r", 0)
    posted = transfer(sender, receiver, "3.00")
    assert posted.status_code == 201, posted.text
    transfer_id, file_id = posted.json()["transfer_id"], posted.json()["receipt"]["file_id"]
    details = wait_backed_up(file_id)
    assert details["file"]["file_kind"] == "RECEIPT"
    assert details["backup_job"]["status"] == "VERIFIED"
    assert client.get(f"/transfers/{transfer_id}").json()["status"] == "RECEIPT_READY"

    original = client.get(f"/files/{file_id}/download/original").content
    backup = client.get(f"/files/{file_id}/download/backup").content
    assert hashlib.sha256(original).hexdigest() == hashlib.sha256(backup).hexdigest() \
        == details["file"]["sha256"]

    receipt = json.loads(original)
    assert receipt["run_id"] == RUN_ID and receipt["transfer_id"] == transfer_id
    assert receipt["from_account"] == sender and receipt["to_account"] == receiver
    assert receipt["amount"] == "3.00"
    assert sorted(e["direction"] for e in receipt["ledger"]) == ["CREDIT", "DEBIT"]
    # The key depends only on RUN_ID and transfer_id, so a retried receipt
    # overwrites the same object instead of creating a second one.
    keys = [o["Key"] for o in s3.list_objects_v2(
        Bucket=BUCKET, Prefix=f"originals/{RUN_ID}/receipts/{transfer_id}").get("Contents", [])]
    assert keys == [f"originals/{RUN_ID}/receipts/{transfer_id}.json"]
