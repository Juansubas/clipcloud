"""ClipCloud - charts for the load test (results/loadtest_N.csv, results/jobs_N.csv)."""
import csv
import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

N = sys.argv[1] if len(sys.argv) > 1 else "10"
res = Path("results")
rows = [r for r in csv.DictReader(open(res / f"loadtest_{N}.csv", newline="")) if (r.get("t_seconds") or "").strip()]
t = [int(r["t_seconds"]) / 60 for r in rows]
waiting = [int(r["waiting"]) for r in rows]
inproc = [int(r["in_process"]) for r in rows]
done = [int(r["done"]) for r in rows]
running = [int(r["running_workers"]) for r in rows]
desired = [int(r["desired_workers"]) for r in rows]

BLUE, ORANGE, AQUA = "#257de0", "#f47230", "#00b894"
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"
plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 11, "axes.edgecolor": GRID,
                     "axes.labelcolor": INK2, "xtick.color": INK2, "ytick.color": INK2})

fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(10, 7), sharex=True, gridspec_kw={"hspace": 0.35})
for ax in (ax1, ax2):
    ax.grid(axis="y", color=GRID, linewidth=1)
    ax.spines[["top", "right"]].set_visible(False)
    ax.set_axisbelow(True)

ax1.plot(t, waiting, color=BLUE, lw=2)
ax1.plot(t, inproc, color=ORANGE, lw=2)
ax1.plot(t, done, color=AQUA, lw=2)
for y, label, c in ((waiting, "en espera (SQS)", BLUE), (inproc, "procesando", ORANGE), (done, "terminados", AQUA)):
    i = max(range(len(y)), key=lambda k: (y[k], -k))
    ax1.annotate(label, (t[i], y[i]), xytext=(6, 6), textcoords="offset points", color=INK, fontsize=10)
ax1.set_ylabel("videos")
LABEL = sys.argv[2] if len(sys.argv) > 2 else ""
ax1.set_title(f"Prueba de carga {LABEL}: " + "".join(ch for ch in N if ch.isdigit()) + " videos subidos al mismo tiempo", loc="left", color=INK, fontsize=13, pad=12)

ax2.step(t, running, where="post", color=BLUE, lw=2)
ax2.step(t, desired, where="post", color=ORANGE, lw=2, linestyle=(0, (4, 3)))
ax2.annotate("trabajadores corriendo", (t[running.index(max(running))], max(running)),
             xytext=(6, 6), textcoords="offset points", color=INK, fontsize=10)
i = desired.index(max(desired))
ax2.annotate("pedidos por Auto Scaling (línea punteada)", (t[-1], max(desired)), xytext=(-6, -16),
             textcoords="offset points", ha="right", color=INK, fontsize=10)
ax2.set_ylabel("tareas ECS Fargate")
ax2.set_xlabel("minutos desde la subida")
ax2.set_ylim(0, max(desired + running) + 1)
fig.savefig(res / f"loadtest_{N}.png", dpi=150, bbox_inches="tight", facecolor="white")
print("saved", res / f"loadtest_{N}.png")
