// Demo SPA - sala de BI sobre la arquitectura: veredicto del modelo, valor
// del portafolio demo con precios reales, historico 252 dias (cierres
// ajustados de Alpaca), guia de rebalanceo por simbolo y mapa riesgo/retorno.
// Los holdings son simulados (cantidades fijas); precios y pesos vienen de la
// Reader API, y el historico de cierres ajustados de GET /prices?history=N.

// Holdings del demo = las posiciones reales sembradas en la cuenta paper
// (tools/seed_paper_portfolio.ps1, ordenes seed-<symbol>-v1, ~$93.9k sin
// margen); la web y el broker describen el mismo portafolio.
const DEMO_HOLDINGS = {
  AGG: 98, EEM: 163, EFA: 94, GLD: 28, IWM: 34,
  LQD: 91, QQQ: 14, SPY: 13, TLT: 116, VNQ: 98,
};

const REBALANCE_L1_THRESHOLD = 0.1;
// Deltas por debajo de esto son "sin cambio material": color neutro.
const DELTA_EPSILON = 0.002;
// Polvo del executor: ordenes por debajo de este USD no se envian (AGENTS 6.10).
const DUST_NOTIONAL = 1.0;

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

function _layout(height) {
  return {
    height,
    margin: { t: 10, b: 30, l: 50, r: 10 },
    paper_bgcolor: "rgba(0,0,0,0)",
    plot_bgcolor: "rgba(0,0,0,0)",
    gridcolor: "#23304a",
    zerolinecolor: "#2a3852",
    font: { color: "#e9eef7", family: "JetBrains Mono, monospace", size: 11 },
  };
}

function _config() {
  return { responsive: true, displayModeBar: false };
}

// --- Countdown con Temporal (guias modern-web-guidance) ---------------------------
// El proximo pipeline corre 16:30 America/New_York de dias habiles; el
// diferencial se calcula con Temporal.ZonedDateTime.until (nunca aritmetica de
// Date) y se formatea con Intl.DurationFormat. Safari todavia no trae
// Temporal: se carga temporal-polyfill bajo deteccion de capacidades.
async function ensureTemporal() {
  if (typeof Temporal === "undefined") {
    const module = await import("https://esm.sh/temporal-polyfill");
    globalThis.Temporal = module.Temporal;
  }
}

function isWeekday(plainDate) {
  return plainDate.dayOfWeek <= 5;
}

async function nextDailyRunInstant() {
  await ensureTemporal();
  const tz = "America/New_York";
  const now = Temporal.Now.zonedDateTimeISO(tz);
  let candidate = now.toPlainDate();
  const afterClose = now.hour > 16 || (now.hour === 16 && now.minute >= 30);
  if (afterClose || !isWeekday(candidate)) {
    do {
      candidate = candidate.add({ days: 1 });
    } while (!isWeekday(candidate));
  }
  return candidate.toZonedDateTime({ timeZone: tz, plainTime: "16:30" });
}

async function startDailyCountdown() {
  const target = document.getElementById("next-run-line");
  try {
    const next = await nextDailyRunInstant();
    const tick = () => {
      const now = Temporal.Now.zonedDateTimeISO("America/New_York");
      const remaining = now.until(next, { largestUnit: "hour", smallestUnit: "second" });
      if (remaining.sign <= 0) {
        target.textContent = "Próximo pipeline: corriendo ahora…";
        return;
      }
      target.textContent = `Próximo pipeline (16:30 ET): en ${remaining.toLocaleString("es-CO", { style: "narrow" })}`;
    };
    tick();
    setInterval(tick, 1000);
  } catch (error) {
    target.textContent = "Próximo pipeline: 16:30 ET (dias habiles)";
    console.log("countdown error", error.message);
  }
}

// --- Veredicto -------------------------------------------------------------------

