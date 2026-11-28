// Demo SPA — el veredicto del modelo manda: mejora esperada al adoptar w*
// (deltas vs asignación actual y vs SPY), señalización cromática del drift,
// y el portafolio demo valorado con precios reales de Alpaca. Los holdings
// son simulados (cantidades fijas); precios y pesos vienen de la Reader API.

const DEMO_HOLDINGS = {
  AGG: 98, EEM: 163, EFA: 94, GLD: 28, IWM: 34,
  LQD: 91, QQQ: 14, SPY: 13, TLT: 116, VNQ: 98,
};

const REBALANCE_L1_THRESHOLD = 0.1;
// Deltas por debajo de esto son "sin cambio material": color neutro.
const DELTA_EPSILON = 0.002;

function showError(text) {
  const message = document.getElementById("message");
  message.textContent = text;
  message.classList.add("error");
  message.hidden = false;
}

function showInfo(text) {
  const message = document.getElementById("message");
  message.textContent = text;
  message.classList.remove("error");
  message.hidden = false;
}

function formatPercent(value, digits = 1) {
  if (value === null || value === undefined) {
    return "n/a";
  }
  const pct = (value * 100).toFixed(digits);
  return `${value > 0 ? "+" : ""}${pct}%`;
}

function formatNumber(value, digits = 4) {
  if (value === null || value === undefined) {
    return "n/a";
  }
  return Number(value).toFixed(digits);
}

function formatUsd(value) {
  return `$${Number(value).toLocaleString("es-CO", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  })}`;
}

function formatDateTime(value) {
  if (!value) {
    return "n/a";
  }
  return new Date(value).toLocaleString("es-CO");
}

async function apiGet(path) {
  const response = await fetch(`${window.SPA_CONFIG.apiEndpoint}${path}`);
  if (response.status === 404) {
    const body = await response.json();
    return { notFound: true, message: body.message };
  }
  if (!response.ok) {
    throw new Error(`request to ${path} failed with status ${response.status}`);
  }
  return response.json();
}

function summarize(element, fields) {
  element.innerHTML = "";
  for (const [label, value] of fields) {
    const cell = document.createElement("div");
    const strong = document.createElement("strong");
    strong.textContent = label;
    cell.appendChild(strong);
    cell.appendChild(document.createTextNode(value));
    element.appendChild(cell);
  }
}

function setDelta(id, delta, betterWhenHigher) {
  const node = document.getElementById(id);
  node.innerHTML = "";
  node.classList.remove("up", "down", "flat");
  if (delta === null || delta === undefined || !Number.isFinite(delta)) {
    node.textContent = "n/a";
    return;
  }
  const material = Math.abs(delta) > DELTA_EPSILON;
  const improves = betterWhenHigher ? delta > 0 : delta < 0;
  if (!material) {
    node.textContent = "≈ 0";
    node.classList.add("flat");
  } else {
    node.textContent = formatPercent(delta, 2);
    node.classList.add(improves ? "up" : "down");
  }
}

// --- Veredicto -----------------------------------------------------------------

// El "portafolio actual" del demo son los holdings simulados valorados con
// precios reales; el drift que se juzga es el de ese portafolio contra w*.
// El drift de la cuenta paper REAL (cuenta vacía → 100%) se muestra en
// "Operación" como contexto de la arquitectura, nunca como veredicto.
function computeDemoPortfolio(prices, targetWeights) {
  const { rows, total } = renderPortfolioHoldings(DEMO_HOLDINGS, prices.prices);
  const weightsActual = {};
  for (const row of rows) {
    if (row.value !== null && total > 0) {
      weightsActual[row.symbol] = row.value / total;
    }
  }
  const driftL1 = Object.keys(targetWeights).reduce(
    (sum, symbol) =>
      sum + Math.abs((targetWeights[symbol] ?? 0) - (weightsActual[symbol] ?? 0)),
    0
  );
  return { rows, total, weightsActual, driftL1 };
}

