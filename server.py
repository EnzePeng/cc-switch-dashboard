from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import socket
import sqlite3
import sys
import threading
import traceback
from dataclasses import dataclass
from datetime import date, datetime, time, timedelta, timezone
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Mapping, Optional, Sequence, Tuple
from urllib.parse import parse_qs, quote, urlparse


for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")


APP_NAME = "CC Switch 用量仪表盘"
APP_VERSION = "1.0.0"
SERVER_VERSION = f"CCSwitchDashboard/{APP_VERSION}"
TIMEZONE_NAME = "Asia/Shanghai"
SHANGHAI_TZ = timezone(timedelta(hours=8), name="Asia/Shanghai")
DEFAULT_HOST = "0.0.0.0"
DEFAULT_PORT = 8787
DEFAULT_DB_PATH = Path.home() / ".cc-switch" / "cc-switch.db"
DEFAULT_SETTINGS_PATH = Path.home() / ".cc-switch" / "settings.json"
DEFAULT_RATE = Decimal("7.20")
MIN_RATE = Decimal("0.0001")
MAX_RATE = Decimal("1000")
MIN_CC_SWITCH_RATE = Decimal("0.01")
MAX_CC_SWITCH_RATE = Decimal("100")
MAX_RANGE_DAYS = 366
MIN_SUPPORTED_DATE = date(1970, 1, 1)
ROLLING_WINDOWS = {
    "5m": {
        "label": "最近 5 分钟",
        "duration_seconds": 5 * 60,
        "bucket_seconds": 30,
        "auto_refresh_seconds": 30,
    },
    "1h": {
        "label": "最近 1 小时",
        "duration_seconds": 60 * 60,
        "bucket_seconds": 5 * 60,
        "auto_refresh_seconds": 60,
    },
}
MAX_ROLLING_MINUTES = 1440
ROLLING_MINUTE_PATTERN = re.compile(r"^(\d{1,4})m$")
ROLLING_BUCKET_CHOICES = (30, 60, 120, 300, 600, 900, 1800, 3600)
MODEL_FAMILY_VALUES = ("ds", "claude", "gpt", "grok", "gemini")
MODEL_FAMILY_ALIASES = {
    "deepseek": "ds",
    "xai": "grok",
    "x-ai": "grok",
    "google": "gemini",
}
ACTIVITY_DEFAULT_WINDOW_SECONDS = 60
ACTIVITY_MIN_WINDOW_SECONDS = 1
ACTIVITY_MAX_WINDOW_SECONDS = 3600


def normalize_model_families(values: Optional[Sequence[str]]) -> Tuple[str, ...]:
    """Parse a comma-separated (or repeated) family filter into canonical order."""
    selected = set()
    for raw in values or ():
        for part in str(raw).split(","):
            text = part.strip().lower()
            if text in ("", "all", "any"):
                continue
            text = MODEL_FAMILY_ALIASES.get(text, text)
            if text not in MODEL_FAMILY_VALUES:
                supported = "、".join(MODEL_FAMILY_VALUES)
                raise ApiValidationError(
                    "invalid_family",
                    f"不支持的模型家族筛选，可选值为 {supported}（逗号分隔可多选，或 all 表示全部）。",
                )
            selected.add(text)
    return tuple(value for value in MODEL_FAMILY_VALUES if value in selected)


def _custom_rolling_window(minutes: int) -> Dict[str, Any]:
    duration_seconds = minutes * 60
    bucket_seconds = next(
        (
            candidate
            for candidate in ROLLING_BUCKET_CHOICES
            if duration_seconds / candidate <= 24
        ),
        ROLLING_BUCKET_CHOICES[-1],
    )
    if minutes <= 10:
        auto_refresh_seconds = 30
    elif minutes <= 60:
        auto_refresh_seconds = 60
    else:
        auto_refresh_seconds = 300
    return {
        "label": f"最近 {minutes} 分钟",
        "duration_seconds": duration_seconds,
        "bucket_seconds": bucket_seconds,
        "auto_refresh_seconds": auto_refresh_seconds,
    }


def resolve_rolling_window(window_key: str) -> Optional[Dict[str, Any]]:
    preset = ROLLING_WINDOWS.get(window_key)
    if preset is not None:
        return preset
    match = ROLLING_MINUTE_PATTERN.match(window_key or "")
    if not match:
        return None
    minutes = int(match.group(1))
    if minutes < 1 or minutes > MAX_ROLLING_MINUTES:
        return None
    return _custom_rolling_window(minutes)


def _rolling_granularity_label(bucket_seconds: int) -> str:
    if bucket_seconds < 60:
        return f"{bucket_seconds} 秒"
    if bucket_seconds < 3600:
        return f"{bucket_seconds // 60} 分钟"
    return f"{bucket_seconds // 3600} 小时"
DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")
FRONTEND_DIR = Path(__file__).resolve().parent / "frontend"

STATIC_FILES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/styles.css": ("styles.css", "text/css; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/favicon.svg": ("favicon.svg", "image/svg+xml"),
}

SECURITY_HEADERS = {
    "Content-Security-Policy": (
        "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
        "img-src 'self' data:; connect-src 'self'; object-src 'none'; "
        "base-uri 'none'; frame-ancestors 'none'; form-action 'self'"
    ),
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
    "Cross-Origin-Resource-Policy": "same-origin",
}


class ApiValidationError(ValueError):
    def __init__(self, code: str, message: str, status: int = 400) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status


@dataclass(frozen=True)
class UsageRequest:
    mode: str
    rate: Decimal
    start_date: Optional[date] = None
    end_date: Optional[date] = None
    window: Optional[str] = None
    rate_explicit: bool = False
    families: Tuple[str, ...] = ()


@dataclass(frozen=True)
class RateResolution:
    rate: Decimal
    source: str
    state: str
    reason: Optional[str] = None
    warning: Optional[str] = None
    provider: Optional[str] = None
    fetched_at_ms: Optional[int] = None
    settings_modified_at: Optional[str] = None

    def metadata(self) -> Dict[str, Any]:
        return {
            "rate_source": self.source,
            "rate_state": self.state,
            "rate_reason": self.reason,
            "rate_warning": self.warning,
            "rate_provider": self.provider,
            "rate_fetched_at_ms": self.fetched_at_ms,
            "rate_settings_modified_at": self.settings_modified_at,
        }


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def iso_utc(value: datetime) -> str:
    return value.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def iso_shanghai(value: datetime) -> str:
    return value.astimezone(SHANGHAI_TZ).isoformat(timespec="seconds")


