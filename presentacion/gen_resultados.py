"""Genera las imagenes de resultados del cartel (tabla + grafico historico).

Toma los datos REALES de la API del sistema (los mismos que consume la web):
- /proposal  -> pesos optimos w* y metricas de las 4 asignaciones
- /prices?history=252 -> cierres ajustados diarios de los 10 ETFs

Salida (fondo blanco, texto y marco en negro, listas para el cartel):
- images/tabla_metricas.png      : cuadro de metricas como imagen
- images/historico_portafolio.png: valor diario del portafolio sin
  optimizacion (holdings vigentes) vs con optimizacion (pesos w*),
  con el eje Y ajustado para que la diferencia se note de inmediato.
"""

import json
import urllib.request
from datetime import datetime

import matplotlib.pyplot as plt
import numpy as np

API = "https://4w11a6m879.execute-api.us-east-1.amazonaws.com"
OUT = "images"


def api_get(path):
    with urllib.request.urlopen(API + path, timeout=60) as response:
        return json.loads(response.read().decode("utf-8"))


proposal = api_get("/proposal")
history = api_get("/prices?history=252")

# ------------------------------------------------------------------ #
# 1) CUADRO DE METRICAS COMO IMAGEN                                  #
# ------------------------------------------------------------------ #
metrics = proposal["metrics"]
rows = [
    ("Igual ponderado", "equal_weight"),
    ("Minima varianza", "minimum_variance"),
    ("Optimizado", "optimizer"),
    ("SPY", "spy"),
]
cols = ["Sharpe", "Retorno an.", "Vol. an.", "Sortino", "DD max.", "Calmar"]

fig, ax = plt.subplots(figsize=(9.5, 3.2), dpi=220)
ax.axis("off")
table = ax.table(
    cellText=[
        [name]
        + [
            f"{metrics[key][field]:.4f}"
            for field in ("sharpe_ratio", "annualized_return", "annualized_volatility", "sortino_ratio", "max_drawdown", "calmar_ratio")
        ]
        for name, key in rows
    ],
    colLabels=["Asignacion", "Sharpe", "Ret. an.", "Vol. an.", "Sortino", "DD max.", "Calmar"],
    cellLoc="center",
    colWidths=[0.24, 0.127, 0.127, 0.127, 0.127, 0.127, 0.125],
    loc="center",
)
table.auto_set_font_size(False)
table.set_fontsize(11)
table.scale(1, 1.6)
for (row, col), cell in table.get_celld().items():
    cell.set_edgecolor("black")
    cell.set_linewidth(0.8)
    cell.set_facecolor("white")
    if row == 0:
        cell.set_text_props(weight="bold")
        cell.set_height(cell.get_height() * 1.15)
    if col == 0:
        cell.set_text_props(ha="left", weight="bold" if row == 0 else "normal")
        cell.PAD = 0.03
# Destacar la fila del optimizado con borde grueso.
optimizer_row = 3
for col in range(7):
    cell = table[(optimizer_row, col)]
    cell.set_edgecolor("black")
    cell.set_linewidth(1.8)
fig.savefig(f"{OUT}/tabla_metricas.png", bbox_inches="tight", facecolor="white")
plt.close(fig)
print("generado:", f"{OUT}/tabla_metricas.png")

# ------------------------------------------------------------------ #
# 2) GRAFICO HISTORICO: SIN OPTIMIZACION VS CON OPTIMIZACION          #
# ------------------------------------------------------------------ #
closes = history["closes"]
symbols = sorted(proposal["weights"].keys())
weights = np.array([proposal["weights"][s] for s in symbols])

# Fechas con cierre en TODOS los simbolos.
dates_by_symbol = {s: {p["date"]: p["close"] for p in closes[s]} for s in symbols}
common = sorted(set.intersection(*(set(dates_by_symbol[s].keys()) for s in symbols)))

holdings = {"AGG": 98, "EEM": 163, "EFA": 94, "GLD": 28, "IWM": 34,
            "LQD": 91, "QQQ": 14, "SPY": 13, "TLT": 116, "VNQ": 98}

actual_values = np.array([sum(holdings[s] * dates_by_symbol[s][d] for s in symbols) for d in common])
first = common[0]
ratios = np.array([[dates_by_symbol[s][d] / dates_by_symbol[s][first] for s in symbols] for d in common])
initial = actual_values[0]
target_values = initial * (ratios @ weights)

dates_x = [datetime.strptime(d, "%Y-%m-%d") for d in common]

fig, ax = plt.subplots(figsize=(10, 4.6), dpi=220)
fig.patch.set_facecolor("white")
ax.set_facecolor("white")

ax.plot(dates_x, actual_values, color="black", lw=2.2,
        label="Portafolio vigente (sin optimizacion)")
ax.plot(dates_x, target_values, color="#1f6feb", lw=2.4,
        label="Portafolio en w* (con optimizacion)")

# Relleno de la brecha para que la diferencia se vea de inmediato.
ax.fill_between(dates_x, actual_values, target_values,
                where=target_values >= actual_values,
                color="#1f6feb", alpha=0.10, interpolate=True)
ax.fill_between(dates_x, actual_values, target_values,
                where=target_values < actual_values,
                color="black", alpha=0.06, interpolate=True)

# Etiquetas del valor final de cada curva.
ax.annotate(f"${actual_values[-1]:,.0f}", (dates_x[-1], actual_values[-1]),
            xytext=(8, -4), textcoords="offset points", fontsize=10, fontweight="bold")
ax.annotate(f"${target_values[-1]:,.0f}", (dates_x[-1], target_values[-1]),
            xytext=(8, 4), textcoords="offset points", fontsize=10,
            fontweight="bold", color="#1f6feb")

# Eje Y ampliado para magnificar la diferencia.
low = min(actual_values.min(), target_values.min())
high = max(actual_values.max(), target_values.max())
ax.set_ylim(low - 0.10 * (high - low), high + 0.06 * (high - low))
ax.set_ylabel("Valor del portafolio (USD)", fontsize=11)
ax.grid(True, color="#dddddd", lw=0.6)
ax.set_axisbelow(True)
for spine in ("top", "right"):
    ax.spines[spine].set_visible(False)
for spine in ("left", "bottom"):
    ax.spines[spine].set_color("black")
ax.tick_params(colors="black", labelsize=9)
ax.legend(loc="upper left", frameon=False, fontsize=10)
fig.autofmt_xdate(rotation=0, ha="center")

ret_act = (actual_values[-1] / actual_values[0] - 1) * 100
ret_tgt = (target_values[-1] / target_values[0] - 1) * 100
ax.set_title(
    f"Valor del portafolio, 252 dias:  sin optimizacion {ret_act:+.1f}%  "
    f"vs  con optimizacion {ret_tgt:+.1f}%",
    fontsize=11, color="black", pad=10,
)
fig.savefig(f"{OUT}/historico_portafolio.png", bbox_inches="tight", facecolor="white")
plt.close(fig)
print("generado:", f"{OUT}/historico_portafolio.png")
print(f"retorno sin optimizacion: {ret_act:+.2f}% | con optimizacion: {ret_tgt:+.2f}%")
print(f"propuesta usada: {proposal['proposal_id']} (drift {proposal['drift_l1']:.4f})")
