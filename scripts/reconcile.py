"""B7 wallet reconciliation for this RUN_ID. Run inside the api container:
    docker compose exec -T api python scripts/reconcile.py

Prints the total balance (transfers move value, they never create or destroy
it), the double-entry invariant, and receipt/backup status. Exits with code 1
if any invariant is broken.
"""
import os
import sys

import psycopg
from psycopg.rows import dict_row

RUN_ID = os.environ["RUN_ID"]
INVARIANT = """
SELECT t.transfer_id, count(*) AS entries,
       count(*) FILTER (WHERE l.direction='DEBIT') AS debits,
       count(*) FILTER (WHERE l.direction='CREDIT') AS credits,
       sum(CASE WHEN l.direction='DEBIT' THEN l.amount ELSE -l.amount END) AS net
FROM transfers t JOIN ledger_entries l USING(transfer_id)
WHERE t.run_id=%s
GROUP BY t.transfer_id
HAVING count(*)<>2
    OR count(*) FILTER (WHERE l.direction='DEBIT')<>1
    OR count(*) FILTER (WHERE l.direction='CREDIT')<>1
    OR sum(CASE WHEN l.direction='DEBIT' THEN l.amount ELSE -l.amount END)<>0
"""

def one(cur, sql, *args):
    cur.execute(sql, args)
    return cur.fetchone()

with psycopg.connect(os.environ["DATABASE_URL"], row_factory=dict_row, connect_timeout=5) as conn, \
        conn.cursor() as cur:
    totals = one(cur, "SELECT count(*) AS accounts, coalesce(sum(balance),0) AS total_balance, "
                      "count(*) FILTER (WHERE balance<0) AS negative FROM accounts WHERE run_id=%s", RUN_ID)
    transfers = one(cur, "SELECT count(*) AS transfers, coalesce(sum(amount),0) AS moved "
                         "FROM transfers WHERE run_id=%s", RUN_ID)
    entries = one(cur, "SELECT count(*) AS n FROM ledger_entries l JOIN transfers t USING(transfer_id) "
                       "WHERE t.run_id=%s", RUN_ID)["n"]
    cur.execute(INVARIANT, (RUN_ID,))
    broken = cur.fetchall()
    cur.execute("SELECT status, count(*) AS n FROM transfers WHERE run_id=%s GROUP BY status "
                "ORDER BY status", (RUN_ID,))
    transfer_status = {r["status"]: r["n"] for r in cur.fetchall()}
    cur.execute("SELECT f.status AS file_status, j.status AS job_status, count(*) AS n "
                "FROM files f LEFT JOIN backup_jobs j USING(file_id) "
                "WHERE f.run_id=%s AND f.file_kind='RECEIPT' GROUP BY 1,2 ORDER BY 1,2", (RUN_ID,))
    receipts = {f"{r['file_status']}/{r['job_status']}": r["n"] for r in cur.fetchall()}

print(f"RUN_ID                     {RUN_ID}")
print(f"accounts                   {totals['accounts']}")
print(f"total balance              {totals['total_balance']:.2f}")
print(f"negative balances          {totals['negative']}")
print(f"transfers                  {transfers['transfers']}  (value moved {transfers['moved']:.2f})")
print(f"ledger entries             {entries}  (expected {2 * transfers['transfers']})")
print(f"invariant violations       {len(broken)}")
print(f"transfer status            {transfer_status}")
print(f"receipts file/job status   {receipts}")
for row in broken[:10]:
    print("  BROKEN", dict(row))

ok = not broken and totals["negative"] == 0 and entries == 2 * transfers["transfers"]
print("RECONCILIATION OK" if ok else "RECONCILIATION FAILED")
sys.exit(0 if ok else 1)