def today_shanghai(now: Optional[datetime] = None) -> date:
    current = now or utc_now()
    if current.tzinfo is None:
        current = current.replace(tzinfo=timezone.utc)
    return current.astimezone(SHANGHAI_TZ).date()


def parse_date_value(value: str, field_label: str) -> date:
    if not DATE_PATTERN.fullmatch(value):
        raise ApiValidationError(
            "invalid_date",
            f"{field_label}必须使用 YYYY-MM-DD 格式。",
        )
    try:
        return date.fromisoformat(value)
    except ValueError as exc:
        raise ApiValidationError(
            "invalid_date",
            f"{field_label}不是有效日期。",
        ) from exc


def validate_date_range(
    start_text: str,
    end_text: str,
    now: Optional[datetime] = None,
) -> Tuple[date, date]:
    start_date = parse_date_value(start_text, "开始日期")
    end_date = parse_date_value(end_text, "结束日期")
    current_date = today_shanghai(now)

    if start_date < MIN_SUPPORTED_DATE:
        raise ApiValidationError(
            "date_out_of_bounds",
            f"开始日期不能早于 {MIN_SUPPORTED_DATE.isoformat()}。",
        )
    if start_date > end_date:
        raise ApiValidationError("reversed_range", "开始日期不能晚于结束日期。")
    if end_date > current_date:
        raise ApiValidationError("future_end_date", "结束日期不能晚于今天。")

    day_count = (end_date - start_date).days + 1
    if day_count > MAX_RANGE_DAYS:
        raise ApiValidationError(
            "range_too_large",
            f"日期范围不能超过 {MAX_RANGE_DAYS} 天。",
        )
    return start_date, end_date


def parse_rate(value: Optional[str], default_rate: Decimal = DEFAULT_RATE) -> Decimal:
    if value is None:
        return default_rate
    raw_value = value.strip()
    if not raw_value:
        raise ApiValidationError("invalid_rate", "汇率不能为空。")
    try:
        rate = Decimal(raw_value)
    except InvalidOperation as exc:
        raise ApiValidationError("invalid_rate", "汇率必须是有效数字。") from exc
    if not rate.is_finite() or rate < MIN_RATE or rate > MAX_RATE:
        raise ApiValidationError(
            "invalid_rate",
            f"汇率必须在 {MIN_RATE} 到 {MAX_RATE} 之间。",
        )
    return rate


class _RateSettingsError(ValueError):
    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


def _reject_json_constant(value: str) -> None:
    raise ValueError(f"Unsupported JSON numeric constant: {value}")


class CCRateResolver:
    """Resolve the default USD/CNY rate from CC Switch's read-only settings."""

    def __init__(self, settings_path: Path = DEFAULT_SETTINGS_PATH) -> None:
        self.settings_path = settings_path.expanduser()
        self._lock = threading.Lock()
        self._last_known: Optional[RateResolution] = None

    @staticmethod
    def _field(container: Mapping[str, Any], *names: str) -> Any:
        for name in names:
            if name in container and container[name] is not None:
                return container[name]
        return None

    @classmethod
    def _nested_cny_rate(
        cls,
        display: Mapping[str, Any],
        *map_names: str,
    ) -> Any:
        for map_name in map_names:
            rates = cls._field(display, map_name)
            if isinstance(rates, Mapping):
                return cls._field(rates, "CNY", "cny")
        return None

    @staticmethod
    def _parse_rate_value(value: Any) -> Optional[Decimal]:
        if value is None or isinstance(value, bool):
            return None
        try:
            rate = value if isinstance(value, Decimal) else Decimal(str(value))
        except (InvalidOperation, TypeError, ValueError):
            return None
        if (
            not rate.is_finite()
            or rate < MIN_CC_SWITCH_RATE
            or rate > MAX_CC_SWITCH_RATE
        ):
            return None
        return rate

    @staticmethod
    def _integer_metadata(value: Any) -> Optional[int]:
        if value is None or isinstance(value, bool):
            return None
        try:
            parsed = int(value)
        except (TypeError, ValueError, OverflowError):
            return None
        return parsed if parsed >= 0 else None

    @staticmethod
    def _string_metadata(value: Any) -> Optional[str]:
        if not isinstance(value, str):
            return None
        stripped = value.strip()
        return stripped or None

    def _resolve_display(
        self,
        display: Mapping[str, Any],
        settings_modified_at: Optional[str],
    ) -> RateResolution:
        currency = self._string_metadata(self._field(display, "currency"))
        if currency is not None and currency.upper() != "CNY":
            raise _RateSettingsError("unsupported_currency")

        source = self._string_metadata(
            self._field(display, "rate_source", "rateSource")
        )
        if source is None:
            raise _RateSettingsError("rate_source_missing")
        source = source.lower()
        if source not in {"auto", "manual"}:
            raise _RateSettingsError("unsupported_rate_source")

        if source == "auto":
            raw_rate = self._field(
                display,
                "auto_rate_cny",
                "autoRateCny",
                "autoRateCNY",
            )
            if raw_rate is None:
                raw_rate = self._nested_cny_rate(
                    display,
                    "autoExchangeRates",
                    "auto_exchange_rates",
                )
            reason = "auto_rate_missing"
        else:
            raw_rate = self._field(
                display,
                "manual_rate_cny",
                "manualRateCny",
                "manualRateCNY",
            )
            if raw_rate is None:
                raw_rate = self._nested_cny_rate(
                    display,
                    "exchangeRates",
                    "exchange_rates",
                    "manualExchangeRates",
                    "manual_exchange_rates",
                )
            reason = "manual_rate_missing"

        rate = self._parse_rate_value(raw_rate)
        if rate is None:
            raise _RateSettingsError(
                "rate_invalid" if raw_rate is not None else reason
            )

        resolution = RateResolution(
            rate=rate,
            source="cc-switch",
            state=source,
            provider=self._string_metadata(
                self._field(display, "rate_provider", "rateProvider")
            ),
            fetched_at_ms=self._integer_metadata(
                self._field(
                    display,
                    "rate_fetched_at_ms",
                    "rateFetchedAtMs",
                    "rateFetchedAt",
                )
            ),
            settings_modified_at=settings_modified_at,
        )
        with self._lock:
            self._last_known = resolution
        return resolution

    def _fallback(
        self,
        reason: str,
        settings_modified_at: Optional[str] = None,
    ) -> RateResolution:
        labels = {
            "settings_missing": "settings.json 不存在",
            "settings_unreadable": "settings.json 无法读取",
            "settings_invalid_json": "settings.json 不是有效 JSON",
            "settings_invalid_structure": "settings.json 结构无效",
            "usage_display_missing": "缺少 usageDisplay",
            "unsupported_currency": "usageDisplay.currency 不是 CNY",
            "rate_source_missing": "缺少 rate_source/rateSource",
            "unsupported_rate_source": "rate_source/rateSource 不支持",
            "auto_rate_missing": "缺少自动汇率",
            "manual_rate_missing": "缺少手动汇率",
            "rate_invalid": "所选汇率无效",
        }
        detail = labels.get(reason, reason)
        with self._lock:
            last_known = self._last_known
        if last_known is not None:
            return RateResolution(
                rate=last_known.rate,
                source="fallback",
                state="last-known",
                reason=reason,
                warning=(
                    f"CC Switch 汇率设置不可用（{detail}），"
                    f"使用上次有效值 {last_known.rate}。"
                ),
                settings_modified_at=settings_modified_at,
            )
        return RateResolution(
            rate=DEFAULT_RATE,
            source="fallback",
            state="default",
            reason=reason,
            warning=(
                f"CC Switch 汇率设置不可用（{detail}），"
                f"使用默认值 {DEFAULT_RATE}。"
            ),
            settings_modified_at=settings_modified_at,
        )

    def resolve(self, explicit_rate: Optional[Decimal] = None) -> RateResolution:
        if explicit_rate is not None:
            return RateResolution(
                rate=explicit_rate,
                source="request",
                state="explicit",
                reason="query_parameter",
            )

        try:
            settings_stat = self.settings_path.stat()
        except FileNotFoundError:
            return self._fallback("settings_missing")
        except OSError:
            return self._fallback("settings_unreadable")

        settings_modified_at = iso_utc(
            datetime.fromtimestamp(settings_stat.st_mtime, tz=timezone.utc)
        )
        try:
            raw_settings = self.settings_path.read_text(encoding="utf-8-sig")
        except FileNotFoundError:
            return self._fallback("settings_missing", settings_modified_at)
        except (OSError, UnicodeError):
            return self._fallback("settings_unreadable", settings_modified_at)

        try:
            settings = json.loads(
                raw_settings,
                parse_float=Decimal,
                parse_constant=_reject_json_constant,
            )
        except (json.JSONDecodeError, TypeError, ValueError):
            return self._fallback("settings_invalid_json", settings_modified_at)

        if not isinstance(settings, Mapping):
            return self._fallback("settings_invalid_structure", settings_modified_at)
        display = settings.get("usageDisplay")
        if not isinstance(display, Mapping):
            return self._fallback("usage_display_missing", settings_modified_at)

        try:
            return self._resolve_display(display, settings_modified_at)
        except _RateSettingsError as exc:
            return self._fallback(exc.reason, settings_modified_at)
        except Exception:
            # A partially written or unexpectedly shaped settings file must never
            # take down usage reporting.
            return self._fallback("settings_invalid_structure", settings_modified_at)