// Pill y medidor: feedback no verbal del veredicto y de la distancia al
// umbral. El medidor escala 0-50% de drift con marca en 0.10.
function renderVerdictState(proposal, demoDrift) {
  const pill = document.getElementById("verdict-pill");
  const fill = document.getElementById("meter-fill");
  const meter = document.getElementById("meter");
  pill.innerHTML = "";
  if (!proposal || proposal.notFound || demoDrift === null || demoDrift === undefined) {
    pill.textContent = proposal && proposal.notFound ? "SIN PROPUESTA" : "SIN DRIFT";
    pill.className = "verdict-pill unknown";
    fill.style.inlineSize = "0%";
    meter.setAttribute("aria-label", "sin drift calculable");
    return;
  }
  const rebalance = demoDrift > REBALANCE_L1_THRESHOLD;
  pill.textContent = rebalance ? "REBALANCEAR" : "MANTENER";
  pill.className = "verdict-pill " + (rebalance ? "pending" : "ok");
  meter.setAttribute(
    "aria-label",
    `drift ${Math.round(demoDrift * 100)} por ciento, umbral 10 por ciento, ` +
      (rebalance ? "rebalancear" : "mantener")
  );
  const scale = Math.min(demoDrift / 0.5, 1);
  fill.style.inlineSize = (scale * 100).toFixed(1) + "%";
}