// La mejora esperada del modelo: métricas de w* frente a la asignación actual
// (proxy 1/N cuando el estado real aún no existe) y frente a SPY.
function renderVerdict(proposal, demoDrift) {
  const line = document.getElementById("verdict-line");
  line.innerHTML = "";
  line.classList.remove("alert");
  if (!proposal || proposal.notFound) {
    line.textContent = "Sin propuesta todavía: el pipeline corre a las 16:30 ET de días de mercado.";
    return;
  }
  const metrics = proposal.metrics ?? {};
  const optimizer = metrics.optimizer;
  if (!optimizer) {
    line.textContent = "La propuesta no incluye métricas comparables todavía.";
    return;
  }
  const current = metrics.equal_weight;
  const spy = metrics.spy;
  if (current) {
    setDelta("delta-sharpe", optimizer.sharpe_ratio - current.sharpe_ratio, true);
    setDelta("delta-return", optimizer.annualized_return - current.annualized_return, true);
    setDelta("delta-vol", optimizer.annualized_volatility - current.annualized_volatility, false);
  } else {
    setDelta("delta-sharpe", null);
    setDelta("delta-return", null);
    setDelta("delta-vol", null);
  }
  if (spy) {
    setDelta("delta-spy", optimizer.sharpe_ratio - spy.sharpe_ratio, true);
  } else {
    setDelta("delta-spy", null);
  }

  const meta = proposal.metadata ?? {};
  if (demoDrift !== null && demoDrift > REBALANCE_L1_THRESHOLD) {
    line.classList.add("alert");
    line.textContent =
      `El modelo dice: REBALANCEAR tu portafolio demo · drift ${formatPercent(demoDrift, 1)} ` +
      `> 0.10 · objetivo ${meta.run_date ?? "n/a"}`;
  } else if (demoDrift !== null) {
    line.textContent =
      `El modelo dice: mantener · drift ${formatPercent(demoDrift, 1)} ≤ 0.10 · ` +
      `objetivo ${meta.run_date ?? "n/a"}`;
  } else {
    line.textContent = `Sin drift calculable · objetivo ${meta.run_date ?? "n/a"}`;
  }
}

// --- Portafolio en vivo -----------------------------------------------------------

function renderPortfolioHoldings(holdings, priceMap) {
  const container = document.getElementById("holdings");
  const symbols = Object.keys(holdings);
  const rows = symbols.map((symbol) => {
    const price = priceMap[symbol];
    const value = price !== undefined ? holdings[symbol] * price : null;
    return { symbol, quantity: holdings[symbol], price, value };
  });
  const total = rows.reduce((sum, row) => sum + (row.value ?? 0), 0);
  const table = document.createElement("table");
  const headerRow = document.createElement("tr");
  for (const label of ["Símbolo", "Cantidad", "Precio", "Valor", "Peso"]) {
    const th = document.createElement("th");
    th.textContent = label;
    headerRow.appendChild(th);
  }
  table.appendChild(headerRow);
  for (const row of rows) {
    const tr = document.createElement("tr");
    const weight = row.value !== null && total > 0 ? row.value / total : null;
    for (const value of [
      row.symbol,
      String(row.quantity),
      row.price === undefined ? "n/a" : formatUsd(row.price),
      row.value === null ? "n/a" : formatUsd(row.value),
      weight === null ? "n/a" : formatPercent(weight),
    ]) {
      const td = document.createElement("td");
      td.textContent = value;
      tr.appendChild(td);
    }
    table.appendChild(tr);
  }
  container.innerHTML = "";
  container.appendChild(table);
  return { rows, total };
}

function _layout(height) {
  return {
    height,
    margin: { t: 10, b: 30, l: 40, r: 10 },
    paper_bgcolor: "rgba(0,0,0,0)",
    plot_bgcolor: "rgba(0,0,0,0)",
    font: { color: "#e8edf4" },
  };
}

function _config() {
  return { responsive: true, displayModeBar: false };
}