def _single_query_value(
    params: Mapping[str, Sequence[str]],
    name: str,
    label: str,
    required: bool = True,
) -> Optional[str]:
    values = params.get(name)
    if not values:
        if required:
            raise ApiValidationError("missing_parameter", f"缺少参数 {name}（{label}）。")
        return None
    if len(values) != 1:
        raise ApiValidationError("duplicate_parameter", f"参数 {name} 只能提供一次。")
    return values[0]


def parse_usage_query(
    params: Mapping[str, Sequence[str]],
    now: Optional[datetime] = None,
    default_rate: Decimal = DEFAULT_RATE,
) -> Tuple[date, date, Decimal]:
    start_text = _single_query_value(params, "start", "开始日期")
    end_text = _single_query_value(params, "end", "结束日期")
    rate_text = _single_query_value(params, "rate", "美元兑人民币汇率", required=False)
    start_date, end_date = validate_date_range(start_text or "", end_text or "", now)
    return start_date, end_date, parse_rate(rate_text, default_rate=default_rate)


def normalize_captured_now(now: Optional[datetime] = None) -> datetime:
    captured = now or utc_now()
    if captured.tzinfo is None:
        captured = captured.replace(tzinfo=timezone.utc)
    return captured.astimezone(timezone.utc).replace(microsecond=0)


def parse_usage_request(
    params: Mapping[str, Sequence[str]],
    now: Optional[datetime] = None,
    default_rate: Decimal = DEFAULT_RATE,
) -> UsageRequest:
    window_text = _single_query_value(
        params,
        "window",
        "滚动时间窗口",
        required=False,
    )
    rate_text = _single_query_value(
        params,
        "rate",
        "美元兑人民币汇率",
        required=False,
    )
    family_text = _single_query_value(
        params,
        "family",
        "模型家族筛选",
        required=False,
    )
    families = normalize_model_families([family_text] if family_text is not None else [])

    if window_text is not None:
        if "start" in params or "end" in params:
            raise ApiValidationError(
                "conflicting_parameters",
                "window 不能与 start 或 end 日历参数同时使用。",
            )
        if resolve_rolling_window(window_text) is None:
            supported = "、".join(ROLLING_WINDOWS)
            raise ApiValidationError(
                "invalid_window",
                f"不支持的滚动窗口，可选值为 {supported}，或 1 到 {MAX_ROLLING_MINUTES} 分钟的分钟数加 m（例如 15m）。",
            )
        return UsageRequest(
            mode="rolling",
            rate=parse_rate(rate_text, default_rate=default_rate),
            window=window_text,
            rate_explicit=rate_text is not None,
            families=families,
        )

    start_text = _single_query_value(params, "start", "开始日期")
    end_text = _single_query_value(params, "end", "结束日期")
    start_date, end_date = validate_date_range(start_text or "", end_text or "", now)
    return UsageRequest(
        mode="calendar",
        rate=parse_rate(rate_text, default_rate=default_rate),
        start_date=start_date,
        end_date=end_date,
        rate_explicit=rate_text is not None,
        families=families,
    )


def date_epochs(start_date: date, end_date: date) -> Tuple[int, int]:
    start_at = datetime.combine(start_date, time.min, tzinfo=SHANGHAI_TZ)
    end_exclusive = datetime.combine(end_date + timedelta(days=1), time.min, tzinfo=SHANGHAI_TZ)
    return int(start_at.timestamp()), int(end_exclusive.timestamp())