// La mejora esperada del modelo: metricas de w* frente a la asignacion actual
// (proxy 1/N cuando el estado real aun no existe) y frente a SPY.
function renderVerdict(proposal, demoDrift) {
  renderVerdictState(proposal, demoDrift);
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

// --- Portafolio en vivo ------------------------------------------------------------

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
        marker: { color: "#5b9dff" },
      },
      {
        type: "bar",
        name: "Objetivo del optimizador",
        x: symbols,
        y: symbols.map((symbol) => weightsTarget[symbol] ?? 0),
        marker: { color: "#7d8ba3" },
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

// --- Historico 252 dias ---------------------------------------------------------------

// Valor diario del portafolio demo y del portafolio objetivo (mismo capital
// inicial distribuido segun w*), usando cierres ajustados comunes.
function buildHistorySeries(history, targetWeights) {
  const symbols = Object.keys(history.closes);
  const byDate = {};
  for (const symbol of symbols) {
    for (const point of history.closes[symbol]) {
      byDate[point.date] = byDate[point.date] ?? {};
      byDate[point.date][symbol] = point.close;
    }
  }
  const dates = Object.keys(byDate).sort();
  const complete = dates.filter((d) => symbols.every((s) => byDate[d][s] !== undefined));
  if (complete.length < 2) {
    return null;
  }
  const first = complete[0];
  let initialDemo = 0.0;
  for (const symbol of symbols) {
    initialDemo += DEMO_HOLDINGS[symbol] * byDate[first][symbol];
  }
  const demoSeries = [];
  const targetSeries = [];
  for (const date of complete) {
    let demoHere = 0.0;
    for (const symbol of symbols) {
      demoHere += DEMO_HOLDINGS[symbol] * byDate[date][symbol];
    }
    demoSeries.push({ date, value: demoHere });
    let targetHere = 0.0;
    for (const symbol of symbols) {
      const weight = targetWeights[symbol] ?? 0.0;
      targetHere += weight * (byDate[date][symbol] / byDate[first][symbol]);
    }
    targetSeries.push({ date, value: initialDemo * targetHere });
  }
  return { dates: complete, demoSeries, targetSeries, initialDemo };
}

function renderHistory(history, targetWeights) {
  const series = buildHistorySeries(history, targetWeights);
  const section = document.getElementById("history");
  if (!series || series.dates.length < 2) {
    section.hidden = true;
    return;
  }
  section.hidden = false;
  const startDate = series.dates[0];
  const endDate = series.dates[series.dates.length - 1];
  const demoNow = series.demoSeries[series.demoSeries.length - 1].value;
  const targetNow = series.targetSeries[series.targetSeries.length - 1].value;
  const demoReturn = (demoNow / series.initialDemo - 1) * 100;
  const targetReturn = (targetNow / series.initialDemo - 1) * 100;
  Plotly.newPlot(
    "history-chart",
    [
      {
        type: "scatter",
        mode: "lines",
        name: "Tu portafolio demo",
        x: series.dates,
        y: series.demoSeries.map((point) => Math.round(point.value)),
        line: { color: "#5b9dff", width: 2 },
        fill: "tozeroy",
        fillcolor: "rgba(91,157,255,0.10)",
        hovertemplate: "%{x}: $%{y:,.0f}<extra></extra>",
      },
      {
        type: "scatter",
        mode: "lines",
        name: `Portafolio en w* desde ${startDate}`,
        x: series.dates,
        y: series.targetSeries.map((point) => Math.round(point.value)),
        line: { color: "#7d8ba3", width: 2, dash: "dot" },
        hovertemplate: "%{x}: $%{y:,.0f}<extra></extra>",
      },
    ],
    {
      ..._layout(340),
      xaxis: { title: { text: `cierres ajustados ${startDate} → ${endDate}`, font: { color: "#7d8ba3", size: 11 } } },
      yaxis: { title: { text: "USD", font: { color: "#7d8ba3", size: 11 } }, tickformat: "$,.0f" },
    },
    _config()
  );
  summarize(document.getElementById("history-summary"), [
    ["Valor inicial", formatUsd(series.initialDemo)],
    ["Valor final demo", formatUsd(demoNow)],
    ["Retorno demo", formatPercent(demoReturn / 100, 1)],
    ["Retorno en w*", formatPercent(targetReturn / 100, 1)],
    ["Ventana", `${series.dates.length} días`],
  ]);
}

// --- Guia de rebalanceo -----------------------------------------------------------------

function renderRebalanceGuide(prices, targetWeights) {
  const container = document.getElementById("guide-table");
  const symbols = Object.keys(targetWeights);
  const total = symbols.reduce((sum, symbol) => sum + (DEMO_HOLDINGS[symbol] ?? 0) * (prices.prices[symbol] ?? 0), 0);
  const table = document.createElement("table");
  const headerRow = document.createElement("tr");
  for (const label of ["Símbolo", "Peso actual", "Peso objetivo", "Δ", "Valor actual", "Valor objetivo", "Acción"]) {
    const th = document.createElement("th");
    th.textContent = label;
    headerRow.appendChild(th);
  }
  table.appendChild(headerRow);
  const actions = [];
  for (const symbol of symbols) {
    const value = (DEMO_HOLDINGS[symbol] ?? 0) * (prices.prices[symbol] ?? 0);
    const weightNow = total > 0 ? value / total : 0;
    const weightTarget = targetWeights[symbol] ?? 0;
    const deltaValue = weightTarget * total - value;
    const tr = document.createElement("tr");
    const actionCell = document.createElement("td");
    if (Math.abs(deltaValue) <= DUST_NOTIONAL) {
      actionCell.textContent = "—";
    } else if (deltaValue > 0) {
      actionCell.textContent = `COMPRAR ${formatUsd(deltaValue)}`;
      actionCell.classList.add("action-buy");
      actions.push({ symbol, side: "buy", amount: deltaValue });
    } else {
      actionCell.textContent = `VENDER ${formatUsd(-deltaValue)}`;
      actionCell.classList.add("action-sell");
      actions.push({ symbol, side: "sell", amount: -deltaValue });
    }
    for (const cellValue of [
      symbol,
      formatPercent(weightNow),
      formatPercent(weightTarget),
      formatPercent(weightTarget - weightNow, 2),
      formatUsd(value),
      formatUsd(weightTarget * total),
    ]) {
      const td = document.createElement("td");
      td.textContent = cellValue;
      tr.appendChild(td);
    }
    tr.appendChild(actionCell);
    table.appendChild(tr);
  }
  container.innerHTML = "";
  container.appendChild(table);

  const orderLine = document.createElement("p");
  orderLine.className = "footnote";
  const sells = actions.filter((action) => action.side === "sell");
  const buys = actions.filter((action) => action.side === "buy");
  orderLine.textContent =
    `Orden de ejecución del executor: ${sells.length} ventas primero ` +
    `(${formatUsd(sells.reduce((sum, action) => sum + action.amount, 0))}), ` +
    `luego ${buys.length} compras ` +
    `(${formatUsd(buys.reduce((sum, action) => sum + action.amount, 0))}).`;
  container.appendChild(orderLine);
}

// --- Pesos, metricas, mapa riesgo/retorno ---------------------------------------------------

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
        marker: { color: "#5b9dff" },
      },
      {
        type: "bar",
        name: "Actual",
        x: symbols,
        y: symbols.map((symbol) => actualWeights[symbol] ?? 0),
        marker: { color: "#7d8ba3" },
      },
    ],
    { ..._layout(300), barmode: "group" },
    _config()
  );
}

