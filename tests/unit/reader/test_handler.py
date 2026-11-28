from __future__ import annotations

import json
import os
from collections.abc import Iterator
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import boto3
import pytest
from moto import mock_aws

from common.errors import BrokerError
from reader.core.prices import HistoricalPrices, PricePoint, PriceQuote
from reader.handler import ReaderDependencies, build_dependencies, run_reader

BUCKET = "gold-test"
TABLE = "PortfolioStateTest"
_BACKTEST_FIXTURE = Path(__file__).resolve().parents[2] / "fixtures" / "backtest_report.json"


def _proposal_document() -> dict[str, Any]:
    return {
        "proposal_id": "2025-02-03-run-1",
        "metadata": {
            "run_id": "run-1",
            "run_date": "2025-02-03",
            "code_version": "abc123",
            "source": "alpaca",
            "fetched_at": "2025-02-03T21:30:00Z",
        },
        "created_at": "2025-02-03T21:45:00Z",
        "status": "PENDING",
        "rebalance_required": True,
        "weights": {"SPY": 0.6, "QQQ": 0.4},
        "actual_weights": {"SPY": 0.5, "QQQ": 0.5},
        "baseline_source": "state",
        "drift_l1": 0.2,
        "benchmark_weights": {},
        "metrics": {},
        "covariance_shrinkage": 0.1,
        "window_days": 252,
        "prices_ref": "2024-02-01..2025-01-31",
        "excluded": {},
        "run_date": "2025-02-03",
    }


@pytest.fixture
def environment() -> Iterator[None]:
    with mock_aws():
        s3 = boto3.client("s3", region_name="us-east-1")
        s3.create_bucket(Bucket=BUCKET)
        s3.put_object(
            Bucket=BUCKET,
            Key="latest.json",
            Body=json.dumps(_proposal_document()).encode("utf-8"),
        )
        dynamo = boto3.client("dynamodb", region_name="us-east-1")
        dynamo.create_table(
            TableName=TABLE,
            KeySchema=[
                {"AttributeName": "pk", "KeyType": "HASH"},
                {"AttributeName": "sk", "KeyType": "RANGE"},
            ],
            AttributeDefinitions=[
                {"AttributeName": "pk", "AttributeType": "S"},
                {"AttributeName": "sk", "AttributeType": "S"},
            ],
            BillingMode="PAY_PER_REQUEST",
        )
        os.environ["AWS_REGION"] = "us-east-1"
        os.environ["CODE_VERSION"] = "test"
        os.environ["CONFIG_DIR"] = "config"
        os.environ["BRONZE_BUCKET"] = "bronze"
        os.environ["QUARANTINE_BUCKET"] = "quarantine"
        os.environ["SILVER_BUCKET"] = "silver"
        os.environ["GOLD_BUCKET"] = BUCKET
        os.environ["STATE_TABLE"] = TABLE
        yield
        for name in (
            "AWS_REGION",
            "CODE_VERSION",
            "CONFIG_DIR",
            "BRONZE_BUCKET",
            "QUARANTINE_BUCKET",
            "SILVER_BUCKET",
            "GOLD_BUCKET",
            "STATE_TABLE",
        ):
            os.environ.pop(name, None)


def _deps() -> ReaderDependencies:
    return build_dependencies()


def _event(route: str, parameters: dict[str, str] | None = None) -> dict[str, Any]:
    event: dict[str, Any] = {"routeKey": route}
    if parameters is not None:
        event["queryStringParameters"] = parameters
    return event


def _body(response: dict[str, Any]) -> dict[str, Any]:
    return json.loads(response["body"])


def test_get_proposal_returns_latest(environment: None) -> None:
    response = run_reader(_event("GET /proposal"), _deps())
    assert response["statusCode"] == 200
    assert response["headers"]["content-type"] == "application/json"
    body = _body(response)
    assert body["proposal_id"] == "2025-02-03-run-1"
    assert body["run_date"] == "2025-02-03"


def test_get_proposal_by_run_date_uses_the_partition(environment: None) -> None:
    boto3.client("s3", region_name="us-east-1").put_object(
        Bucket=BUCKET,
        Key="run_date=2025-02-03/proposal.json",
        Body=json.dumps(_proposal_document()).encode("utf-8"),
    )
    response = run_reader(_event("GET /proposal", {"run_date": "2025-02-03"}), _deps())
    assert response["statusCode"] == 200
    assert _body(response)["proposal_id"] == "2025-02-03-run-1"


def test_missing_partition_returns_404(environment: None) -> None:
    response = run_reader(_event("GET /proposal", {"run_date": "2025-02-04"}), _deps())
    assert response["statusCode"] == 404
    assert "proposal" in _body(response)["message"]


def test_get_metrics_returns_the_metrics_document(environment: None) -> None:
    response = run_reader(_event("GET /metrics"), _deps())
    assert response["statusCode"] == 200
    assert _body(response) == {
        "proposal_id": "2025-02-03-run-1",
        "run_date": "2025-02-03",
        "metrics": {},
    }


def test_get_monitor_falls_back_to_proposal_weights(environment: None) -> None:
    response = run_reader(_event("GET /monitor"), _deps())
    assert response["statusCode"] == 200
    body = _body(response)
    assert body["weights"] == {"SPY": 0.5, "QQQ": 0.5}
    assert body["drift_l1"] == 0.2
    assert body["proposal_id"] == "2025-02-03-run-1"
    assert body["reconciled_at"] is None


