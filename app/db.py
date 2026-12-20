import logging
import time
from pathlib import Path
import psycopg
from psycopg.rows import dict_row
from .config import settings

log = logging.getLogger("db")

def connect():
    """Open a connection with a connect timeout and a per-statement timeout.

    With a multi-host DATABASE_URL (yb1,yb2,yb3), libpq tries the next host
    when one is down; connect_timeout bounds each attempt. statement_timeout
    makes a query fail with an error instead of hanging when the tablets it
    needs have no Raft leader (for example, two of three nodes stopped).
    """
    return psycopg.connect(
        settings.database_url,
        row_factory=dict_row,
        connect_timeout=settings.db_connect_timeout_seconds,
        options=f"-c statement_timeout={settings.db_statement_timeout_ms}",
    )

def init_db(attempts=30, delay_seconds=2):
    """Create the schema, retrying while YugabyteDB is still starting.

    The API and the worker both call this at startup. YSQL may refuse
    connections for a few seconds after the container starts, and two
    processes running CREATE TABLE IF NOT EXISTS at the same moment can
    hit a catalog-version conflict, so a short retry loop makes startup
    reliable instead of depending on the container restart policy.
    """
    schema = Path(__file__).with_name("schema.sql").read_text()
    for attempt in range(1, attempts + 1):
        try:
            with connect() as conn:
                with conn.cursor() as cur:
                    # DDL on a fresh multi-node cluster can take longer than the
                    # normal request timeout, so lift it for schema creation only.
                    cur.execute("SET statement_timeout = 0")
                    cur.execute(schema)
                conn.commit()
            return
        except psycopg.Error as exc:
            if attempt == attempts:
                raise
            log.warning("init_db attempt %s/%s failed: %s", attempt, attempts,
                        type(exc).__name__)
            time.sleep(delay_seconds)

def money(value):
    return f"{value:.2f}"