def parse_activity_window(params: Mapping[str, Sequence[str]]) -> int:
    """Parse the /api/activity window in seconds; range and family filters are rejected."""

    unsupported = sorted(name for name in params if name != "window")
    if unsupported:
        raise ApiValidationError(
            "unsupported_parameter",
            "活动接口只接受 window 参数（秒），不接受日期区间或模型家族筛选。",
        )
    values = params.get("window")
    if not values:
        return ACTIVITY_DEFAULT_WINDOW_SECONDS
    if len(values) != 1:
        raise ApiValidationError("duplicate_parameter", "参数 window 只能提供一次。")
    text = str(values[0] or "").strip()
    if text == "":
        return ACTIVITY_DEFAULT_WINDOW_SECONDS
    if not re.fullmatch(r"[0-9]+", text):
        raise ApiValidationError(
            "invalid_window",
            f"window 必须是 {ACTIVITY_MIN_WINDOW_SECONDS} 到 {ACTIVITY_MAX_WINDOW_SECONDS} 之间的整数秒数。",
        )
    window_seconds = int(text)
    if window_seconds < ACTIVITY_MIN_WINDOW_SECONDS or window_seconds > ACTIVITY_MAX_WINDOW_SECONDS:
        raise ApiValidationError(
            "invalid_window",
            f"window 必须是 {ACTIVITY_MIN_WINDOW_SECONDS} 到 {ACTIVITY_MAX_WINDOW_SECONDS} 之间的整数秒数。",
        )
    return window_seconds


def epoch_to_date(epoch_seconds: int) -> date:
    return datetime.fromtimestamp(int(epoch_seconds), tz=SHANGHAI_TZ).date()


def epoch_to_iso(epoch_seconds: Optional[int]) -> Optional[str]:
    if epoch_seconds is None:
        return None
    return iso_shanghai(datetime.fromtimestamp(int(epoch_seconds), tz=timezone.utc))


def file_modified_at(path: Path) -> Optional[str]:
    try:
        modified = datetime.fromtimestamp(path.stat().st_mtime, tz=timezone.utc)
    except OSError:
        return None
    return iso_utc(modified)


def connect_readonly(db_path: Path) -> sqlite3.Connection:
    path = db_path.expanduser().resolve()
    if not path.is_file():
        raise FileNotFoundError(f"Database not found: {path}")
    uri_path = quote(path.as_posix(), safe="/:")
    connection = sqlite3.connect(f"file:{uri_path}?mode=ro", uri=True, timeout=5)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA query_only=ON")
    connection.execute("PRAGMA busy_timeout=5000")
    return connection


def _decimal(value: Any) -> Decimal:
    try:
        result = Decimal(str(value if value is not None else "0"))
    except InvalidOperation:
        return Decimal("0")
    return result if result.is_finite() else Decimal("0")


def _money_float(value: Decimal) -> float:
    return float(value.quantize(Decimal("0.00000001"), rounding=ROUND_HALF_UP))


def _share_float(value: Decimal) -> float:
    return float(value.quantize(Decimal("0.00000001"), rounding=ROUND_HALF_UP))


def _success_rate(request_count: int, success_count: int) -> Optional[float]:
    if request_count <= 0:
        return None
    return round(success_count / request_count, 6)


def _cache_hit_rate(cache_read_tokens: int, input_tokens: int) -> Optional[float]:
    if input_tokens <= 0:
        return None
    return round(cache_read_tokens / input_tokens, 6)


def _bucket_from_row(row: sqlite3.Row, rate: Decimal, total_cost: Decimal) -> Dict[str, Any]:
    request_count = int(row["request_count"] or 0)
    success_count = int(row["success_count"] or 0)
    input_tokens = int(row["input_tokens"] or 0)
    output_tokens = int(row["output_tokens"] or 0)
    cache_read_tokens = int(row["cache_read_tokens"] or 0)
    cache_creation_tokens = int(row["cache_creation_tokens"] or 0)
    cost_usd = _decimal(row["cost_usd"])
    cost_cny = cost_usd * rate
    share = cost_usd / total_cost if total_cost > 0 else Decimal("0")
    return {
        "request_count": request_count,
        "success_count": success_count,
        "failure_count": max(request_count - success_count, 0),
        "success_rate": _success_rate(request_count, success_count),
        "input_tokens": input_tokens,
        "output_tokens": output_tokens,
        "cache_read_tokens": cache_read_tokens,
        "cache_creation_tokens": cache_creation_tokens,
        "cache_hit_rate": _cache_hit_rate(cache_read_tokens, input_tokens),
        "total_tokens": input_tokens + output_tokens,
        "cost_usd": _money_float(cost_usd),
        "cost_cny": _money_float(cost_cny),
        "share": _share_float(share),
    }


MODEL_FAMILY_CASE_SQL = """
        CASE
            WHEN lower(COALESCE(model, '')) LIKE '%claude%' THEN 'claude'
            WHEN lower(COALESCE(model, '')) LIKE '%deepseek%'
                OR lower(COALESCE(model, '')) = 'ds'
                OR lower(COALESCE(model, '')) LIKE 'ds-%'
                OR lower(COALESCE(model, '')) LIKE 'ds\_%' ESCAPE '\\'
                THEN 'ds'
            WHEN lower(COALESCE(model, '')) LIKE '%gpt%'
                OR lower(COALESCE(model, '')) LIKE '%codex%'
                OR lower(COALESCE(model, '')) LIKE '%chatgpt%'
                OR lower(COALESCE(model, '')) LIKE '%openai%'
                THEN 'gpt'
            WHEN lower(COALESCE(model, '')) LIKE '%grok%' THEN 'grok'
            WHEN lower(COALESCE(model, '')) LIKE '%gemini%' THEN 'gemini'
            ELSE NULL
        END
    """


USAGE_CTE = f"""
WITH ranged AS (
    SELECT
        app_type,
        model,
        status_code,
        created_at,
        input_tokens,
        output_tokens,
        cache_read_tokens,
        cache_creation_tokens,
        COALESCE(CAST(total_cost_usd AS REAL), 0) AS cost_usd,
        date(created_at, 'unixepoch', '+8 hours') AS usage_date,
        CASE
            WHEN input_token_semantics = 1 THEN input_tokens
            ELSE input_tokens + cache_read_tokens + cache_creation_tokens
        END AS normalized_input_tokens,
        {MODEL_FAMILY_CASE_SQL} AS model_family
    FROM proxy_request_logs
    WHERE created_at >= ? AND created_at < ?
)
"""


def _family_filter_clause(families: Optional[Sequence[str]]) -> Tuple[str, Tuple[Any, ...]]:
    if not families:
        return "", ()
    placeholders = ", ".join("?" for _ in families)
    return f" WHERE model_family IN ({placeholders})", tuple(families)