def test_get_monitor_uses_reconciled_state(environment: None) -> None:
    boto3.client("dynamodb", region_name="us-east-1").put_item(
        TableName=TABLE,
        Item={
            "pk": {"S": "STATE"},
            "sk": {"S": "CURRENT"},
            "weights": {"M": {"SPY": {"N": "0.7"}, "QQQ": {"N": "0.3"}}},
            "reconciled_at": {"S": datetime(2025, 2, 3, 22, 0, tzinfo=UTC).isoformat()},
        },
    )
    response = run_reader(_event("GET /monitor"), _deps())
    body = _body(response)
    assert response["statusCode"] == 200
    assert body["weights"] == {"SPY": 0.7, "QQQ": 0.3}
    assert body["reconciled_at"] is not None


def test_get_backtest_returns_the_report(environment: None) -> None:
    boto3.client("s3", region_name="us-east-1").put_object(
        Bucket=BUCKET,
        Key="backtest_latest.json",
        Body=_BACKTEST_FIXTURE.read_text(encoding="utf-8").encode("utf-8"),
    )
    response = run_reader(_event("GET /backtest"), _deps())
    assert response["statusCode"] == 200
    body = _body(response)
    assert body["metadata"]["run_id"] == "run-1"
    assert body["selected"]["window_days"] == 126
    assert body["out_of_sample"]["optimizer"]["sharpe_ratio"] == 0.8


def test_get_backtest_without_artifact_returns_404(environment: None) -> None:
    response = run_reader(_event("GET /backtest"), _deps())
    assert response["statusCode"] == 404
    assert "backtest" in _body(response)["message"]


def test_unknown_route_returns_404(environment: None) -> None:
    response = run_reader(_event("POST /proposal"), _deps())
    assert response["statusCode"] == 404


def test_invalid_run_date_returns_400(environment: None) -> None:
    response = run_reader(_event("GET /proposal", {"run_date": "03-02-2025"}), _deps())
    assert response["statusCode"] == 400
    assert "ISO date" in _body(response)["message"]


def test_empty_run_date_parameter_is_ignored(environment: None) -> None:
    response = run_reader(_event("GET /proposal", {"run_date": "  "}), _deps())
    assert response["statusCode"] == 200


class _FakePriceFeed:
    """Records the requested symbols and returns deterministic prices."""

    def __init__(self, fail: bool = False) -> None:
        self.requested: list[list[str]] = []
        self.history_requested: list[tuple[list[str], int]] = []
        self._fail = fail

    def fetch(self, symbols: list[str]) -> Any:
        if self._fail:
            raise BrokerError("alpaca latest trade request failed")
        self.requested.append(list(symbols))
        return PriceQuote(
            prices={symbol: 100.0 + index for index, symbol in enumerate(symbols)},
            as_of="2025-02-03T22:00:00+00:00",
            feed="iex",
        )

    def fetch_history(self, symbols: list[str], days: int) -> Any:
        if self._fail:
            raise BrokerError("alpaca bars request failed")
        self.history_requested.append((list(symbols), days))
        return HistoricalPrices(
            closes={symbol: [PricePoint(date="2025-01-31", close=101.0)] for symbol in symbols},
            feed="iex",
        )


def _deps_with_prices(feed: _FakePriceFeed) -> ReaderDependencies:
    return ReaderDependencies(service=_deps().service, prices=feed)


def test_get_prices_defaults_to_the_proposal_symbols(environment: None) -> None:
    feed = _FakePriceFeed()
    response = run_reader(_event("GET /prices"), _deps_with_prices(feed))
    assert response["statusCode"] == 200
    body = _body(response)
    assert body["prices"] == {"QQQ": 100.0, "SPY": 101.0}
    assert body["feed"] == "iex"
    assert feed.requested == [["QQQ", "SPY"]]


def test_get_prices_with_explicit_symbols(environment: None) -> None:
    feed = _FakePriceFeed()
    response = run_reader(_event("GET /prices", {"symbols": "spy, agg"}), _deps_with_prices(feed))
    assert response["statusCode"] == 200
    assert _body(response)["prices"] == {"SPY": 100.0, "AGG": 101.0}
    assert feed.requested == [["SPY", "AGG"]]


def test_get_prices_rejects_invalid_symbols(environment: None) -> None:
    feed = _FakePriceFeed()
    response = run_reader(_event("GET /prices", {"symbols": "SPY;DROP"}), _deps_with_prices(feed))
    assert response["statusCode"] == 400
    assert "invalid symbol" in _body(response)["message"]
    assert feed.requested == []


def test_get_prices_maps_broker_failure_to_502(environment: None) -> None:
    response = run_reader(_event("GET /prices"), _deps_with_prices(_FakePriceFeed(fail=True)))
    assert response["statusCode"] == 502
    assert _body(response)["message"] == "price feed unavailable"


def test_get_prices_history_returns_closes(environment: None) -> None:
    feed = _FakePriceFeed()
    response = run_reader(_event("GET /prices", {"history": "252"}), _deps_with_prices(feed))
    assert response["statusCode"] == 200
    body = _body(response)
    assert body["feed"] == "iex"
    assert body["closes"]["SPY"] == [{"date": "2025-01-31", "close": 101.0}]
    assert feed.history_requested == [(["QQQ", "SPY"], 252)]


def test_get_prices_history_rejects_out_of_range(environment: None) -> None:
    response = run_reader(
        _event("GET /prices", {"history": "5000"}), _deps_with_prices(_FakePriceFeed())
    )
    assert response["statusCode"] == 400
    assert "between 5 and 400" in _body(response)["message"]


def test_get_prices_history_rejects_non_numeric(environment: None) -> None:
    response = run_reader(
        _event("GET /prices", {"history": "mucho"}), _deps_with_prices(_FakePriceFeed())
    )
    assert response["statusCode"] == 400
    assert "integer" in _body(response)["message"]
