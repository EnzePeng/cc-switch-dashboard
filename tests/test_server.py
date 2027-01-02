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
    activity_snapshot,
    ApiValidationError,
    CCRateResolver,
    DashboardHTTPServer,
    DashboardRequestHandler,
    DEFAULT_RATE,
    aggregate_rolling_usage,
    aggregate_usage,
    connect_readonly,
    database_meta,
    normalize_captured_now,
    parse_activity_window,
    parse_usage_request,
    parse_usage_query,
    utc_now,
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


def create_rolling_fixture(path: Path) -> None:
    rows = [
        ("hour-before", "codex", "excluded-hour-before", 7777, 0, 0, 0, "7.0",
         timestamp(2026, 12, 27, 11, 4, 59), 200, 2),
        ("hour-start", "claude", "delta", 300, 20, 100, 0, "0.005",
         timestamp(2026, 12, 27, 11, 5, 0), 200, 2),
        ("five-before", "codex", "included-in-hour", 9999, 0, 5000, 0, "0.5",
         timestamp(2026, 12, 27, 11, 59, 59), 500, 2),
        ("five-start", "codex", "alpha", 1000, 100, 600, 20, "0.010",
         timestamp(2026, 12, 27, 12, 0, 0), 200, 1),
        ("bucket-zero", "claude", "beta", 100, 50, 50, 25, "0.002",
         timestamp(2026, 12, 27, 12, 0, 10), 500, 2),
        ("bucket-one", "codex", "alpha", 20, 5, 0, 0, "0.003",
         timestamp(2026, 12, 27, 12, 0, 40), 201, 2),
        ("bucket-five", "codex", "alpha", 200, 20, 150, 0, "0.004",
         timestamp(2026, 12, 27, 12, 2, 35), 200, 1),
        ("bucket-nine", "dsh", "gamma", 10, 1, 5, 0, "0.001",
         timestamp(2026, 12, 27, 12, 4, 59), 500, 2),
        ("window-end", "codex", "excluded-end", 8888, 0, 0, 0, "8.0",
         timestamp(2026, 12, 27, 12, 5, 0), 200, 2),
    ]
    connection = sqlite3.connect(path)
    try:
        connection.executescript(SCHEMA)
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
            rows,
        )
        connection.commit()
    finally:
        connection.close()


ACTIVITY_OFFSETS = {
    "now": 0,
    "boundary": -60,
    "recent": -59,
    "stale": -61,
    "wide": -3600,
    "unknown": -12,
    "future": 30,
}


def create_activity_fixture(path: Path, now: datetime, offsets=None) -> None:
    effective = dict(ACTIVITY_OFFSETS)
    if offsets:
        effective.update(offsets)
    now_epoch = int(now.timestamp())
    rows = [
        ("activity-now", "gpt-5-codex", effective["now"]),
        ("activity-boundary", "deepseek-chat", effective["boundary"]),
        ("activity-recent", "claude-opus-5", effective["recent"]),
        ("activity-stale", "grok-4", effective["stale"]),
        ("activity-wide", "gemini-3-pro", effective["wide"]),
        ("activity-unknown", "glm-4", effective["unknown"]),
        ("activity-future", "ds-v3", effective["future"]),
    ]
    connection = sqlite3.connect(path)
    try:
        connection.executescript(SCHEMA)
        connection.executemany(
            """
            INSERT INTO proxy_request_logs (
                request_id,
                provider_id,
                app_type,
                model,
                created_at,
                status_code,
                input_token_semantics
            ) VALUES (?, 'fixture', 'activity', ?, ?, 200, 1)
            """,
            [
                (request_id, model, now_epoch + offset)
                for request_id, model, offset in rows
            ],
        )
        connection.commit()
    finally:
        connection.close()


class RateResolutionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.settings_path = Path(self.temp_directory.name) / "settings.json"

    def tearDown(self) -> None:
        self.temp_directory.cleanup()

    def write_settings(self, display) -> None:
        self.settings_path.write_text(
            json.dumps({"usageDisplay": display}),
            encoding="utf-8",
        )

    def test_auto_and_manual_sources_support_snake_case_fields(self) -> None:
        resolver = CCRateResolver(self.settings_path)
        self.write_settings(
            {
                "currency": "CNY",
                "rate_source": "auto",
                "auto_rate_cny": 6.685703,
                "manual_rate_cny": 7.2,
                "rate_provider": "open.er-api.com",
                "rate_fetched_at_ms": 1798513048193,
            }
        )
        auto = resolver.resolve()
        self.assertEqual(auto.rate, Decimal("6.685703"))
        self.assertEqual(auto.source, "cc-switch")
        self.assertEqual(auto.state, "auto")
        self.assertEqual(auto.provider, "open.er-api.com")
        self.assertEqual(auto.fetched_at_ms, 1798513048193)

        self.write_settings(
            {
                "currency": "CNY",
                "rate_source": "manual",
                "auto_rate_cny": 6.685703,
                "manual_rate_cny": 7.35,
            }
        )
        manual = resolver.resolve()
        self.assertEqual(manual.rate, Decimal("7.35"))
        self.assertEqual(manual.source, "cc-switch")
        self.assertEqual(manual.state, "manual")

    def test_current_camel_case_nested_maps_are_supported(self) -> None:
        self.write_settings(
            {
                "currency": "CNY",
                "exchangeRates": {"CNY": 7.2},
                "rateSource": "auto",
                "autoExchangeRates": {"CNY": 6.691605, "EUR": 0.936437},
                "rateFetchedAt": 1798513048193,
                "rateProvider": "open.er-api.com",
            }
        )
        resolution = CCRateResolver(self.settings_path).resolve()
        self.assertEqual(resolution.rate, Decimal("6.691605"))
        self.assertEqual(resolution.state, "auto")
        self.assertEqual(resolution.provider, "open.er-api.com")

    def test_missing_malformed_and_unreadable_settings_fall_back_clearly(self) -> None:
        resolver = CCRateResolver(self.settings_path)
        missing = resolver.resolve()
        self.assertEqual(missing.rate, DEFAULT_RATE)
        self.assertEqual(missing.source, "fallback")
        self.assertEqual(missing.state, "default")
        self.assertEqual(missing.reason, "settings_missing")
        self.assertIn("默认值", missing.warning or "")

        self.settings_path.write_text("{not-json", encoding="utf-8")
        malformed = CCRateResolver(self.settings_path).resolve()
        self.assertEqual(malformed.source, "fallback")
        self.assertEqual(malformed.reason, "settings_invalid_json")

        self.write_settings(
            {
                "currency": "CNY",
                "rate_source": "auto",
            }
        )
        missing_rate = CCRateResolver(self.settings_path).resolve()
        self.assertEqual(missing_rate.source, "fallback")
        self.assertEqual(missing_rate.reason, "auto_rate_missing")

        unreadable = CCRateResolver(Path(self.temp_directory.name)).resolve()
        self.assertEqual(unreadable.source, "fallback")
        self.assertEqual(unreadable.reason, "settings_unreadable")

    def test_invalid_zero_nan_and_out_of_bounds_rates_fall_back(self) -> None:
        for invalid in [0, "NaN", "Infinity", -1, 0.001, 100.01, "not-a-number"]:
            with self.subTest(invalid=invalid):
                self.write_settings(
                    {
                        "currency": "CNY",
                        "rate_source": "auto",
                        "auto_rate_cny": invalid,
                        "manual_rate_cny": 7.2,
                    }
                )
                resolution = CCRateResolver(self.settings_path).resolve()
                self.assertEqual(resolution.rate, DEFAULT_RATE)
                self.assertEqual(resolution.source, "fallback")
                self.assertEqual(resolution.reason, "rate_invalid")

        self.settings_path.write_text(
            '{"usageDisplay":{"rate_source":"auto","auto_rate_cny":NaN}}',
            encoding="utf-8",
        )
        non_finite_json = CCRateResolver(self.settings_path).resolve()
        self.assertEqual(non_finite_json.rate, DEFAULT_RATE)
        self.assertEqual(non_finite_json.source, "fallback")
        self.assertEqual(non_finite_json.reason, "settings_invalid_json")

    def test_file_updates_are_seen_without_recreating_resolver(self) -> None:
        resolver = CCRateResolver(self.settings_path)
        self.write_settings(
            {
                "currency": "CNY",
                "rate_source": "auto",
                "auto_rate_cny": 6.5,
                "manual_rate_cny": 7.2,
            }
        )
        self.assertEqual(resolver.resolve().rate, Decimal("6.5"))

        self.write_settings(
            {
                "currency": "CNY",
                "rate_source": "auto",
                "auto_rate_cny": 6.75,
                "manual_rate_cny": 7.2,
            }
        )
        self.assertEqual(resolver.resolve().rate, Decimal("6.75"))

    def test_last_known_rate_is_used_when_settings_become_invalid(self) -> None:
        resolver = CCRateResolver(self.settings_path)
        self.write_settings(
            {
                "currency": "CNY",
                "rate_source": "auto",
                "auto_rate_cny": 6.6,
                "manual_rate_cny": 7.2,
            }
        )
        self.assertEqual(resolver.resolve().rate, Decimal("6.6"))
        self.settings_path.write_text("{broken", encoding="utf-8")

        fallback = resolver.resolve()
        self.assertEqual(fallback.rate, Decimal("6.6"))
        self.assertEqual(fallback.source, "fallback")
        self.assertEqual(fallback.state, "last-known")
        self.assertEqual(fallback.reason, "settings_invalid_json")
        self.assertIn("上次有效值", fallback.warning or "")

    def test_explicit_override_takes_precedence_without_reading_settings(self) -> None:
        self.settings_path.write_text("{broken", encoding="utf-8")
        resolution = CCRateResolver(self.settings_path).resolve(Decimal("7.35"))
        self.assertEqual(resolution.rate, Decimal("7.35"))
        self.assertEqual(resolution.source, "request")
        self.assertEqual(resolution.state, "explicit")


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

    def test_rolling_window_query_parses_supported_windows(self) -> None:
        request = parse_usage_request(
            {"window": ["5m"], "rate": ["7.35"]},
            now=self.now,
        )
        self.assertEqual(request.mode, "rolling")
        self.assertEqual(request.window, "5m")
        self.assertEqual(request.rate, Decimal("7.35"))

        default_rate_request = parse_usage_request({"window": ["1h"]}, now=self.now)
        self.assertEqual(default_rate_request.window, "1h")
        self.assertEqual(default_rate_request.rate, Decimal("7.20"))

        custom_request = parse_usage_request({"window": ["15m"]}, now=self.now)
        self.assertEqual(custom_request.mode, "rolling")
        self.assertEqual(custom_request.window, "15m")

    def test_rolling_window_validation_rejects_bad_or_conflicting_parameters(self) -> None:
        for bad_window in ["abc", "0m", "1441m", "15s", "-5m"]:
            self.assert_validation_code(
                "invalid_window",
                lambda bad_window=bad_window: parse_usage_request(
                    {"window": [bad_window]},
                    now=self.now,
                ),
            )
        self.assert_validation_code(
            "conflicting_parameters",
            lambda: parse_usage_request(
                {
                    "window": ["5m"],
                    "start": ["2026-12-27"],
                    "end": ["2026-12-27"],
                },
                now=self.now,
            ),
        )
        self.assert_validation_code(
            "conflicting_parameters",
            lambda: parse_usage_request(
                {"window": ["5m"], "end": ["2026-12-27"]},
                now=self.now,
            ),
        )
        self.assert_validation_code(
            "duplicate_parameter",
            lambda: parse_usage_request(
                {"window": ["5m", "1h"]},
                now=self.now,
            ),
        )

    def test_family_filter_parsing_and_validation(self) -> None:
        rolling = parse_usage_request({"window": ["5m"], "family": ["ds"]}, now=self.now)
        self.assertEqual(rolling.families, ("ds",))
        calendar = parse_usage_request(
            {"start": ["2026-12-27"], "end": ["2026-12-27"], "family": ["all"]},
            now=self.now,
        )
        self.assertEqual(calendar.families, ())
        alias = parse_usage_request({"window": ["5m"], "family": ["DeepSeek"]}, now=self.now)
        self.assertEqual(alias.families, ("ds",))
        multi = parse_usage_request(
            {"window": ["5m"], "family": ["gpt, ds,grok"]},
            now=self.now,
        )
        self.assertEqual(multi.families, ("ds", "gpt", "grok"))
        new_families = parse_usage_request(
            {"window": ["5m"], "family": ["gemini,Grok"]},
            now=self.now,
        )
        self.assertEqual(new_families.families, ("grok", "gemini"))
        self.assert_validation_code(
            "invalid_family",
            lambda: parse_usage_request(
                {"window": ["5m"], "family": ["llama"]},
                now=self.now,
            ),
        )

    def test_captured_now_is_utc_second_precision(self) -> None:
        captured = normalize_captured_now(
            datetime(
                2026,
                12,
                27,
                20,
                5,
                0,
                987654,
                tzinfo=timezone.utc,
            )
        )
        self.assertEqual(captured.microsecond, 0)
        self.assertEqual(captured.tzinfo, timezone.utc)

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


class RollingAggregationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "rolling.db"
        create_rolling_fixture(self.db_path)
        self.now = datetime(2026, 12, 27, 12, 5, 0, tzinfo=timezone.utc)

    def tearDown(self) -> None:
        self.temp_directory.cleanup()

    def test_five_minute_window_boundaries_totals_models_and_buckets(self) -> None:
        result = aggregate_rolling_usage(
            self.db_path,
            "5m",
            Decimal("7.2"),
            now=self.now,
        )

        self.assertEqual(result["mode"], "rolling")
        self.assertEqual(result["range"]["window"], "5m")
        self.assertEqual(result["range"]["start_at"], "2026-12-27T20:00:00+08:00")
        self.assertEqual(result["range"]["end_exclusive"], "2026-12-27T20:05:00+08:00")
        self.assertEqual(result["range"]["duration_seconds"], 300)
        self.assertEqual(result["range"]["bucket_seconds"], 30)
        self.assertEqual(result["range"]["bucket_count"], 10)
        self.assertEqual(result["range"]["auto_refresh_seconds"], 30)

        totals = result["totals"]
        self.assertEqual(totals["request_count"], 5)
        self.assertEqual(totals["success_count"], 3)
        self.assertEqual(totals["failure_count"], 2)
        self.assertEqual(totals["input_tokens"], 1410)
        self.assertEqual(totals["output_tokens"], 176)
        self.assertEqual(totals["cache_read_tokens"], 805)
        self.assertEqual(totals["total_tokens"], 1586)
        self.assertAlmostEqual(totals["cache_hit_rate"], 0.570922)
        self.assertAlmostEqual(totals["cost_usd"], 0.02)
        self.assertAlmostEqual(totals["cost_cny"], 0.144)
        self.assertEqual(result["freshness"]["latest_request_at"], "2026-12-27T20:04:59+08:00")

        models = {model["model"]: model for model in result["by_model"]}
        self.assertEqual(set(models), {"alpha", "beta", "gamma"})
        self.assertNotIn("excluded-end", models)
        self.assertNotIn("excluded-hour-before", models)
        self.assertEqual(models["alpha"]["request_count"], 3)
        self.assertEqual(models["alpha"]["input_tokens"], 1220)
        self.assertEqual(models["alpha"]["cache_read_tokens"], 750)
        self.assertAlmostEqual(models["alpha"]["cache_hit_rate"], 0.614754)
        self.assertEqual(models["beta"]["cache_hit_rate"], 0.285714)
        self.assertEqual(
            {app["app_type"] for app in result["by_app_type"]},
            {"codex", "claude", "dsh"},
        )

        buckets = result["trend"]["buckets"]
        self.assertEqual(len(buckets), 10)
        self.assertEqual(result["trend"]["bucket_seconds"], 30)
        self.assertEqual(buckets[0]["label"], "20:00:00")
        self.assertEqual(buckets[-1]["label"], "20:04:30")
        self.assertEqual(
            [bucket["request_count"] for bucket in buckets],
            [2, 1, 0, 0, 0, 1, 0, 0, 0, 1],
        )
        self.assertTrue(
            all(bucket["cache_hit_rate"] is None for bucket in (buckets[2], buckets[3]))
        )

    def test_one_hour_window_boundaries_and_zero_filled_buckets(self) -> None:
        result = aggregate_rolling_usage(
            self.db_path,
            "1h",
            Decimal("7.2"),
            now=self.now,
        )

        self.assertEqual(result["range"]["window"], "1h")
        self.assertEqual(result["range"]["start_at"], "2026-12-27T19:05:00+08:00")
        self.assertEqual(result["range"]["end_exclusive"], "2026-12-27T20:05:00+08:00")
        self.assertEqual(result["range"]["bucket_seconds"], 300)
        self.assertEqual(result["range"]["bucket_count"], 12)
        self.assertEqual(result["range"]["auto_refresh_seconds"], 60)

        totals = result["totals"]
        self.assertEqual(totals["request_count"], 7)
        self.assertEqual(totals["success_count"], 4)
        self.assertEqual(totals["input_tokens"], 16809)
        self.assertEqual(totals["cache_read_tokens"], 5905)
        self.assertAlmostEqual(totals["cache_hit_rate"], 0.3513)
        self.assertAlmostEqual(totals["cost_usd"], 0.525)
        models = {model["model"]: model for model in result["by_model"]}
        self.assertIn("delta", models)
        self.assertIn("included-in-hour", models)
        self.assertNotIn("excluded-end", models)
        self.assertNotIn("excluded-hour-before", models)

        buckets = result["trend"]["buckets"]
        self.assertEqual(len(buckets), 12)
        self.assertEqual(buckets[0]["request_count"], 1)
        self.assertEqual(buckets[10]["request_count"], 1)
        self.assertEqual(buckets[11]["request_count"], 5)
        self.assertEqual(
            sum(1 for bucket in buckets if bucket["request_count"] == 0),
            9,
        )

    def test_custom_minute_window_derives_bucket_configuration(self) -> None:
        fifteen = aggregate_rolling_usage(self.db_path, "15m", Decimal("7.2"), now=self.now)
        self.assertEqual(fifteen["range"]["window"], "15m")
        self.assertEqual(fifteen["range"]["label"], "最近 15 分钟")
        self.assertEqual(fifteen["range"]["duration_seconds"], 900)
        self.assertEqual(fifteen["range"]["bucket_seconds"], 60)
        self.assertEqual(fifteen["range"]["bucket_count"], 15)
        self.assertEqual(fifteen["range"]["auto_refresh_seconds"], 60)
        self.assertEqual(fifteen["trend"]["granularity"], "1 分钟")
        self.assertEqual(len(fifteen["trend"]["buckets"]), 15)
        self.assertEqual(fifteen["trend"]["buckets"][0]["label"], "19:50")
        self.assertEqual(fifteen["trend"]["buckets"][-1]["label"], "20:04")
        self.assertIn("alpha", {model["model"] for model in fifteen["by_model"]})
        self.assertNotIn("excluded-end", {model["model"] for model in fifteen["by_model"]})

        long_window = aggregate_rolling_usage(self.db_path, "240m", Decimal("7.2"), now=self.now)
        self.assertEqual(long_window["range"]["duration_seconds"], 14400)
        self.assertEqual(long_window["range"]["bucket_seconds"], 600)
        self.assertEqual(long_window["range"]["bucket_count"], 24)
        self.assertEqual(long_window["range"]["auto_refresh_seconds"], 300)
        self.assertEqual(long_window["trend"]["granularity"], "10 分钟")

        tiny_window = aggregate_rolling_usage(self.db_path, "1m", Decimal("7.2"), now=self.now)
        self.assertEqual(tiny_window["range"]["duration_seconds"], 60)
        self.assertEqual(tiny_window["range"]["bucket_seconds"], 30)
        self.assertEqual(tiny_window["range"]["bucket_count"], 2)
        self.assertEqual(tiny_window["range"]["auto_refresh_seconds"], 30)
        self.assertEqual(tiny_window["trend"]["granularity"], "30 秒")

        with self.assertRaises(ValueError):
            aggregate_rolling_usage(self.db_path, "abc", Decimal("7.2"), now=self.now)


