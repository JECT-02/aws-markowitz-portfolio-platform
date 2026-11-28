from __future__ import annotations

import math
from datetime import UTC, datetime, timedelta
from typing import Any, Protocol

from alpaca.common.exceptions import APIError
from alpaca.data.enums import Adjustment, DataFeed
from alpaca.data.historical import StockHistoricalDataClient
from alpaca.data.requests import StockBarsRequest, StockLatestTradeRequest
from alpaca.data.timeframe import TimeFrame, TimeFrameUnit
from pydantic import BaseModel, Field

from common.errors import BrokerError

# Data-only access: no trading client, no orders. The free plan serves the
# latest trades from the IEX feed with ~15 minutes of delay; the feed name is
# always echoed to the caller so delayed data is never mistaken for the
# consolidated tape (AGENTS.md 7.4).
DEFAULT_FEED = DataFeed.IEX


class PriceQuote(BaseModel):
    """Latest traded price per symbol, with the feed used and its timestamp."""

    model_config = {"frozen": True}

    prices: dict[str, float] = Field(min_length=1)
    as_of: str
    feed: str


class PricePoint(BaseModel):
    """One adjusted daily close."""

    model_config = {"frozen": True}

    date: str
    close: float


class HistoricalPrices(BaseModel):
    """Adjusted daily closes per symbol over the requested window."""

    model_config = {"frozen": True}

    closes: dict[str, list[PricePoint]] = Field(min_length=1)
    feed: str


class LatestTradesClient(Protocol):
    def get_stock_latest_trade(self, request: Any) -> Any: ...


class AlpacaPriceFeed:
    """Fetches one latest trade per symbol in a single Alpaca data request."""

    def __init__(
        self,
        api_key: str,
        secret_key: str,
        client: LatestTradesClient | None = None,
        feed: DataFeed = DEFAULT_FEED,
    ) -> None:
        self._data: Any = (
            client
            if client is not None
            else StockHistoricalDataClient(api_key=api_key, secret_key=secret_key)
        )
        self._feed = feed

    def fetch(self, symbols: list[str]) -> PriceQuote:
        """Return the latest price for every requested symbol.

        Preconditions: ``symbols`` is a non-empty, validated list.
        Postconditions: every symbol has a finite price > 0; a missing symbol
        or provider error raises BrokerError (no silent gaps).
        """
        request = StockLatestTradeRequest(symbol_or_symbols=symbols, feed=self._feed)
        try:
            trades = self._data.get_stock_latest_trade(request)
        except APIError as exc:
            raise BrokerError("alpaca latest trade request failed") from exc
        prices: dict[str, float] = {}
        for symbol in symbols:
            trade = trades.get(symbol) if isinstance(trades, dict) else None
            if trade is None:
                raise BrokerError(f"alpaca returned no latest trade for {symbol}")
            price = float(trade.price)
            if not math.isfinite(price) or price <= 0.0:
                raise BrokerError(f"alpaca returned an unusable price for {symbol}: {price}")
            prices[symbol] = price
        return PriceQuote(
            prices=prices,
            as_of=datetime.now(UTC).isoformat(),
            feed=self._feed.value,
        )

    def fetch_history(self, symbols: list[str], days: int) -> HistoricalPrices:
        """Return adjusted daily closes for every symbol over ``days`` days.

        Preconditions: ``symbols`` non-empty and validated; ``days`` within
        5..400 (the Lambda timeout bounds the payload).
        Postconditions: every symbol carries at least one close; a provider
        failure raises BrokerError (never a silent gap).
        """
        if not 5 <= days <= 400:
            raise BrokerError("history window must be between 5 and 400 days")
        # Calendar-day padding so 252 trading days fit inside the range.
        calendar_days = int(days * 7 / 5) + 10
        end = datetime.now(UTC) + timedelta(days=1)
        start = datetime.now(UTC) - timedelta(days=calendar_days)
        request = StockBarsRequest(
            symbol_or_symbols=symbols,
            timeframe=TimeFrame(amount=1, unit=TimeFrameUnit.Day),
            adjustment=Adjustment.ALL,
            start=start,
            end=end,
            feed=self._feed,
        )
        try:
            bars = self._data.get_stock_bars(request)
        except APIError as exc:
            raise BrokerError("alpaca bars request failed") from exc
        data = getattr(bars, "data", {}) if not isinstance(bars, dict) else bars
        closes: dict[str, list[PricePoint]] = {}
        for symbol in symbols:
            series = list(data.get(symbol, [])) if isinstance(data, dict) else []
            if not series:
                raise BrokerError(f"alpaca returned no bars for {symbol}")
            points = [
                PricePoint(date=bar.timestamp.date().isoformat(), close=float(bar.close))
                for bar in series
            ]
            valid = [point for point in points if point.close > 0.0 and math.isfinite(point.close)]
            if not valid:
                raise BrokerError(f"alpaca returned unusable closes for {symbol}")
            closes[symbol] = valid
        return HistoricalPrices(closes=closes, feed=self._feed.value)
