from __future__ import annotations

import math
from datetime import UTC, datetime
from typing import Any, Protocol

from alpaca.common.exceptions import APIError
from alpaca.data.enums import DataFeed
from alpaca.data.historical import StockHistoricalDataClient
from alpaca.data.requests import StockLatestTradeRequest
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