function renderRiskReturn(metrics) {
  const names = Object.keys(metrics);
  if (names.length === 0) {
    document.getElementById("riskreturn").hidden = true;
    return;
  }
  const traces = names.map((name) => ({
    type: "scatter",
    mode: "markers+text",
    name,
    x: [metrics[name].annualized_volatility],
    y: [metrics[name].annualized_return],
    text: [name],
    textposition: "top center",
    textfont: { color: "#e9eef7", size: 11 },
    marker: {
      size: name === "optimizer" ? 18 : 11,
      color: name === "optimizer" ? "#5b9dff" : "#7d8ba3",
    },
  }));
  Plotly.newPlot(
    "riskreturn-chart",
    traces,
    {
      ..._layout(340),
      showlegend: false,
      xaxis: { title: { text: "Volatilidad anualizada", font: { color: "#7d8ba3", size: 11 } }, tickformat: ".1%" },
      yaxis: { title: { text: "Retorno anualizado", font: { color: "#7d8ba3", size: 11 } }, tickformat: ".1%" },
    },
    _config()
  );
}

function renderMetrics(metrics) {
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
    cell.textContent = name;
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

function renderProposal(proposal) {
  document.getElementById("proposal").hidden = false;
  summarize(document.getElementById("proposal-summary"), [
    ["Propuesta", proposal.proposal_id],
    ["Estado", proposal.status],
    ["Ventana", `${proposal.window_days} días`],
    ["Precios", proposal.prices_ref],
    ["Creada", formatDateTime(proposal.created_at)],
  ]);
  renderWeights(proposal.weights, proposal.actual_weights);
  renderMetrics(proposal.metrics);
}

// --- Operacion -----------------------------------------------------------------------------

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
  const fallbackDrift = proposal && !proposal.notFound ? proposal.drift_l1 : null;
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

// --- Orquestacion ----------------------------------------------------------------------------

async function main() {
  // allSettled: un endpoint caido (o sin datos) no apaga el resto de la pagina.
  const [proposal, monitor, backtest, prices, history] = await Promise.allSettled([
    apiGet("/proposal"),
    apiGet("/monitor"),
    apiGet("/backtest"),
    apiGet("/prices"),
    apiGet("/prices?history=252"),
  ]);
  // Un fallo de red/500 se normaliza como estado vacio: cada render ya sabe
  // manejar notFound y muestra su mensaje, no n/a.
  const value = (result) =>
    result.status === "fulfilled" ? result.value : { notFound: true };

  const proposalValue = value(proposal);
  const monitorValue = value(monitor);
  const backtestValue = value(backtest);
  const pricesValue = value(prices);
  const historyValue = value(history);

  renderOps(proposalValue, monitorValue, backtestValue);
  startDailyCountdown();

  let targetWeights = null;
  let proposalId = null;
  if (proposalValue.notFound) {
    showInfo(proposalValue.message || "Aún no hay propuesta; el pipeline corre a las 16:30 ET.");
  } else {
    renderProposal(proposalValue);
    renderRiskReturn(proposalValue.metrics ?? {});
    document.getElementById("riskreturn").hidden = false;
    document.getElementById("metrics-block").hidden = false;
    targetWeights = proposalValue.weights;
    proposalId = proposalValue.proposal_id;
  }

  // Objetivo fallback 1/N mientras el optimizador no tenga corrida.
  const fallbackTarget = Object.fromEntries(
    Object.keys(DEMO_HOLDINGS).map((symbol) => [symbol, 0.1])
  );
  const effectiveTarget = targetWeights ?? fallbackTarget;

  if (pricesValue.notFound) {
    showError("Los precios en vivo no están disponibles en este momento.");
    renderVerdict(proposalValue, null);
  } else {
    const demo = computeDemoPortfolio(pricesValue, effectiveTarget);
    renderVerdict(proposalValue, demo.driftL1);
    renderPortfolio(pricesValue, demo, effectiveTarget, proposalId);
    renderRebalanceGuide(pricesValue, effectiveTarget);
    document.getElementById("rebalance-guide").hidden = false;
  }

  if (!historyValue.notFound && targetWeights) {
    renderHistory(historyValue, targetWeights);
  }
}

// Portafolio demo: valor, pesos y drift contra el objetivo.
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

main();