function renderPortfolioChart(weightsActual, weightsTarget) {
  const symbols = Object.keys(weightsTarget);
  Plotly.newPlot(
    "portfolio-chart",
    [
      {
        type: "bar",
        name: "Actual (holdings × precios)",
        x: symbols,
        y: symbols.map((symbol) => weightsActual[symbol] ?? 0),
        marker: { color: "#4c8dff" },
      },
      {
        type: "bar",
        name: "Objetivo del optimizador",
        x: symbols,
        y: symbols.map((symbol) => weightsTarget[symbol] ?? 0),
        marker: { color: "#93a1b4" },
      },
    ],
    { ..._layout(300), barmode: "group" },
    _config()
  );
}

function renderPortfolio(prices, demo, targetWeights, proposalId) {
  document.getElementById("portfolio").hidden = false;
  const verdictText =
    demo.driftL1 > REBALANCE_L1_THRESHOLD
      ? "revisar: tu portafolio demo se alejó del objetivo (> 0.10)"
      : "no requerido (≤ 0.10)";
  summarize(document.getElementById("portfolio-summary"), [
    ["Valor", formatUsd(demo.total)],
    ["Drift vs w*", formatPercent(demo.driftL1, 1)],
    ["Rebalanceo", verdictText],
    ["Objetivo de", proposalId ?? "fallback 1/N"],
    ["Precios", `${prices.feed} · ${formatDateTime(prices.as_of)}`],
  ]);
  renderPortfolioChart(demo.weightsActual, targetWeights);
}

// --- Propuesta y métricas ------------------------------------------------------------

function renderWeights(weights, actualWeights) {
  const symbols = Object.keys(weights);
  Plotly.newPlot(
    "weights-chart",
    [
      {
        type: "bar",
        name: "Propuesto (w*)",
        x: symbols,
        y: symbols.map((symbol) => weights[symbol]),
        marker: { color: "#4c8dff" },
      },
      {
        type: "bar",
        name: "Actual",
        x: symbols,
        y: symbols.map((symbol) => actualWeights[symbol] ?? 0),
        marker: { color: "#93a1b4" },
      },
    ],
    { ..._layout(300), barmode: "group" },
    _config()
  );
}

function renderMetrics(metrics, currentProxy) {
  const container = document.getElementById("metrics");
  const columns = [
    ["annualized_return", "Retorno an."],
    ["annualized_volatility", "Volatilidad an."],
    ["sharpe_ratio", "Sharpe"],
    ["sortino_ratio", "Sortino"],
    ["max_drawdown", "Drawdown máx."],
    ["calmar_ratio", "Calmar"],
    ["herfindahl_index", "Herfindahl"],
  ];
  const names = Object.keys(metrics);
  if (names.length === 0) {
    container.innerHTML = "<p>No hay métricas todavía.</p>";
    return;
  }
  const table = document.createElement("table");
  const headerRow = document.createElement("tr");
  const nameHeader = document.createElement("th");
  nameHeader.textContent = "Asignación";
  headerRow.appendChild(nameHeader);
  for (const [, label] of columns) {
    const th = document.createElement("th");
    th.textContent = label;
    headerRow.appendChild(th);
  }
  table.appendChild(headerRow);
  for (const name of names) {
    const row = document.createElement("tr");
    if (name === "optimizer") {
      row.classList.add("row-optimizer");
    }
    const cell = document.createElement("td");
    cell.textContent = name === currentProxy ? `${name} (actual)` : name;
    row.appendChild(cell);
    for (const [field] of columns) {
      const td = document.createElement("td");
      td.textContent = formatNumber(metrics[name][field]);
      row.appendChild(td);
    }
    table.appendChild(row);
  }
  container.innerHTML = "";
  container.appendChild(table);
}

// --- Operación (lazos en una línea) ------------------------------------------------------

