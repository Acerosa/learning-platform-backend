#!/usr/bin/env python3
"""Cold/warm local S1+S3 timings. Separate rolled-back transactions. PGPASSWORD from env."""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

import psycopg2

HUB_PKG = Path(
    "/agent/repos/tlevel-software-development-hub/content/tlevel-software-development/package.json"
)


def connect():
    return psycopg2.connect(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=os.environ.get("PGPORT", "56322"),
        user=os.environ.get("PGUSER", "postgres"),
        password=os.environ.get("PGPASSWORD", ""),
        dbname=os.environ.get("PGDATABASE", "postgres"),
    )


def run_pass(label: str, pkg: str, version: str) -> dict:
    conn = connect()
    conn.autocommit = False
    cur = conn.cursor()
    cur.execute("set local statement_timeout = '0'")
    row = {"pass": label}

    def ms(fn):
        t = time.perf_counter()
        fn()
        return round((time.perf_counter() - t) * 1000.0, 2)

    row["validate_ms"] = ms(
        lambda: cur.execute("select platform.validate_curriculum_package(%s::jsonb)", [pkg])
    )
    t = time.perf_counter()
    cur.execute("select count(*) from platform.package_question_fingerprints(%s::jsonb)", [pkg])
    row["s3_keys"] = cur.fetchone()[0]
    row["s3_ms"] = round((time.perf_counter() - t) * 1000.0, 2)
    row["legacy_fp50_ms"] = ms(
        lambda: (
            cur.execute(
                "select learning.published_question_fingerprint('missing','0.1.0','Q') from generate_series(1,50)"
            ),
            cur.fetchall(),
        )
    )
    t = time.perf_counter()
    cur.execute(
        "select platform.project_curriculum_package(%s::jsonb,%s,%s,%s,null)",
        [pkg, "tlevel-software-development", "t-level-digital-software-development", version],
    )
    row["project_ms"] = round((time.perf_counter() - t) * 1000.0, 2)
    conn.rollback()
    conn.close()
    return row


def main() -> None:
    obj = json.load(open(HUB_PKG))
    pkg = json.dumps(obj)
    conn = connect()
    cur = conn.cursor()
    cur.execute(
        """
        select
          (select count(*) from platform.curriculum_publications where status='published'),
          (select coalesce(sum(pg_column_size(package)),0) from platform.curriculum_publications where status='published'),
          (select count(*) from learning.groups where active)
        """
    )
    hubs, pub_bytes, groups = cur.fetchone()
    conn.rollback()
    conn.close()
    print(
        {
            "incoming_version": obj.get("version"),
            "incoming_activities": len(obj.get("activities") or []),
            "incoming_weeks": len(obj.get("weeks") or []),
            "incoming_bytes": len(pkg),
            "published_hubs": hubs,
            "published_package_bytes": pub_bytes,
            "active_groups": groups,
        }
    )
    print(run_pass("cold", pkg, obj["version"]))
    print(run_pass("warm", pkg, obj["version"]))


if __name__ == "__main__":
    main()
