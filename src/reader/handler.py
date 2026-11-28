from __future__ import annotations

import json
import os
import re
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import date
from pathlib import Path
from typing import Any, Protocol

from pydantic import BaseModel

from common.adapters.secrets import load_alpaca_credentials
from common.config import RuntimeSettings, StorageSettings
from common.env import load_env_file
from common.errors import (
    BrokerError,
    ConfigurationError,
    DataValidationError,
    NotFoundError,
    StorageError,
)
from common.logging import configure_logging, get_logger
from common.secrets import SecretsSettings
from common.storage import S3Storage
from optimizer.core.models import Proposal
from reader.core.models import BacktestReport, MonitorSnapshot
from reader.core.prices import AlpacaPriceFeed, HistoricalPrices, PriceQuote
from reader.core.repository import (
    DynamoCurrentState,
    DynamoMonitorHistory,
    MonitorHistory,
    S3GoldRepository,
    StateReader,
)
from reader.core.service import ReaderService

logger = get_logger(__name__)

_CONTENT_TYPE = "application/json"
_PROPOSAL_ROUTE = "GET /proposal"
_METRICS_ROUTE = "GET /metrics"
_MONITOR_ROUTE = "GET /monitor"
_BACKTEST_ROUTE = "GET /backtest"
_PRICES_ROUTE = "GET /prices"
_SYMBOL_PATTERN = re.compile(r"^[A-Z][A-Z0-9.\-]{0,9}$")
_MAX_SYMBOLS = 30


@dataclass(frozen=True)
class ReaderDependencies:
    service: ReaderRunner
    prices: PriceFeedRunner | None


class ReaderRunner(Protocol):
    """Read-only API contract consumed by the handler."""

    def get_proposal(self, run_date: date | None = None) -> Proposal: ...

    def get_metrics(self, run_date: date | None = None) -> dict[str, object]: ...

    def get_monitor(self) -> MonitorSnapshot: ...

    def get_backtest(self) -> BacktestReport: ...


class PriceFeedRunner(Protocol):
    def fetch(self, symbols: list[str]) -> PriceQuote: ...

    def fetch_history(self, symbols: list[str], days: int) -> HistoricalPrices: ...


def handler(event: Mapping[str, Any], _context: object | None = None) -> dict[str, Any]:
    """AWS Lambda entry point behind the read-only HTTP API."""
    load_env_file(Path(".env"))
    configure_logging()
    deps = build_dependencies()
    return run_reader(event, deps)


def run_reader(event: Mapping[str, Any], deps: ReaderDependencies) -> dict[str, Any]:
    """Route one HTTP API v2 event to the read service.

    Precondition: ``event`` follows the API Gateway HTTP API v2 payload.
    Postcondition: returns a Lambda proxy response; client errors map to 400 or
    404 with safe messages and unexpected failures log context and return 500.
    """
    route = event.get("routeKey")
    try:
        run_date = _parse_run_date(event.get("queryStringParameters"))
        if route == _PROPOSAL_ROUTE:
            payload: Any = deps.service.get_proposal(run_date)
        elif route == _METRICS_ROUTE:
            payload = deps.service.get_metrics(run_date)
        elif route == _MONITOR_ROUTE:
            payload = deps.service.get_monitor()
        elif route == _BACKTEST_ROUTE:
            payload = deps.service.get_backtest()
        elif route == _PRICES_ROUTE:
            if deps.prices is None:
                return _response(503, {"message": "price feed not configured"})
            payload = _get_prices(event, deps.service, deps.prices, run_date)
        else:
            raise NotFoundError(f"no route for {route}")
    except NotFoundError as exc:
        return _response(404, {"message": str(exc)})
    except DataValidationError as exc:
        return _response(400, {"message": str(exc)})
    except (StorageError, ConfigurationError):
        logger.exception("reader request failed", extra={"route": route})
        return _response(500, {"message": "internal error"})
    except BrokerError:
        logger.exception("price feed unavailable", extra={"route": route})
        return _response(502, {"message": "price feed unavailable"})
    except Exception:
        logger.exception("unexpected reader failure", extra={"route": route})
        return _response(500, {"message": "internal error"})
    logger.info(
        "reader request served",
        extra={"route": route, "run_date": run_date.isoformat() if run_date else None},
    )
    return _response(200, _jsonable(payload))


def build_dependencies() -> ReaderDependencies:
    runtime = RuntimeSettings.from_environment()
    storage_settings = StorageSettings.from_environment()
    storage = S3Storage(region_name=runtime.aws_region)
    service = ReaderService(
        gold=S3GoldRepository(storage, storage_settings.gold_bucket),
        state=_build_state(runtime),
        monitor_history=_build_monitor_history(runtime),
    )
    return ReaderDependencies(service=service, prices=_build_price_feed(runtime))