def create_family_fixture(path: Path) -> None:
    rows = [
        ("c1", "claude", "claude-opus-5-6", 100, 10, 50, 0, "0.010",
         timestamp(2026, 12, 27, 12, 1, 0), 200, 1),
        ("c2", "claude", "claude-sonnet-5", 200, 20, 0, 0, "0.020",
         timestamp(2026, 12, 27, 12, 2, 0), 200, 1),
        ("c3", "claude", "claude-gpt-5", 40, 4, 0, 0, "0.003",
         timestamp(2026, 12, 27, 12, 1, 10), 200, 1),
        ("d1", "codex", "deepseek-chat", 50, 5, 10, 0, "0.005",
         timestamp(2026, 12, 27, 12, 1, 30), 200, 2),
        ("d2", "codex", "ds-v3", 30, 3, 0, 0, "0.001",
         timestamp(2026, 12, 27, 12, 3, 0), 200, 2),
        ("g1", "codex", "gpt-5-codex", 40, 4, 0, 0, "0.002",
         timestamp(2026, 12, 27, 12, 2, 30), 200, 1),
        ("g2", "codex", "chatgpt-4o-mini", 20, 2, 0, 0, "0.0005",
         timestamp(2026, 12, 27, 12, 3, 30), 200, 1),
        ("u1", "codex", "glm-4", 7, 0, 0, 0, "0.0007",
         timestamp(2026, 12, 27, 12, 1, 20), 200, 1),
        ("x1", "codex", "grok-4", 15, 1, 0, 0, "0.004",
         timestamp(2026, 12, 27, 12, 1, 40), 200, 1),
        ("m1", "codex", "gemini-3-pro", 25, 2, 0, 0, "0.006",
         timestamp(2026, 12, 27, 12, 2, 10), 200, 1),
    ]
    connection = sqlite3.connect(path)
    try:
        connection.executescript(SCHEMA)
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
            rows,
        )
        connection.commit()
    finally:
        connection.close()


class FamilyFilterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "family.db"
        create_family_fixture(self.db_path)
        self.now = datetime(2026, 12, 27, 12, 5, 0, tzinfo=timezone.utc)

    def tearDown(self) -> None:
        self.temp_directory.cleanup()

    def test_rolling_family_filter_restricts_totals_models_and_buckets(self) -> None:
        claude = aggregate_rolling_usage(
            self.db_path, "5m", Decimal("7.2"), now=self.now, families=("claude",)
        )
        self.assertEqual(claude["filter"], {"model_families": ["claude"]})
        self.assertEqual(claude["totals"]["request_count"], 3)
        self.assertEqual(claude["totals"]["input_tokens"], 340)
        self.assertEqual(claude["totals"]["output_tokens"], 34)
        self.assertEqual(claude["totals"]["total_tokens"], 374)
        self.assertAlmostEqual(claude["totals"]["cost_usd"], 0.033)
        self.assertEqual(
            [item["model"] for item in claude["by_model"]],
            ["claude-sonnet-5", "claude-opus-5-6", "claude-gpt-5"],
        )
        buckets = claude["trend"]["buckets"]
        self.assertEqual(sum(bucket["request_count"] for bucket in buckets), 3)
        self.assertEqual(buckets[2]["request_count"], 2)
        self.assertEqual(buckets[4]["request_count"], 1)
        self.assertEqual(buckets[0]["request_count"], 0)

        gpt = aggregate_rolling_usage(
            self.db_path, "5m", Decimal("7.2"), now=self.now, families=("gpt",)
        )
        self.assertEqual(
            sorted(item["model"] for item in gpt["by_model"]),
            ["chatgpt-4o-mini", "gpt-5-codex"],
        )
        self.assertEqual(gpt["totals"]["request_count"], 2)

        ds = aggregate_rolling_usage(
            self.db_path, "5m", Decimal("7.2"), now=self.now, families=("ds",)
        )
        self.assertEqual(
            sorted(item["model"] for item in ds["by_model"]),
            ["deepseek-chat", "ds-v3"],
        )
        self.assertEqual(ds["totals"]["request_count"], 2)

        grok = aggregate_rolling_usage(
            self.db_path, "5m", Decimal("7.2"), now=self.now, families=("grok",)
        )
        self.assertEqual([item["model"] for item in grok["by_model"]], ["grok-4"])
        self.assertEqual(grok["totals"]["request_count"], 1)
        self.assertAlmostEqual(grok["totals"]["input_tokens"], 15)

        gemini = aggregate_rolling_usage(
            self.db_path, "5m", Decimal("7.2"), now=self.now, families=("gemini",)
        )
        self.assertEqual([item["model"] for item in gemini["by_model"]], ["gemini-3-pro"])
        self.assertEqual(gemini["totals"]["request_count"], 1)

        multi = aggregate_rolling_usage(
            self.db_path,
            "5m",
            Decimal("7.2"),
            now=self.now,
            families=("ds", "grok", "gemini"),
        )
        self.assertEqual(multi["filter"], {"model_families": ["ds", "grok", "gemini"]})
        self.assertEqual(multi["totals"]["request_count"], 4)
        self.assertEqual(
            sorted(item["model"] for item in multi["by_model"]),
            ["deepseek-chat", "ds-v3", "gemini-3-pro", "grok-4"],
        )
        bucket_grok = aggregate_rolling_usage(
            self.db_path, "5m", Decimal("7.2"), now=self.now, families=("grok",)
        )["trend"]["buckets"]
        self.assertEqual(bucket_grok[3]["request_count"], 1)
        self.assertEqual(sum(bucket["request_count"] for bucket in bucket_grok), 1)

    def test_calendar_family_filter_and_unfiltered_baseline(self) -> None:
        everything = aggregate_usage(
            self.db_path, date(2026, 12, 27), date(2026, 12, 27), Decimal("7.2")
        )
        self.assertEqual(everything["filter"]["model_families"], [])
        self.assertEqual(everything["totals"]["request_count"], 10)

        ds = aggregate_usage(
            self.db_path,
            date(2026, 12, 27),
            date(2026, 12, 27),
            Decimal("7.2"),
            families=("ds",),
        )
        self.assertEqual(ds["filter"], {"model_families": ["ds"]})
        self.assertEqual(ds["totals"]["request_count"], 2)
        self.assertEqual(ds["totals"]["input_tokens"], 90)
        self.assertEqual(ds["daily"][0]["request_count"], 2)
        self.assertEqual([item["model"] for item in ds["by_model"]], ["deepseek-chat", "ds-v3"])

        empty = aggregate_usage(
            self.db_path,
            date(2026, 12, 26),
            date(2026, 12, 26),
            Decimal("7.2"),
            families=("gpt",),
        )
        self.assertEqual(empty["totals"]["request_count"], 0)
        self.assertIsNone(empty["totals"]["cache_hit_rate"])


class ActivitySnapshotTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "activity.db"
        self.now = datetime(2026, 12, 27, 12, 0, 0, tzinfo=timezone.utc)
        create_activity_fixture(self.db_path, self.now)

    def tearDown(self) -> None:
        self.temp_directory.cleanup()

    def test_sixty_second_boundary_marks_only_recent_families(self) -> None:
        snapshot = activity_snapshot(self.db_path, window_seconds=60, now=self.now)
        self.assertEqual(snapshot["mode"], "activity")
        self.assertEqual(snapshot["window_seconds"], 60)
        # A request aged exactly 60 seconds still counts; 61 seconds does not.
        self.assertEqual(snapshot["families"], ["ds", "claude", "gpt"])
        self.assertEqual(
            snapshot["models"],
            ["deepseek-chat", "claude-opus-5", "gpt-5-codex"],
        )
        self.assertEqual(
            snapshot["freshness"]["latest_request_at"],
            "2026-12-27T20:00:00+08:00",
        )

    def test_activity_window_only_widens_the_recency_horizon(self) -> None:
        # The call takes no statistics range and no family filter, so a wider
        # window can only pull older requests back into the recency horizon.
        wide = activity_snapshot(self.db_path, window_seconds=3600, now=self.now)
        self.assertEqual(
            wide["families"],
            ["ds", "claude", "gpt", "grok", "gemini"],
        )
        self.assertEqual(
            wide["models"],
            [
                "deepseek-chat",
                "claude-opus-5",
                "gpt-5-codex",
                "grok-4",
                "gemini-3-pro",
            ],
        )

    def test_future_and_unknown_models_never_activate_families(self) -> None:
        future_db = Path(self.temp_directory.name) / "future.db"
        create_activity_fixture(
            future_db,
            self.now,
            offsets={
                "now": 30,
                "boundary": 31,
                "recent": 29,
                "stale": 45,
                "wide": 50,
                "unknown": -12,
                "future": 30,
            },
        )
        snapshot = activity_snapshot(future_db, window_seconds=60, now=self.now)
        self.assertEqual(snapshot["families"], [])
        self.assertEqual(snapshot["models"], [])
        self.assertIsNone(snapshot["freshness"]["latest_request_at"])

    def test_parse_activity_window_defaults_and_bounds(self) -> None:
        self.assertEqual(parse_activity_window({}), 60)
        self.assertEqual(parse_activity_window({"window": [""]}), 60)
        self.assertEqual(parse_activity_window({"window": ["30"]}), 30)
        self.assertEqual(parse_activity_window({"window": ["3600"]}), 3600)
        for params in (
            {"window": ["0"]},
            {"window": ["abc"]},
            {"window": ["60s"]},
            {"window": ["-5"]},
            {"window": ["3601"]},
            {"window": ["60", "30"]},
            {"window": ["60"], "family": ["ds"]},
            {"family": ["ds"]},
        ):
            with self.subTest(params=params):
                with self.assertRaises(ApiValidationError):
                    parse_activity_window(params)


class HttpApiTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "fixture.db"
        self.settings_path = Path(self.temp_directory.name) / "settings.json"
        create_fixture(self.db_path)
        self.settings_path.write_text(
            json.dumps(
                {
                    "usageDisplay": {
                        "currency": "CNY",
                        "exchangeRates": {"CNY": 7.2},
                        "rateSource": "auto",
                        "autoExchangeRates": {"CNY": 6.685703},
                        "rateFetchedAt": 1798513048193,
                        "rateProvider": "open.er-api.com",
                    }
                }
            ),
            encoding="utf-8",
        )
        self.server = DashboardHTTPServer(
            ("127.0.0.1", 0),
            DashboardRequestHandler,
            self.db_path,
            self.settings_path,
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
            "/api/usage?start=2026-12-27&end=2026-12-27"
        )

        self.assertEqual(health_status, 200)
        self.assertTrue(health["read_only"])
        self.assertEqual(meta_status, 200)
        self.assertEqual(meta["total_requests"], 5)
        self.assertAlmostEqual(meta["default_rate"], 6.685703)
        self.assertEqual(meta["rate"]["rate_source"], "cc-switch")
        self.assertEqual(meta["rate"]["rate_state"], "auto")
        self.assertEqual(usage_status, 200)
        self.assertEqual(usage["totals"]["request_count"], 3)
        self.assertEqual(usage["by_model"][0]["cache_read_tokens"], 600)
        self.assertAlmostEqual(usage["by_model"][0]["cache_hit_rate"], 0.588235)
        self.assertAlmostEqual(usage["conversion"]["usd_to_cny"], 6.685703)
        self.assertEqual(usage["conversion"]["rate_source"], "cc-switch")
        self.assertEqual(usage["conversion"]["rate_state"], "auto")
        self.assertAlmostEqual(
            usage["totals"]["cost_cny"],
            usage["totals"]["cost_usd"] * 6.685703,
            places=7,
        )

    def test_meta_and_usage_reload_settings_and_explicit_rate_wins(self) -> None:
        _, initial_usage = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27"
        )
        self.assertAlmostEqual(initial_usage["conversion"]["usd_to_cny"], 6.685703)

        self.settings_path.write_text(
            json.dumps(
                {
                    "usageDisplay": {
                        "currency": "CNY",
                        "rate_source": "auto",
                        "auto_rate_cny": 6.8,
                        "manual_rate_cny": 7.3,
                    }
                }
            ),
            encoding="utf-8",
        )
        _, updated_meta = self.get_json("/api/meta")
        _, updated_usage = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27"
        )
        self.assertAlmostEqual(updated_meta["default_rate"], 6.8)
        self.assertAlmostEqual(updated_usage["conversion"]["usd_to_cny"], 6.8)

        _, overridden_usage = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27&rate=7.35"
        )
        self.assertAlmostEqual(overridden_usage["conversion"]["usd_to_cny"], 7.35)
        self.assertEqual(overridden_usage["conversion"]["rate_source"], "request")
        self.assertEqual(overridden_usage["conversion"]["rate_state"], "explicit")

    def test_invalid_range_is_useful_4xx(self) -> None:
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(
                f"{self.base_url}/api/usage?start=2026-12-28&end=2026-12-27&rate=7.2",
                timeout=3,
            )
        self.assertEqual(caught.exception.code, 400)
        payload = json.loads(caught.exception.read().decode("utf-8"))
        self.assertEqual(payload["error"]["code"], "reversed_range")

    def test_rolling_window_endpoint_and_validation(self) -> None:
        status, usage = self.get_json("/api/usage?window=5m")
        self.assertEqual(status, 200)
        self.assertEqual(usage["mode"], "rolling")
        self.assertEqual(usage["range"]["bucket_count"], 10)
        self.assertEqual(usage["trend"]["bucket_count"], 10)
        self.assertEqual(len(usage["trend"]["buckets"]), 10)
        self.assertAlmostEqual(usage["conversion"]["usd_to_cny"], 6.685703)
        self.assertEqual(usage["conversion"]["rate_source"], "cc-switch")

        for path, expected_code in [
            ("/api/usage?window=abc&rate=7.2", "invalid_window"),
            ("/api/usage?window=0m&rate=7.2", "invalid_window"),
            (
                "/api/usage?window=5m&start=2026-12-27&end=2026-12-27&rate=7.2",
                "conflicting_parameters",
            ),
        ]:
            with self.subTest(path=path):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    urllib.request.urlopen(f"{self.base_url}{path}", timeout=3)
                self.assertEqual(caught.exception.code, 400)
                payload = json.loads(caught.exception.read().decode("utf-8"))
                self.assertEqual(payload["error"]["code"], expected_code)

    def test_family_filter_endpoint_and_validation(self) -> None:
        status, filtered = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27&family=ds"
        )
        self.assertEqual(status, 200)
        self.assertEqual(filtered["filter"], {"model_families": ["ds"]})
        self.assertEqual(filtered["totals"]["request_count"], 0)
        self.assertEqual(filtered["by_model"], [])

        _, all_families = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27&family=all"
        )
        self.assertEqual(all_families["filter"]["model_families"], [])
        self.assertEqual(all_families["totals"]["request_count"], 3)

        _, multi = self.get_json(
            "/api/usage?start=2026-12-27&end=2026-12-27&family=ds,grok"
        )
        self.assertEqual(multi["filter"], {"model_families": ["ds", "grok"]})
        self.assertEqual(multi["totals"]["request_count"], 0)

        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(
                f"{self.base_url}/api/usage?window=5m&family=llama&rate=7.2",
                timeout=3,
            )
        self.assertEqual(caught.exception.code, 400)
        payload = json.loads(caught.exception.read().decode("utf-8"))
        self.assertEqual(payload["error"]["code"], "invalid_family")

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


class ActivityApiTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.temp_directory.name) / "activity.db"
        self.settings_path = Path(self.temp_directory.name) / "settings.json"
        self.settings_path.write_text("{}", encoding="utf-8")
        self.now = normalize_captured_now(utc_now())
        create_activity_fixture(
            self.db_path,
            self.now,
            offsets={
                "now": -2,
                "boundary": -55,
                "recent": -40,
                "stale": -90,
                "wide": -1800,
            },
        )
        self.server = DashboardHTTPServer(
            ("127.0.0.1", 0),
            DashboardRequestHandler,
            self.db_path,
            self.settings_path,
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

    def test_activity_endpoint_reports_recent_families_only(self) -> None:
        status, payload = self.get_json("/api/activity?window=60")
        self.assertEqual(status, 200)
        self.assertEqual(payload["mode"], "activity")
        self.assertEqual(payload["window_seconds"], 60)
        self.assertEqual(payload["families"], ["ds", "claude", "gpt"])
        self.assertEqual(
            payload["models"],
            ["deepseek-chat", "claude-opus-5", "gpt-5-codex"],
        )
        self.assertIsNotNone(payload["freshness"]["latest_request_at"])

        status, default_payload = self.get_json("/api/activity")
        self.assertEqual(status, 200)
        self.assertEqual(default_payload["window_seconds"], 60)
        self.assertEqual(default_payload["families"], ["ds", "claude", "gpt"])

        status, wide = self.get_json("/api/activity?window=3600")
        self.assertEqual(status, 200)
        self.assertEqual(wide["families"], ["ds", "claude", "gpt", "grok", "gemini"])

    def test_activity_endpoint_rejects_ranges_and_invalid_windows(self) -> None:
        for path, expected_code in [
            ("/api/activity?window=abc", "invalid_window"),
            ("/api/activity?window=0", "invalid_window"),
            ("/api/activity?window=3601", "invalid_window"),
            ("/api/activity?window=60&family=ds", "unsupported_parameter"),
            (
                "/api/activity?window=60&start=2026-12-27&end=2026-12-27",
                "unsupported_parameter",
            ),
            ("/api/activity?window=60&window=30", "duplicate_parameter"),
        ]:
            with self.subTest(path=path):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    urllib.request.urlopen(f"{self.base_url}{path}", timeout=3)
                self.assertEqual(caught.exception.code, 400)
                payload = json.loads(caught.exception.read().decode("utf-8"))
                self.assertEqual(payload["error"]["code"], expected_code)


if __name__ == "__main__":
    unittest.main()
