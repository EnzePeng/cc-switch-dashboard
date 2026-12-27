from __future__ import annotations

import hashlib
import json
import sqlite3
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from datetime import date, datetime, timezone
from decimal import Decimal
from pathlib import Path

from server import (
    ApiValidationError,
    DashboardHTTPServer,
    DashboardRequestHandler,
    aggregate_usage,
    connect_readonly,
    database_meta,
    parse_usage_query,
    validate_date_range,
)
from server import _cache_hit_rate


SCHEMA = """
CREATE TABLE proxy_request_logs (
    request_id TEXT PRIMARY KEY,
    provider_id TEXT NOT NULL,
    app_type TEXT NOT NULL,
    model TEXT NOT NULL,
    request_model TEXT,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    cache_read_tokens INTEGER NOT NULL DEFAULT 0,
    cache_creation_tokens INTEGER NOT NULL DEFAULT 0,
    input_cost_usd TEXT NOT NULL DEFAULT '0',
    output_cost_usd TEXT NOT NULL DEFAULT '0',
    cache_read_cost_usd TEXT NOT NULL DEFAULT '0',
    cache_creation_cost_usd TEXT NOT NULL DEFAULT '0',
    total_cost_usd TEXT NOT NULL DEFAULT '0',
    latency_ms INTEGER NOT NULL DEFAULT 0,
    first_token_ms INTEGER,
    duration_ms INTEGER,
    status_code INTEGER NOT NULL,
    error_message TEXT,
    session_id TEXT,
    provider_type TEXT,
    is_streaming INTEGER NOT NULL DEFAULT 0,
    cost_multiplier TEXT NOT NULL DEFAULT '1.0',
    created_at INTEGER NOT NULL,
    data_source TEXT NOT NULL DEFAULT 'proxy',
    pricing_model TEXT,
    input_token_semantics INTEGER NOT NULL DEFAULT 0,
    reasoning_effort TEXT,
    pricing_tier TEXT
);
"""


def timestamp(
    year: int,
    month: int,
    day: int,
    hour: int,
    minute: int = 0,
    second: int = 0,
) -> int:
    return int(
        datetime(
            year,
            month,
            day,
            hour,
            minute,
            second,
            tzinfo=timezone.utc,
        ).timestamp()
    )


