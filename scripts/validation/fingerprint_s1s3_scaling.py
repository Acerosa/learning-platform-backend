#!/usr/bin/env python3
"""Local scaling estimates: legacy per-row published_question_fingerprint vs S3.

Varies independently:
  - package size (activities in the argument / live published JSON)
  - historical published package count (extra status=published hubs)
  - marking-specification count (legacy call count Q)

Runs inside BEGIN/ROLLBACK. Prints ms and a simple linear fit.
"""

from __future__ import annotations

import json
import os
import sys
import time

import psycopg2

SIZES = (10, 30, 60)
HUBS = (1, 3, 6)
MARKINGS = (10, 50, 150)


def connect():
    return psycopg2.connect(
        host=os.environ.get("PGHOST", "127.0.0.1"),
        port=os.environ.get("PGPORT", "56322"),
        user=os.environ.get("PGUSER", "postgres"),
        password=os.environ.get("PGPASSWORD", "postgres"),
        dbname=os.environ.get("PGDATABASE", "postgres"),
    )


def package_json(n_activities: int) -> dict:
    activities = []
    for i in range(n_activities):
        activities.append(
            {
                "id": f"scale-act-{i}",
                "version": "1.0.0",
                "blocks": [
                    {
                        "type": "single-choice",
                        "id": "SQ1",
                        "content": {
                            "questionId": "SQ1",
                            "sourceQuestionId": "SQ1",
                            "prompt": f"Q {i}",
                            "options": [
                                {"id": "a", "label": "A"},
                                {"id": "b", "label": "B"},
                            ],
                            "correctOptionId": "a",
                        },
                    }
                ],
            }
        )
    return {"activities": activities}


def ms(fn) -> float:
    t = time.perf_counter()
    fn()
    return round((time.perf_counter() - t) * 1000.0, 2)


def fit(xs, ys):
    n = len(xs)
    mx = sum(xs) / n
    my = sum(ys) / n
    den = sum((x - mx) ** 2 for x in xs) or 1.0
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / den
    intercept = my - slope * mx
    return round(slope, 4), round(intercept, 2)


_seed_seq = 0


def seed_hubs(cur, n_hubs: int, n_activities: int) -> None:
    global _seed_seq
    pkg = json.dumps(package_json(n_activities))
    _seed_seq += 1
    for h in range(n_hubs):
        cur.execute(
            """
            insert into platform.curriculum_publications (
              hub_code, course_key, package_version, schema_version, source_package_version,
              status, package, content_hash, author, published_by_auth_user_id,
              published_by_staff_reference
            ) values (
              %s, 'ocr-level-3-it', '1.0.0', '0.1.0', '0.1.0',
              'published', %s::jsonb, repeat('a', 64), 'scale',
              '20000000-0000-4000-8000-000000000003', 'TEST'
            )
            """,
            [f"scale-hub-{_seed_seq}-{h}", pkg],
        )


def main() -> int:
    conn = connect()
    conn.autocommit = False
    cur = conn.cursor()
    cur.execute("set local statement_timeout = '0'")
    rows = []

    print("vary package size (hubs=1, Q=size)")
    size_s3, size_old = [], []
    for n in SIZES:
        seed_hubs(cur, 1, n)
        pkg = json.dumps(package_json(n))
        s3 = ms(lambda: cur.execute("select count(*) from platform.package_question_fingerprints(%s::jsonb)", [pkg]) or cur.fetchone())
        old = ms(
            lambda n=n: cur.execute(
                """
                select learning.published_question_fingerprint('scale-act-' || gs::text, '1.0.0', 'SQ1')
                from generate_series(0, %s - 1) as gs
                """,
                [n],
            )
            or cur.fetchall()
        )
        size_s3.append(s3)
        size_old.append(old)
        rec = {"axis": "package_size", "n": n, "s3_ms": s3, "legacy_Q_ms": old}
        rows.append(rec)
        print(rec)

    print("vary published hub count (size=30, Q=30)")
    hub_s3, hub_old = [], []
    pkg30 = json.dumps(package_json(30))
    for h in HUBS:
        seed_hubs(cur, h, 30)
        s3 = ms(lambda: cur.execute("select count(*) from platform.package_question_fingerprints(%s::jsonb)", [pkg30]) or cur.fetchone())
        old = ms(
            lambda: cur.execute(
                """
                select learning.published_question_fingerprint('scale-act-' || gs::text, '1.0.0', 'SQ1')
                from generate_series(0, 29) as gs
                """
            )
            or cur.fetchall()
        )
        hub_s3.append(s3)
        hub_old.append(old)
        rec = {"axis": "published_hubs", "n": h, "s3_ms": s3, "legacy_Q_ms": old}
        rows.append(rec)
        print(rec)

    print("vary marking count Q (hubs=3, size=30)")
    q_s3, q_old = [], []
    seed_hubs(cur, 3, 30)
    for q in MARKINGS:
        s3 = ms(lambda: cur.execute("select count(*) from platform.package_question_fingerprints(%s::jsonb)", [pkg30]) or cur.fetchone())
        old = ms(
            lambda q=q: cur.execute(
                """
                select learning.published_question_fingerprint(
                  'scale-act-' || (gs %% 30)::text, '1.0.0', 'SQ1'
                )
                from generate_series(1, %s) as gs
                """,
                [q],
            )
            or cur.fetchall()
        )
        q_s3.append(s3)
        q_old.append(old)
        rec = {"axis": "marking_count", "n": q, "s3_ms": s3, "legacy_Q_ms": old}
        rows.append(rec)
        print(rec)

    print(
        "fits (ms per unit):",
        {
            "legacy_vs_size": fit(list(SIZES), size_old),
            "s3_vs_size": fit(list(SIZES), size_s3),
            "legacy_vs_hubs": fit(list(HUBS), hub_old),
            "s3_vs_hubs": fit(list(HUBS), hub_s3),
            "legacy_vs_Q": fit(list(MARKINGS), q_old),
            "s3_vs_Q": fit(list(MARKINGS), q_s3),
        },
    )
    conn.rollback()
    return 0


if __name__ == "__main__":
    sys.exit(main())
