"""ClipCloud - compare two load tests: videos finished over time."""
import csv
import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

a, b = (sys.argv[1], sys.argv[2]) if len(sys.argv) > 2 else ("10", "10b")
res = Path("results")


def load(tag):
    rows = [r for r in csv.DictReader(open(res / f"loadtest_{tag}.csv", newline="")) if r["t_seconds"].strip()]
    return [int(r["t_seconds"]) / 60 for r in rows], [int(r["done"]) for r in rows], [int(r["running_workers"]) for r in rows]


BLUE, ORANGE, INK, INK2, GRID = "#257de0", "#f47230", "#191919", "#666666", "#e6e6e6"
plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 11, "axes.edgecolor": GRID,
                     "axes.labelcolor": INK2, "xtick.color": INK2, "ytick.color": INK2})
fig, ax = plt.subplots(figsize=(10, 5))
ax.grid(axis="y", color=GRID); ax.spines[["top", "right"]].set_visible(False); ax.set_axisbelow(True)
for k, (tag, color, name) in enumerate(((b, BLUE, "v2: escalado proporcional hasta 5, espera 120 s"), (a, ORANGE, "v1: escalado +1/+2, espera 180 s"))):
    t, done, run = load(tag)
    ax.plot(t, done, color=color, lw=2)
    fin = next(i for i, d in enumerate(done) if d == max(done))
    ax.plot([t[fin]], [done[fin]], "o", ms=8, color=color, mec="white", mew=2)
    y0 = 9.4 - k * 1.5
    ax.plot([0.3, 0.9], [y0, y0], color=color, lw=3)
    ax.text(1.1, y0, f"{name}\n10 videos en {t[fin]:.1f} min (máx. {max(run)} trabajadores)", va="center", color=INK, fontsize=10)
ax.set_xlim(0, 12.5); ax.set_ylim(0, 11)
ax.set_xlabel("minutos desde la subida"); ax.set_ylabel("videos terminados")
ax.set_title("Antes y después de ajustar Auto Scaling (10 videos de 129 s)", loc="left", color=INK, fontsize=13, pad=12)
fig.savefig(res / "comparacion_escalado.png", dpi=150, bbox_inches="tight", facecolor="white")
print("saved")