def create_fixture(path: Path) -> None:
    connection = sqlite3.connect(path)
    try:
        connection.executescript(SCHEMA)
        rows = [
            (
                "before",
                "codex",
                "outside-before",
                0,
                0,
                0,
                0,
                "1.0",
                timestamp(2026, 12, 26, 15, 59, 59),
                200,
                2,
            ),
            (
                "start",
                "codex",
                "alpha",
                1000,
                100,
                600,
                20,
                "0.010",
                timestamp(2026, 12, 26, 16, 0, 0),
                200,
                1,
            ),
            (
                "middle",
                "claude",
                "beta",
                100,
                50,
                50,
                25,
                "0.002",
                timestamp(2026, 12, 27, 7, 30, 0),
                500,
                2,
            ),
            (
                "end",
                "codex",
                "alpha",
                20,
                5,
                0,
                0,
                "0.003",
                timestamp(2026, 12, 27, 15, 59, 59),
                201,
                2,
            ),
            (
                "after",
                "claude",
                "outside-after",
                0,
                0,
                0,
                0,
                "50.0",
                timestamp(2026, 12, 27, 16, 0, 0),
                200,
                2,
            ),
        ]
        connection.executemany(
            """
            INSERT INTO proxy_request_logs (
                request_id,
                provider_id,
                app_type,
                model,
                input_tokens,
                output_tokens,
                cache_read_tokens,
                cache_creation_tokens,
                total_cost_usd,
                created_at,
                status_code,
                input_token_semantics
            ) VALUES (?, 'fixture', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                (
                    request_id,
                    app_type,
                    model,
                    input_tokens,
                    output_tokens,
                    cache_read,
                    cache_creation,
                    cost,
                    created_at,
                    status,
                    semantics,
                )
                for (
                    request_id,
                    app_type,
                    model,
                    input_tokens,
                    output_tokens,
                    cache_read,
                    cache_creation,
                    cost,
                    created_at,
                    status,
                    semantics,
                ) in rows
            ],
        )
        connection.commit()
    finally:
        connection.close()


class ValidationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 12, 27, 8, 0, tzinfo=timezone.utc)

    def assert_validation_code(self, code: str, function) -> None:
        with self.assertRaises(ApiValidationError) as caught:
            function()
        self.assertEqual(caught.exception.code, code)

    def test_valid_query_parses_dates_and_default_rate(self) -> None:
        start, end, rate = parse_usage_query(
            {"start": ["2026-12-01"], "end": ["2026-12-27"]},
            now=self.now,
        )
        self.assertEqual(start, date(2026, 12, 1))
        self.assertEqual(end, date(2026, 12, 27))
        self.assertEqual(rate, Decimal("7.20"))

    def test_malformed_and_impossible_dates_are_rejected(self) -> None:
        cases = [
            ("2026/12/01", "2026-12-27"),
            ("2026-02-30", "2026-03-01"),
            ("not-a-date", "2026-12-27"),
        ]
        for start, end in cases:
            with self.subTest(start=start, end=end):
                self.assert_validation_code(
                    "invalid_date",
                    lambda start=start, end=end: validate_date_range(start, end, self.now),
                )

    def test_reversed_future_and_oversized_ranges_are_rejected(self) -> None:
        self.assert_validation_code(
            "date_out_of_bounds",
            lambda: validate_date_range("1969-12-31", "1970-01-01", self.now),
        )
        self.assert_validation_code(
            "reversed_range",
            lambda: validate_date_range("2026-12-27", "2026-12-01", self.now),
        )
        self.assert_validation_code(
            "future_end_date",
            lambda: validate_date_range("2026-12-27", "2026-12-28", self.now),
        )
        self.assert_validation_code(
            "range_too_large",
            lambda: validate_date_range("2024-01-01", "2025-12-31", self.now),
        )

    def test_rate_validation(self) -> None:
        for invalid in ["", "0", "0.00001", "-1", "nan", "inf", "1000.01", "abc"]:
            with self.subTest(rate=invalid):
                self.assert_validation_code(
                    "invalid_rate",
                    lambda invalid=invalid: parse_usage_query(
                        {
                            "start": ["2026-12-27"],
                            "end": ["2026-12-27"],
                            "rate": [invalid],
                        },
                        now=self.now,
                    ),
                )

    def test_duplicate_and_missing_parameters_are_rejected(self) -> None:
        self.assert_validation_code(
            "missing_parameter",
            lambda: parse_usage_query({"start": ["2026-12-27"]}, now=self.now),
        )
        self.assert_validation_code(
            "duplicate_parameter",
            lambda: parse_usage_query(
                {
                    "start": ["2026-12-27", "2026-12-26"],
                    "end": ["2026-12-27"],
                },
                now=self.now,
            ),
        )


class AggregationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "fixture.db"
        create_fixture(self.db_path)

    def tearDown(self) -> None:
        self.temp_directory.cleanup()

    def test_today_aggregation_uses_shanghai_boundaries_and_inclusive_end(self) -> None:
        result = aggregate_usage(
            self.db_path,
            date(2026, 12, 27),
            date(2026, 12, 27),
            Decimal("7.2"),
            generated_at=datetime(2026, 12, 27, 8, 0, tzinfo=timezone.utc),
        )

        totals = result["totals"]
        self.assertEqual(totals["request_count"], 3)
        self.assertEqual(totals["success_count"], 2)
        self.assertEqual(totals["failure_count"], 1)
        self.assertAlmostEqual(totals["success_rate"], 0.666667)
        self.assertEqual(totals["input_tokens"], 1195)
        self.assertEqual(totals["output_tokens"], 155)
        self.assertEqual(totals["cache_read_tokens"], 650)
        self.assertEqual(totals["cache_creation_tokens"], 45)
        self.assertAlmostEqual(totals["cache_hit_rate"], 0.543933)
        self.assertEqual(totals["total_tokens"], 1350)
        self.assertAlmostEqual(totals["cost_usd"], 0.015)
        self.assertAlmostEqual(totals["cost_cny"], 0.108)
        self.assertEqual(result["range"]["start_date"], "2026-12-27")
        self.assertEqual(result["range"]["end_date"], "2026-12-27")
        self.assertEqual(result["range"]["days"], 1)
        self.assertTrue(result["range"]["end_exclusive"].startswith("2026-12-28T00:00:00"))

    def test_model_and_app_breakdowns_are_cost_ranked(self) -> None:
        result = aggregate_usage(
            self.db_path,
            date(2026, 12, 27),
            date(2026, 12, 27),
            Decimal("7.2"),
        )
        models = result["by_model"]
        apps = result["by_app_type"]

        self.assertEqual([model["model"] for model in models], ["alpha", "beta"])
        self.assertEqual(models[0]["request_count"], 2)
        self.assertEqual(models[0]["input_tokens"], 1020)
        self.assertEqual(models[0]["cache_read_tokens"], 600)
        self.assertAlmostEqual(models[0]["cache_hit_rate"], 0.588235)
        self.assertEqual(models[0]["total_tokens"], 1125)
        self.assertAlmostEqual(models[0]["cost_cny"], 0.0936)
        self.assertAlmostEqual(models[0]["share"], 0.86666667)
        self.assertEqual([app["app_type"] for app in apps], ["codex", "claude"])
        self.assertEqual(apps[0]["request_count"], 2)

    def test_cache_hit_rate_uses_aggregated_mixed_semantics(self) -> None:
        result = aggregate_usage(
            self.db_path,
            date(2026, 12, 27),
            date(2026, 12, 27),
            Decimal("7.2"),
        )
        models = {model["model"]: model for model in result["by_model"]}

        # alpha combines semantics=1 and semantics=2 rows. Its rate must be
        # 600 / (1000 + 20), not an average of row-level rates.
        self.assertEqual(models["alpha"]["input_tokens"], 1020)
        self.assertEqual(models["alpha"]["cache_read_tokens"], 600)
        self.assertAlmostEqual(models["alpha"]["cache_hit_rate"], 0.588235)
        self.assertAlmostEqual(models["beta"]["cache_hit_rate"], 0.285714)
        self.assertIsNone(_cache_hit_rate(50, 0))

    def test_empty_range_has_null_cache_hit_rate(self) -> None:
        result = aggregate_usage(
            self.db_path,
            date(2020, 1, 1),
            date(2020, 1, 2),
            Decimal("7.2"),
        )
        self.assertIsNone(result["totals"]["cache_hit_rate"])
        self.assertTrue(all(day["cache_hit_rate"] is None for day in result["daily"]))

    def test_daily_buckets_include_zero_filled_dates(self) -> None:
        result = aggregate_usage(
            self.db_path,
            date(2026, 12, 25),
            date(2026, 12, 29),
            Decimal("7.2"),
        )
        self.assertEqual(
            [bucket["date"] for bucket in result["daily"]],
            [
                "2026-12-25",
                "2026-12-26",
                "2026-12-27",
                "2026-12-28",
                "2026-12-29",
            ],
        )
        self.assertEqual(result["daily"][0]["request_count"], 0)
        self.assertEqual(result["daily"][1]["request_count"], 1)
        self.assertEqual(result["daily"][2]["request_count"], 3)
        self.assertEqual(result["daily"][3]["request_count"], 1)
        self.assertEqual(result["daily"][4]["request_count"], 0)

    def test_meta_reports_available_dates(self) -> None:
        meta = database_meta(self.db_path)
        self.assertEqual(meta["available_range"]["start_date"], "2026-12-26")
        self.assertEqual(meta["available_range"]["end_date"], "2026-12-28")
        self.assertEqual(meta["total_requests"], 5)

    def test_read_only_connection_rejects_writes_and_preserves_file(self) -> None:
        before_hash = hashlib.sha256(self.db_path.read_bytes()).hexdigest()
        before_mtime = self.db_path.stat().st_mtime_ns

        aggregate_usage(
            self.db_path,
            date(2026, 12, 27),
            date(2026, 12, 27),
            Decimal("7.2"),
        )
        connection = connect_readonly(self.db_path)
        try:
            self.assertEqual(connection.execute("PRAGMA query_only").fetchone()[0], 1)
            with self.assertRaises(sqlite3.OperationalError):
                connection.execute("DELETE FROM proxy_request_logs")
        finally:
            connection.close()

        after_hash = hashlib.sha256(self.db_path.read_bytes()).hexdigest()
        self.assertEqual(before_hash, after_hash)
        self.assertEqual(before_mtime, self.db_path.stat().st_mtime_ns)


class HttpApiTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "fixture.db"
        create_fixture(self.db_path)
        self.server = DashboardHTTPServer(
            ("127.0.0.1", 0),
            DashboardRequestHandler,
            self.db_path,
        )
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.base_url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        self.temp_directory.cleanup()

    def get_json(self, path: str):
        with urllib.request.urlopen(f"{self.base_url}{path}", timeout=3) as response:
            return response.status, json.loads(response.read().decode("utf-8"))

    def test_health_meta_and_usage(self) -> None:
        health_status, health = self.get_json("/api/health")
        meta_status, meta = self.get_json("/api/meta")
        usage_status, usage = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27&rate=7.2"
        )

        self.assertEqual(health_status, 200)
        self.assertTrue(health["read_only"])
        self.assertEqual(meta_status, 200)
        self.assertEqual(meta["total_requests"], 5)
        self.assertEqual(usage_status, 200)
        self.assertEqual(usage["totals"]["request_count"], 3)
        self.assertEqual(usage["by_model"][0]["cache_read_tokens"], 600)
        self.assertAlmostEqual(usage["by_model"][0]["cache_hit_rate"], 0.588235)

    def test_invalid_range_is_useful_4xx(self) -> None:
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(
                f"{self.base_url}/api/usage?start=2026-12-28&end=2026-12-27&rate=7.2",
                timeout=3,
            )
        self.assertEqual(caught.exception.code, 400)
        payload = json.loads(caught.exception.read().decode("utf-8"))
        self.assertEqual(payload["error"]["code"], "reversed_range")

    def test_write_methods_are_rejected(self) -> None:
        request = urllib.request.Request(
            f"{self.base_url}/api/usage",
            data=b"{}",
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request, timeout=3)
        self.assertEqual(caught.exception.code, 405)
        self.assertEqual(caught.exception.headers["Allow"], "GET")

    def test_occupied_port_is_rejected(self) -> None:
        with self.assertRaises(OSError):
            DashboardHTTPServer(
                ("127.0.0.1", self.server.server_address[1]),
                DashboardRequestHandler,
                self.db_path,
            )


if __name__ == "__main__":
    unittest.main()