def _query_summary_aggregates(
    connection: sqlite3.Connection,
    start_epoch: int,
    end_epoch: int,
    rate: Decimal,
    families: Optional[Sequence[str]] = None,
) -> Tuple[Dict[str, Any], Decimal, List[Dict[str, Any]], List[Dict[str, Any]], sqlite3.Row]:
    where_sql, family_params = _family_filter_clause(families)
    base_params = (start_epoch, end_epoch) + family_params
    totals_row = connection.execute(
        USAGE_CTE
        + """
        SELECT
            COUNT(*) AS request_count,
            SUM(CASE WHEN status_code BETWEEN 200 AND 299 THEN 1 ELSE 0 END)
                AS success_count,
            COALESCE(SUM(normalized_input_tokens), 0) AS input_tokens,
            COALESCE(SUM(output_tokens), 0) AS output_tokens,
            COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
            COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
            COALESCE(SUM(cost_usd), 0) AS cost_usd,
            MAX(created_at) AS latest_request_at
        FROM ranged
        """
        + where_sql,
        base_params,
    ).fetchone()

    total_cost = _decimal(totals_row["cost_usd"])
    totals = _bucket_from_row(totals_row, rate, total_cost)
    totals.pop("share", None)

    model_rows = connection.execute(
        USAGE_CTE
        + """
        SELECT
            model,
            COUNT(*) AS request_count,
            SUM(CASE WHEN status_code BETWEEN 200 AND 299 THEN 1 ELSE 0 END)
                AS success_count,
            COALESCE(SUM(normalized_input_tokens), 0) AS input_tokens,
            COALESCE(SUM(output_tokens), 0) AS output_tokens,
            COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
            COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
            COALESCE(SUM(cost_usd), 0) AS cost_usd
        FROM ranged
        """
        + where_sql
        + """
        GROUP BY model
        ORDER BY cost_usd DESC, request_count DESC, model COLLATE NOCASE
        """,
        base_params,
    ).fetchall()
    by_model = [
        {"model": row["model"], **_bucket_from_row(row, rate, total_cost)}
        for row in model_rows
    ]

    app_rows = connection.execute(
        USAGE_CTE
        + """
        SELECT
            app_type,
            COUNT(*) AS request_count,
            SUM(CASE WHEN status_code BETWEEN 200 AND 299 THEN 1 ELSE 0 END)
                AS success_count,
            COALESCE(SUM(normalized_input_tokens), 0) AS input_tokens,
            COALESCE(SUM(output_tokens), 0) AS output_tokens,
            COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
            COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
            COALESCE(SUM(cost_usd), 0) AS cost_usd
        FROM ranged
        """
        + where_sql
        + """
        GROUP BY app_type
        ORDER BY cost_usd DESC, request_count DESC, app_type COLLATE NOCASE
        """,
        base_params,
    ).fetchall()
    by_app_type = [
        {"app_type": row["app_type"], **_bucket_from_row(row, rate, total_cost)}
        for row in app_rows
    ]
    return totals, total_cost, by_model, by_app_type, totals_row


def _empty_metrics() -> Dict[str, Any]:
    return {
        "request_count": 0,
        "success_count": 0,
        "failure_count": 0,
        "success_rate": None,
        "input_tokens": 0,
        "output_tokens": 0,
        "cache_read_tokens": 0,
        "cache_creation_tokens": 0,
        "cache_hit_rate": None,
        "total_tokens": 0,
        "cost_usd": 0.0,
        "cost_cny": 0.0,
        "share": 0.0,
    }


