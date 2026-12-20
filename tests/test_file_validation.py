"""Endterm checks that invalid file requests fail clearly.

Runs against the live API, like tests/test_integration.py:
    docker compose exec api pytest -q tests/test_file_validation.py
"""
import hashlib
import os
import time
import uuid

import boto3
import httpx
import pytest

BASE = os.getenv("API_URL", "http://localhost:8000")
TOKEN = os.environ["ADMIN_TOKEN"]
RUN_ID = os.environ["RUN_ID"]
BUCKET = os.environ["S3_BUCKET"]
HEADERS = {"X-Admin-Token": TOKEN}
client = httpx.Client(base_url=BASE, timeout=30)
s3 = boto3.client("s3", endpoint_url=os.getenv("S3_ENDPOINT_URL") or "http://localhost:9000")
UNKNOWN = "00000000-0000-0000-0000-000000000000"

def upload(name="v.txt", content=b"validation", owner="pytest", headers=HEADERS):
    return client.post("/files", params={"owner_name": owner},
                       files={"file": (name, content)}, headers=headers)

def wait_backed_up(file_id, seconds=45):
    deadline = time.time() + seconds
    while time.time() < deadline:
        body = client.get(f"/files/{file_id}").json()
        if body["file"]["status"] == "BACKED_UP":
            return body
        time.sleep(1)
    pytest.fail(f"File {file_id} was not backed up in {seconds}s")

def test_upload_requires_admin_token():
    assert upload(headers={}).status_code == 401
    assert upload(headers={"X-Admin-Token": "wrong"}).status_code == 401

def test_upload_rejects_empty_file():
    response = upload(content=b"")
    assert response.status_code == 422
    assert "Empty" in response.json()["detail"]

def test_upload_rejects_file_over_5_mib():
    response = upload(content=b"x" * (5 * 1024 * 1024 + 1))
    assert response.status_code == 413

def test_upload_rejects_missing_file_and_owner():
    assert client.post("/files", headers=HEADERS).status_code == 422
    assert upload(owner="").status_code == 422

def test_path_traversal_name_stays_inside_prefix():
    response = upload(name="../../escape.txt")
    assert response.status_code == 201, response.text
    file_id = response.json()["file_id"]
    record = client.get(f"/files/{file_id}").json()["file"]
    assert record["original_name"] == "escape.txt"
    keys = [o["Key"] for o in s3.list_objects_v2(
        Bucket=BUCKET, Prefix=f"originals/{RUN_ID}/{file_id}/").get("Contents", [])]
    assert keys == [f"originals/{RUN_ID}/{file_id}/escape.txt"]

def test_upload_records_size_and_sha256():
    content = f"catalogue check {uuid.uuid4()}".encode()
    response = upload(content=content)
    record = client.get(f"/files/{response.json()['file_id']}").json()["file"]
    assert record["size_bytes"] == len(content)
    assert record["sha256"] == hashlib.sha256(content).hexdigest()
    assert record["run_id"] == RUN_ID

def test_unknown_or_malformed_ids_fail_clearly():
    assert client.get(f"/files/{UNKNOWN}").status_code == 404
    assert client.get("/files/not-a-uuid").status_code == 422
    assert client.get(f"/files/{UNKNOWN}/download/everything").status_code == 422
    assert client.post(f"/files/{UNKNOWN}/restore", headers=HEADERS).status_code == 404
    assert client.post(f"/files/{UNKNOWN}/restore").status_code == 401

def test_lost_original_reports_404_then_restore_works():
    response = upload(content=f"loss check {uuid.uuid4()}".encode())
    file_id = response.json()["file_id"]
    wait_backed_up(file_id)
    record = client.get(f"/files/{file_id}").json()["file"]
    s3.delete_object(Bucket=BUCKET, Key=f"originals/{RUN_ID}/{file_id}/{record['original_name']}")
    missing = client.get(f"/files/{file_id}/download/original")
    assert missing.status_code == 404
    assert "missing" in missing.json()["detail"]
    restored = client.post(f"/files/{file_id}/restore", headers=HEADERS)
    assert restored.status_code == 200, restored.text
    assert restored.json()["restored_sha256"] == response.json()["sha256"]