def _build_price_feed(runtime: RuntimeSettings) -> PriceFeedRunner | None:
    """Build the Alpaca data-only price feed from the SSM credentials.

    Data requests use the same keys as trading; no paper-url check applies
    because no client here can submit orders (AGENTS.md 6 applies to the
    executor's trading client, not to a read-only data feed). A deployment
    without the SSM variables degrades gracefully: only GET /prices answers
    503 while every other route keeps working.
    """
    try:
        secrets = SecretsSettings.from_environment()
    except ConfigurationError:
        logger.warning(
            "alpaca credential parameters not set, GET /prices disabled",
        )
        return None
    credentials = load_alpaca_credentials(
        api_key_parameter=secrets.api_key_parameter,
        secret_key_parameter=secrets.secret_key_parameter,
        region_name=runtime.aws_region,
    )
    return AlpacaPriceFeed(api_key=credentials.api_key, secret_key=credentials.secret_key)


def _get_prices(
    event: Mapping[str, Any], deps: ReaderRunner, feed: PriceFeedRunner, run_date: date | None
) -> Any:
    """Resolve the symbol list and fetch prices (latest or history mode).

    Without ``symbols`` the universe comes from the latest proposal weights,
    so the demo always quotes the assets the optimizer actually uses; no
    ticker list is hardcoded in the code (AGENTS.md section 3).
    ``?history=252`` switches to adjusted daily closes for that window.
    """
    parameters = event.get("queryStringParameters")
    history = _parse_history_days(parameters)
    symbols = _parse_symbols(parameters)
    if symbols is None:
        proposal = deps.get_proposal(run_date)
        symbols = sorted(proposal.weights)
        if not symbols:
            raise NotFoundError("no proposal is available to derive symbols from")
    if history is not None:
        return feed.fetch_history(symbols, history)
    return feed.fetch(symbols)


def _parse_history_days(parameters: Mapping[str, Any] | None) -> int | None:
    """Validate the optional ``history`` window (calendar/trading days).

    Returns None when absent (latest-price mode); raises DataValidationError
    outside 5..400 so the Lambda timeout can never be exceeded.
    """
    if parameters is None:
        return None
    raw = parameters.get("history")
    if raw is None or not str(raw).strip():
        return None
    try:
        days = int(str(raw).strip())
    except ValueError as exc:
        raise DataValidationError("history must be an integer") from exc
    if not 5 <= days <= 400:
        raise DataValidationError("history must be between 5 and 400 days")
    return days


def _parse_symbols(parameters: Mapping[str, Any] | None) -> list[str] | None:
    """Validate an optional comma-separated symbol list.

    Returns None when absent so the caller can fall back to the proposal
    universe; raises DataValidationError on malformed input.
    """
    if parameters is None:
        return None
    raw = parameters.get("symbols")
    if raw is None or not str(raw).strip():
        return None
    symbols: list[str] = []
    for token in str(raw).split(","):
        symbol = token.strip().upper()
        if not _SYMBOL_PATTERN.match(symbol):
            raise DataValidationError(f"invalid symbol: {token.strip()!r}")
        if symbol not in symbols:
            symbols.append(symbol)
    if not symbols:
        raise DataValidationError("symbols must not be empty")
    if len(symbols) > _MAX_SYMBOLS:
        raise DataValidationError(f"symbols must have at most {_MAX_SYMBOLS} entries")
    return symbols


def _build_state(runtime: RuntimeSettings) -> StateReader | None:
    table_name = os.environ.get("STATE_TABLE")
    if table_name is None or not table_name.strip():
        logger.warning("STATE_TABLE not set, monitor will fall back to proposal weights")
        return None
    return DynamoCurrentState(table_name.strip(), region_name=runtime.aws_region)


def _build_monitor_history(runtime: RuntimeSettings) -> MonitorHistory | None:
    table_name = os.environ.get("STATE_TABLE")
    if table_name is None or not table_name.strip():
        return None
    return DynamoMonitorHistory(table_name.strip(), region_name=runtime.aws_region)


def _jsonable(value: Any) -> Any:
    if isinstance(value, BaseModel):
        return value.model_dump(mode="json")
    if isinstance(value, Mapping):
        return {str(key): _jsonable(item) for key, item in value.items()}
    return value


def _parse_run_date(parameters: Mapping[str, Any] | None) -> date | None:
    if parameters is None:
        return None
    raw = parameters.get("run_date")
    if raw is None or not str(raw).strip():
        return None
    try:
        return date.fromisoformat(str(raw).strip())
    except ValueError as exc:
        raise DataValidationError("run_date must be an ISO date (YYYY-MM-DD)") from exc


def _response(status_code: int, payload: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "statusCode": status_code,
        "headers": {"content-type": _CONTENT_TYPE},
        "body": json.dumps(dict(payload), default=str),
    }