def aggregate_usage(
    db_path: Path,
    start_date: date,
    end_date: date,
    rate: Decimal,
    generated_at: Optional[datetime] = None,
    families: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    start_epoch, end_epoch = date_epochs(start_date, end_date)
    where_sql, family_params = _family_filter_clause(families)
    base_params = (start_epoch, end_epoch) + family_params
    connection = connect_readonly(db_path)
    try:
        totals, total_cost, by_model, by_app_type, totals_row = _query_summary_aggregates(
            connection,
            start_epoch,
            end_epoch,
            rate,
            families=families,
        )

        daily_rows = connection.execute(
            USAGE_CTE
            + """
            SELECT
                usage_date,
                COUNT(*) AS request_count,
                SUM(CASE WHEN status_code BETWEEN 200 AND 299 THEN 1 ELSE 0 END)
                    AS success_count,
                COALESCE(SUM(normalized_input_tokens), 0) AS input_tokens,
                COALESCE(SUM(output_tokens), 0) AS output_tokens,
                COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(cost_usd), 0) AS cost_usd
            FROM ranged
            """
            + where_sql
            + """
            GROUP BY usage_date
            ORDER BY usage_date ASC
            """,
            base_params,
        ).fetchall()

        daily_by_date = {
            row["usage_date"]: _bucket_from_row(row, rate, total_cost)
            for row in daily_rows
        }
        daily: List[Dict[str, Any]] = []
        current_date = start_date
        while current_date <= end_date:
            date_text = current_date.isoformat()
            row = daily_by_date.get(date_text)
            if row is None:
                row = _empty_metrics()
            row.pop("share", None)
            daily.append({"date": date_text, **row})
            current_date += timedelta(days=1)

        now = generated_at or utc_now()
        return {
            "mode": "calendar",
            "range": {
                "mode": "calendar",
                "start_date": start_date.isoformat(),
                "end_date": end_date.isoformat(),
                "days": (end_date - start_date).days + 1,
                "timezone": TIMEZONE_NAME,
                "start_at": iso_shanghai(
                    datetime.combine(start_date, time.min, tzinfo=SHANGHAI_TZ)
                ),
                "end_exclusive": iso_shanghai(
                    datetime.combine(
                        end_date + timedelta(days=1),
                        time.min,
                        tzinfo=SHANGHAI_TZ,
                    )
                ),
            },
            "conversion": {
                "usd_to_cny": float(rate),
                "estimated": True,
            },
            "filter": {"model_families": list(families or ())},
            "totals": totals,
            "by_model": by_model,
            "by_app_type": by_app_type,
            "daily": daily,
            "generated_at": iso_utc(now),
            "freshness": {
                "latest_request_at": epoch_to_iso(totals_row["latest_request_at"]),
                "database_modified_at": file_modified_at(db_path),
            },
        }
    finally:
        connection.close()


def _rolling_bucket_label(start_epoch: int, bucket_seconds: int) -> str:
    label_time = datetime.fromtimestamp(start_epoch, tz=SHANGHAI_TZ)
    if bucket_seconds < 60:
        return label_time.strftime("%H:%M:%S")
    return label_time.strftime("%H:%M")


def aggregate_rolling_usage(
    db_path: Path,
    window_key: str,
    rate: Decimal,
    now: Optional[datetime] = None,
    families: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    window_config = resolve_rolling_window(window_key)
    if window_config is None:
        raise ValueError(f"Unsupported rolling window: {window_key}")

    captured_now = normalize_captured_now(now)
    duration_seconds = int(window_config["duration_seconds"])
    bucket_seconds = int(window_config["bucket_seconds"])
    bucket_count = duration_seconds // bucket_seconds
    end_epoch = int(captured_now.timestamp())
    start_epoch = end_epoch - duration_seconds
    start_at = datetime.fromtimestamp(start_epoch, tz=timezone.utc)

    where_sql, family_params = _family_filter_clause(families)
    connection = connect_readonly(db_path)
    try:
        totals, total_cost, by_model, by_app_type, totals_row = _query_summary_aggregates(
            connection,
            start_epoch,
            end_epoch,
            rate,
            families=families,
        )
        bucket_rows = connection.execute(
            USAGE_CTE
            + """
            SELECT
                CAST((created_at - ?) / ? AS INTEGER) AS bucket_index,
                COUNT(*) AS request_count,
                SUM(CASE WHEN status_code BETWEEN 200 AND 299 THEN 1 ELSE 0 END)
                    AS success_count,
                COALESCE(SUM(normalized_input_tokens), 0) AS input_tokens,
                COALESCE(SUM(output_tokens), 0) AS output_tokens,
                COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(cost_usd), 0) AS cost_usd
            FROM ranged
            """
            + where_sql
            + """
            GROUP BY bucket_index
            ORDER BY bucket_index ASC
            """,
            (start_epoch, end_epoch, start_epoch, bucket_seconds) + family_params,
        ).fetchall()

        buckets_by_index = {
            int(row["bucket_index"]): _bucket_from_row(row, rate, total_cost)
            for row in bucket_rows
        }
        buckets: List[Dict[str, Any]] = []
        for index in range(bucket_count):
            bucket_start_epoch = start_epoch + index * bucket_seconds
            bucket_end_epoch = bucket_start_epoch + bucket_seconds
            metrics = buckets_by_index.get(index)
            if metrics is None:
                metrics = _empty_metrics()
            metrics.pop("share", None)
            buckets.append(
                {
                    "start_at": iso_shanghai(
                        datetime.fromtimestamp(bucket_start_epoch, tz=timezone.utc)
                    ),
                    "end_exclusive": iso_shanghai(
                        datetime.fromtimestamp(bucket_end_epoch, tz=timezone.utc)
                    ),
                    "label": _rolling_bucket_label(bucket_start_epoch, bucket_seconds),
                    **metrics,
                }
            )

        end_at = datetime.fromtimestamp(end_epoch, tz=timezone.utc)
        granularity = _rolling_granularity_label(bucket_seconds)
        return {
            "mode": "rolling",
            "range": {
                "mode": "rolling",
                "window": window_key,
                "label": window_config["label"],
                "timezone": TIMEZONE_NAME,
                "start_at": iso_shanghai(start_at),
                "end_exclusive": iso_shanghai(end_at),
                "duration_seconds": duration_seconds,
                "bucket_seconds": bucket_seconds,
                "bucket_count": bucket_count,
                "auto_refresh_seconds": window_config["auto_refresh_seconds"],
            },
            "conversion": {
                "usd_to_cny": float(rate),
                "estimated": True,
            },
            "filter": {"model_families": list(families or ())},
            "totals": totals,
            "by_model": by_model,
            "by_app_type": by_app_type,
            "trend": {
                "granularity": granularity,
                "bucket_seconds": bucket_seconds,
                "bucket_count": bucket_count,
                "buckets": buckets,
            },
            "generated_at": iso_utc(captured_now),
            "freshness": {
                "latest_request_at": epoch_to_iso(totals_row["latest_request_at"]),
                "database_modified_at": file_modified_at(db_path),
            },
        }
    finally:
        connection.close()


def database_meta(
    db_path: Path,
    rate_resolution: Optional[RateResolution] = None,
) -> Dict[str, Any]:
    connection = connect_readonly(db_path)
    try:
        row = connection.execute(
            """
            SELECT MIN(created_at) AS min_created_at,
                   MAX(created_at) AS max_created_at,
                   COUNT(*) AS total_requests
            FROM proxy_request_logs
            """
        ).fetchone()
    finally:
        connection.close()

    min_created_at = row["min_created_at"]
    max_created_at = row["max_created_at"]
    available_start = epoch_to_date(min_created_at) if min_created_at is not None else None
    available_end = epoch_to_date(max_created_at) if max_created_at is not None else None
    if rate_resolution is None:
        rate_resolution = RateResolution(
            rate=DEFAULT_RATE,
            source="fallback",
            state="default",
            reason="rate_not_resolved",
            warning=f"未解析汇率，使用默认值 {DEFAULT_RATE}。",
        )
    rate_metadata = {
        "usd_to_cny": float(rate_resolution.rate),
        "estimated": True,
        **rate_resolution.metadata(),
    }
    return {
        "timezone": TIMEZONE_NAME,
        "available_range": {
            "start_date": available_start.isoformat() if available_start else None,
            "end_date": available_end.isoformat() if available_end else None,
        },
        "latest_request_at": epoch_to_iso(max_created_at),
        "database_modified_at": file_modified_at(db_path),
        "total_requests": int(row["total_requests"] or 0),
        "default_rate": float(rate_resolution.rate),
        "rate": rate_metadata,
        "generated_at": iso_utc(utc_now()),
    }


def activity_snapshot(
    db_path: Path,
    window_seconds: int = ACTIVITY_DEFAULT_WINDOW_SECONDS,
    now: Optional[datetime] = None,
) -> Dict[str, Any]:
    """Report model families that logged a request inside the recency window.

    The window is anchored to the current server time and deliberately ignores
    the selected statistics range and model-family filter, so avatars reflect
    live usage instead of period totals. A request whose age is exactly
    ``window_seconds`` still counts as recent.
    """

    if window_seconds < ACTIVITY_MIN_WINDOW_SECONDS or window_seconds > ACTIVITY_MAX_WINDOW_SECONDS:
        raise ApiValidationError(
            "invalid_window",
            f"window 必须是 {ACTIVITY_MIN_WINDOW_SECONDS} 到 {ACTIVITY_MAX_WINDOW_SECONDS} 之间的整数秒数。",
        )
    captured = normalize_captured_now(now)
    now_epoch = int(captured.timestamp())
    lower_epoch = now_epoch - int(window_seconds)
    connection = connect_readonly(db_path)
    try:
        rows = connection.execute(
            f"""
            SELECT
                model,
                {MODEL_FAMILY_CASE_SQL} AS model_family,
                MAX(created_at) AS latest_request_at
            FROM proxy_request_logs
            WHERE created_at >= ? AND created_at <= ?
            GROUP BY model
            """,
            (lower_epoch, now_epoch),
        ).fetchall()
    finally:
        connection.close()

    known_rows = sorted(
        (
            row
            for row in rows
            if row["model"] and str(row["model_family"]) in MODEL_FAMILY_VALUES
        ),
        key=lambda row: (
            MODEL_FAMILY_VALUES.index(str(row["model_family"])),
            str(row["model"]).lower(),
        ),
    )
    families = [
        value
        for value in MODEL_FAMILY_VALUES
        if any(str(row["model_family"]) == value for row in known_rows)
    ]
    models = [str(row["model"]) for row in known_rows]
    latest_request_at = max(
        (row["latest_request_at"] for row in known_rows),
        default=None,
    )
    return {
        "mode": "activity",
        "window_seconds": int(window_seconds),
        "timezone": TIMEZONE_NAME,
        "families": families,
        "models": models,
        "generated_at": iso_utc(captured),
        "freshness": {"latest_request_at": epoch_to_iso(latest_request_at)},
    }


def health_snapshot(db_path: Path) -> Dict[str, Any]:
    connection = connect_readonly(db_path)
    try:
        query_only = int(connection.execute("PRAGMA query_only").fetchone()[0])
        connection.execute("SELECT 1 FROM proxy_request_logs LIMIT 1").fetchone()
    finally:
        connection.close()
    return {
        "status": "ok",
        "database": "available",
        "read_only": query_only == 1,
        "timezone": TIMEZONE_NAME,
        "server_time": iso_shanghai(utc_now()),
        "database_modified_at": file_modified_at(db_path),
        "version": APP_VERSION,
    }


class DashboardHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    # Windows permits multiple listeners when SO_REUSEADDR is enabled, which
    # would hide a port conflict instead of reporting it.
    allow_reuse_address = os.name != "nt"

    def __init__(
        self,
        server_address: Tuple[str, int],
        handler_class: type,
        db_path: Path,
        settings_path: Optional[Path] = None,
    ) -> None:
        self.db_path = db_path
        self.settings_path = (settings_path or DEFAULT_SETTINGS_PATH).expanduser()
        self.rate_resolver = CCRateResolver(self.settings_path)
        super().__init__(server_address, handler_class)


class DashboardRequestHandler(BaseHTTPRequestHandler):
    server_version = SERVER_VERSION
    sys_version = ""

    def _send_security_headers(self) -> None:
        for header, value in SECURITY_HEADERS.items():
            self.send_header(header, value)

    def _send_json(
        self,
        status: int,
        payload: Mapping[str, Any],
        extra_headers: Optional[Mapping[str, str]] = None,
    ) -> None:
        body = json.dumps(
            payload,
            ensure_ascii=False,
            separators=(",", ":"),
        ).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._send_security_headers()
        if extra_headers:
            for header, value in extra_headers.items():
                self.send_header(header, value)
        self.end_headers()
        self.wfile.write(body)

    def _send_error_json(
        self,
        status: int,
        code: str,
        message: str,
        extra_headers: Optional[Mapping[str, str]] = None,
    ) -> None:
        self._send_json(
            status,
            {"error": {"code": code, "message": message}},
            extra_headers=extra_headers,
        )

    def _send_static(self, filename: str, content_type: str) -> None:
        path = (FRONTEND_DIR / filename).resolve()
        if path.parent != FRONTEND_DIR.resolve() or not path.is_file():
            self._send_error_json(HTTPStatus.NOT_FOUND, "not_found", "页面资源不存在。")
            return
        try:
            body = path.read_bytes()
        except OSError:
            self._send_error_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                "static_read_failed",
                "页面资源读取失败。",
            )
            return

        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self._send_security_headers()
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/health":
            self._handle_health()
            return
        if path == "/api/meta":
            self._handle_meta()
            return
        if path == "/api/usage":
            self._handle_usage(parsed.query)
            return
        if path == "/api/activity":
            self._handle_activity(parsed.query)
            return
        if path.startswith("/api/"):
            self._send_error_json(HTTPStatus.NOT_FOUND, "not_found", "接口不存在。")
            return

        static_file = STATIC_FILES.get(path)
        if static_file:
            self._send_static(*static_file)
            return
        self._send_error_json(HTTPStatus.NOT_FOUND, "not_found", "页面不存在。")

    def do_POST(self) -> None:
        self._reject_write_method()

    def do_PUT(self) -> None:
        self._reject_write_method()

    def do_PATCH(self) -> None:
        self._reject_write_method()

    def do_DELETE(self) -> None:
        self._reject_write_method()

    def _reject_write_method(self) -> None:
        try:
            content_length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            content_length = 0
        if 0 < content_length <= 65536:
            self.rfile.read(content_length)
        self._send_error_json(
            HTTPStatus.METHOD_NOT_ALLOWED,
            "method_not_allowed",
            "该服务仅提供只读 GET 接口。",
            extra_headers={"Allow": "GET", "Connection": "close"},
        )

    def _handle_health(self) -> None:
        try:
            payload = health_snapshot(self.server.db_path)
        except (FileNotFoundError, sqlite3.Error):
            self._send_error_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                "database_unavailable",
                "无法读取 CC Switch 数据库。",
            )
            return
        self._send_json(HTTPStatus.OK, payload)

    def _handle_meta(self) -> None:
        try:
            rate_resolution = self.server.rate_resolver.resolve()
            payload = database_meta(self.server.db_path, rate_resolution)
        except (FileNotFoundError, sqlite3.Error):
            self._send_error_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                "database_unavailable",
                "无法读取 CC Switch 数据库，请确认 CC Switch 已安装并已产生请求日志。",
            )
            return
        self._send_json(HTTPStatus.OK, payload)

    def _handle_usage(self, query: str) -> None:
        try:
            params = parse_qs(query, keep_blank_values=True)
            captured_now = utc_now()
            default_rate_resolution = self.server.rate_resolver.resolve()
            usage_request = parse_usage_request(
                params,
                now=captured_now,
                default_rate=default_rate_resolution.rate,
            )
            rate_resolution = (
                self.server.rate_resolver.resolve(usage_request.rate)
                if usage_request.rate_explicit
                else default_rate_resolution
            )
            if usage_request.mode == "rolling":
                payload = aggregate_rolling_usage(
                    self.server.db_path,
                    usage_request.window or "",
                    usage_request.rate,
                    now=captured_now,
                    families=usage_request.families,
                )
            else:
                start_date = usage_request.start_date
                end_date = usage_request.end_date
                if start_date is None or end_date is None:
                    raise RuntimeError("Calendar usage request is missing dates")
                payload = aggregate_usage(
                    self.server.db_path,
                    start_date,
                    end_date,
                    usage_request.rate,
                    generated_at=captured_now,
                    families=usage_request.families,
                )
            payload["conversion"].update(rate_resolution.metadata())
        except ApiValidationError as exc:
            self._send_error_json(exc.status, exc.code, exc.message)
            return
        except (FileNotFoundError, sqlite3.Error):
            self._send_error_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                "database_unavailable",
                "无法读取 CC Switch 数据库，请确认 CC Switch 已安装并已产生请求日志。",
            )
            return
        except Exception:
            traceback.print_exc()
            self._send_error_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                "internal_error",
                "生成用量数据时发生内部错误。",
            )
            return
        self._send_json(HTTPStatus.OK, payload)

    def _handle_activity(self, query: str) -> None:
        try:
            params = parse_qs(query, keep_blank_values=True)
            window_seconds = parse_activity_window(params)
            payload = activity_snapshot(
                self.server.db_path,
                window_seconds=window_seconds,
            )
        except ApiValidationError as exc:
            self._send_error_json(exc.status, exc.code, exc.message)
            return
        except (FileNotFoundError, sqlite3.Error):
            self._send_error_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                "database_unavailable",
                "无法读取 CC Switch 数据库，请确认 CC Switch 已安装并已产生请求日志。",
            )
            return
        except Exception:
            traceback.print_exc()
            self._send_error_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                "internal_error",
                "读取最近请求活动时发生内部错误。",
            )
            return
        self._send_json(HTTPStatus.OK, payload)

    def log_message(self, format: str, *args: Any) -> None:
        print(
            f"[{datetime.now(SHANGHAI_TZ).strftime('%Y-%m-%d %H:%M:%S')}] "
            f"{self.address_string()} {format % args}",
            file=sys.stderr,
        )


