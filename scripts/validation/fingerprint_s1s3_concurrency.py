#!/usr/bin/env python3
"""Two-session advisory-lock probe for curriculum publish (S1+S3).

Holds the T Level publish lock in session 1 and checks that session 2 cannot
take the same key but can take a Unit 3 key. Rolls both sessions back.
"""

from __future__ import annotations

import os
import sys

import psycopg2

LOCK_A = "curriculum-publication:tlevel-software-development:t-level-digital-software-development"
LOCK_B = "curriculum-publication:unit-3-cyber-security:ocr-level-3-it"


def connect():
    return psycopg2.connect(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=os.environ.get("PGPORT", "56322"),
        user=os.environ.get("PGUSER", "postgres"),
        password=os.environ.get("PGPASSWORD", "postgres"),
        dbname=os.environ.get("PGDATABASE", "postgres"),
    )


def main() -> int:
    a = connect()
    b = connect()
    a.autocommit = False
    b.autocommit = False
    ca, cb = a.cursor(), b.cursor()
    ca.execute(
        "select pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(%s, 0))",
        [LOCK_A],
    )
    cb.execute(
        "select pg_catalog.pg_try_advisory_lock(pg_catalog.hashtextextended(%s, 0))",
        [LOCK_A],
    )
    same = cb.fetchone()[0]
    cb.execute(
        "select pg_catalog.pg_try_advisory_lock(pg_catalog.hashtextextended(%s, 0))",
        [LOCK_B],
    )
    other = cb.fetchone()[0]
    a.rollback()
    b.rollback()
    a.close()
    b.close()
    print(
        {
            "same_hub_try_lock": same,
            "other_hub_try_lock": other,
            "ok": (same is False) and (other is True),
        }
    )
    return 0 if (same is False and other is True) else 1


if __name__ == "__main__":
    sys.exit(main())