function renderOps(proposal, monitor, backtest) {
  const list = document.getElementById("ops-stats");
  list.innerHTML = "";
  const add = (label, value) => {
    const dt = document.createElement("dt");
    const dd = document.createElement("dd");
    dt.textContent = label;
    dd.textContent = value;
    list.appendChild(dt);
    list.appendChild(dd);
  };
  const meta = proposal && !proposal.notFound ? proposal.metadata ?? {} : null;
  add("Último pipeline", meta ? (meta.run_date ?? "n/a") : "sin corridas");
  add("Ingest (Alpaca)", meta ? formatDateTime(meta.fetched_at) : "—");
  add(
    "Monitor (15 min)",
    monitor && !monitor.notFound
      ? formatDateTime(monitor.monitor_updated_at)
      : "con mercado abierto"
  );
  add(
    "Backtest semanal",
    backtest && !backtest.notFound
      ? `generado ${formatDateTime(backtest.generated_at)}`
      : "corre sábados 08:00 ET"
  );
  add(
    "Reconciliado",
    monitor && !monitor.notFound ? formatDateTime(monitor.reconciled_at) : "—"
  );
  const hasLiveMonitor = monitor && !monitor.notFound && monitor.monitor_updated_at;
  const realDrift = hasLiveMonitor ? monitor.live_drift_l1 ?? monitor.drift_l1 : null;
  const fallbackDrift =
    proposal && !proposal.notFound ? proposal.drift_l1 : null;
  if (hasLiveMonitor && realDrift !== null && realDrift !== undefined) {
    add("Drift cuenta paper real", formatPercent(realDrift, 0));
  } else if (fallbackDrift !== null && fallbackDrift !== undefined) {
    add(
      "Drift cuenta paper real",
      `sin snapshot vivo (mercado cerrado); drift de la propuesta: ${formatPercent(fallbackDrift, 0)}`
    );
  } else {
    add("Drift cuenta paper real", "—");
  }
}

// --- Orquestación ---------------------------------------------------------------------

async function main() {
  // allSettled: un endpoint caído o sin datos no apaga el resto de la página.
  const [proposal, monitor, backtest, prices] = await Promise.allSettled([
    apiGet("/proposal"),
    apiGet("/monitor"),
    apiGet("/backtest"),
    apiGet("/prices"),
  ]);
  const value = (result) =>
    result.status === "fulfilled" ? result.value : { notFound: true };

  const proposalValue = value(proposal);
  const monitorValue = value(monitor);
  const backtestValue = value(backtest);
  const pricesValue = value(prices);

  renderVerdict(proposalValue);
  renderOps(proposalValue, monitorValue, backtestValue);

  let targetWeights = null;
  let proposalId = null;
  if (proposalValue.notFound) {
    showInfo(proposalValue.message || "Aún no hay propuesta; el pipeline corre a las 16:30 ET.");
  } else {
    renderWeights(proposalValue.weights, proposalValue.actual_weights);
    renderMetrics(proposalValue.metrics ?? {}, "equal_weight");
    document.getElementById("metrics-block").hidden = false;
    document.getElementById("proposal").hidden = false;
    summarize(document.getElementById("proposal-summary"), [
      ["Propuesta", proposalValue.proposal_id],
      ["Estado", proposalValue.status],
      ["Ventana", `${proposalValue.window_days} días`],
      ["Precios", proposalValue.prices_ref],
      ["Creada", formatDateTime(proposalValue.created_at)],
    ]);
    targetWeights = proposalValue.weights;
    proposalId = proposalValue.proposal_id;
  }

  // Objetivo fallback 1/N mientras el optimizador no tenga corrida.
  const fallbackTarget = Object.fromEntries(
    Object.keys(DEMO_HOLDINGS).map((symbol) => [symbol, 0.1])
  );
  if (pricesValue.notFound) {
    showError("Los precios en vivo no están disponibles en este momento.");
    renderVerdict(proposalValue, null);
  } else {
    const demo = computeDemoPortfolio(pricesValue, targetWeights ?? fallbackTarget);
    renderVerdict(proposalValue, demo.driftL1);
    renderPortfolio(pricesValue, demo, targetWeights ?? fallbackTarget, proposalId);
  }
}

main();