def discover_lan_addresses() -> List[str]:
    found: List[str] = []
    private_networks = (
        ipaddress.ip_network("10.0.0.0/8"),
        ipaddress.ip_network("172.16.0.0/12"),
        ipaddress.ip_network("192.168.0.0/16"),
    )

    try:
        _, _, addresses = socket.gethostbyname_ex(socket.gethostname())
        found.extend(addresses)
    except OSError:
        pass

    probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        probe.connect(("8.8.8.8", 80))
        found.append(probe.getsockname()[0])
    except OSError:
        pass
    finally:
        probe.close()

    unique_private: List[str] = []
    for address in found:
        try:
            parsed = ipaddress.ip_address(address)
        except ValueError:
            continue
        if parsed.version != 4 or parsed.is_loopback or parsed.is_link_local:
            continue
        if not any(parsed in network for network in private_networks):
            continue
        text = str(parsed)
        if text not in unique_private:
            unique_private.append(text)
    return unique_private


def print_startup_urls(host: str, port: int, db_path: Path, settings_path: Path) -> None:
    desktop_url = f"http://127.0.0.1:{port}"
    print("")
    print(APP_NAME)
    print(f"数据库: {db_path}（只读）")
    print(f"汇率设置: {settings_path}（只读）")
    print(f"桌面访问: {desktop_url}")
    if host in {"0.0.0.0", ""}:
        lan_addresses = discover_lan_addresses()
        if lan_addresses:
            for address in lan_addresses:
                print(f"局域网访问: http://{address}:{port}")
        else:
            print("局域网地址: 未检测到，请运行 ipconfig 查看本机 IPv4 地址。")
        print("手机连接: 与电脑保持同一 Wi-Fi，并使用上面的局域网 URL。")
    else:
        print(f"监听地址: http://{host}:{port}")
    print("停止服务: 按 Ctrl+C")
    print("")


