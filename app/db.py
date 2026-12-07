import logging
import time
from pathlib import Path
import psycopg
from psycopg.rows import dict_row
from .config import settings

log = logging.getLogger("db")

def connect():
    return psycopg.connect(settings.database_url, row_factory=dict_row)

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