def build_parser() -> argparse.ArgumentParser:
    def port_value(value: str) -> int:
        try:
            parsed = int(value)
        except ValueError as exc:
            raise argparse.ArgumentTypeError("端口必须是整数") from exc
        if not 1 <= parsed <= 65535:
            raise argparse.ArgumentTypeError("端口必须在 1 到 65535 之间")
        return parsed

    parser = argparse.ArgumentParser(description="只读 CC Switch 用量仪表盘")
    parser.add_argument(
        "--host",
        default=os.environ.get("CCS_DASHBOARD_HOST", DEFAULT_HOST),
        help=f"监听地址，默认 {DEFAULT_HOST}",
    )
    parser.add_argument(
        "--port",
        type=port_value,
        default=os.environ.get("CCS_DASHBOARD_PORT", str(DEFAULT_PORT)),
        help=f"监听端口，默认 {DEFAULT_PORT}，也可设置 CCS_DASHBOARD_PORT",
    )
    parser.add_argument(
        "--db",
        default=os.environ.get("CCS_DB_PATH", str(DEFAULT_DB_PATH)),
        help="cc-switch.db 路径",
    )
    parser.add_argument(
        "--settings",
        default=os.environ.get("CCS_SETTINGS_PATH", str(DEFAULT_SETTINGS_PATH)),
        help="CC Switch settings.json 路径",
    )
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    db_path = Path(args.db).expanduser().resolve()
    settings_path = Path(args.settings).expanduser().resolve()
    if not db_path.is_file():
        print(f"错误: 找不到数据库 {db_path}", file=sys.stderr)
        print(
            "请先运行 CC Switch 产生请求日志，或设置 CCS_DB_PATH 指向正确文件。",
            file=sys.stderr,
        )
        return 1

    try:
        server = DashboardHTTPServer(
            (args.host, args.port),
            DashboardRequestHandler,
            db_path,
            settings_path,
        )
    except OSError as exc:
        occupied = getattr(exc, "winerror", None) == 10048 or exc.errno in {48, 98, 10048}
        if occupied:
            print(
                f"错误: 端口 {args.port} 已被占用。"
                f"请关闭占用进程，或设置 CCS_DASHBOARD_PORT 改用其他端口。",
                file=sys.stderr,
            )
        else:
            print(f"错误: 无法监听 {args.host}:{args.port}: {exc}", file=sys.stderr)
        return 1

    actual_port = server.server_address[1]
    print_startup_urls(args.host, actual_port, db_path, settings_path)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n正在停止服务...")
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
