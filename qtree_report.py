"""Rebuild the second Bancai run from qtree-results.zip with Python 3.11+.

Run python3 qtree_report.py from this checkout. Requires NumPy, SciPy,
Matplotlib, Markdown and WeasyPrint (with Pango). No benchmarks are run.
"""
import csv
from decimal import Decimal, ROUND_HALF_UP
from io import StringIO
from itertools import product
from pathlib import Path
import zipfile

import markdown
import matplotlib
import numpy as np
from scipy import stats
from weasyprint import CSS, HTML

from qtree_results import bfs_reference, read_run

matplotlib.use("Agg")
import matplotlib.pyplot as plt

ROOT = Path(__file__).resolve().parent
OUT = ROOT / "qtree-report"
RUN = "NIVA-20261222-bancai"
GRAPHS = ("G57", "bcspwr10")
THREADS = (1, 2, 4, 6, 8, 12, 14, 16, 20, 22)
METRICS = ("total_s", "bfs_s")
COLORS = {"G57": "#006e75", "bcspwr10": "#b34e18"}


def load_samples(archive):
    """Read only the Bancai-only directory. Check all 200 CSV rows against raw logs."""
    samples = {}
    base = zipfile.Path(archive, f"qtree-results/{RUN}/")
    answers = {g: bfs_reference(base / f"bancai/inputs/{g}.in") for g in GRAPHS}
    with (base / "raw.csv").open("r", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            g, p, r = row["graph"], int(row["threads"]), int(row["run"])
            if (g, p, r) in samples:
                raise ValueError(f"Duplicate measurement: {g}, {p}, {r}")
            if (row["engine"] != "Bancai" or row["status"] != "ok" or row["exit_code"] != "0"
                    or row["attempts"] != "1" or row["block_size"] != ("" if p == 1 else "64")):
                raise ValueError(f"Unexpected run parameters: {row}")
            log = base / f"logs/{g}-{p}-{r}-Bancai.log"
            times, answer = read_run(log)
            if answer != answers[g]:
                raise ValueError(f"BFS mismatch: {log}")
            if (min(times) < 0 or float(row["total_s"]) != sum(times) / 1e9
                    or float(row["bfs_s"]) != times[-1] / 1e9):
                raise ValueError(f"Timing mismatch: {log}")
            samples[g, p, r] = row
    expected = set(product(GRAPHS, THREADS, range(1, 11)))
    if samples.keys() != expected:
        raise ValueError(f"Missing or unexpected runs: {expected ^ samples.keys()}")
    return {(g, p, m): np.array([float(samples[g, p, r][m]) for r in range(1, 11)])
            for g, p, m in product(GRAPHS, THREADS, METRICS)}


def analyze(samples):
    """Each test uses the ten observations for one graph, thread count and metric."""
    results = {}
    for (g, p, m), values in samples.items():
        mean, sd = np.mean(values), np.std(values, ddof=1)
        shapiro = stats.shapiro(values).pvalue
        dagostino = stats.normaltest(values).pvalue
        normal_ok = shapiro > 0.05 and dagostino > 0.05
        # The t interval assumes normal errors. Retain all runs even if a test fails.
        half = stats.t.ppf(0.975, df=len(values) - 1) * stats.sem(values)
        results[g, p, m] = dict(
            graph=g, threads=p, metric=m, n=len(values), mean_s=mean, sample_sd_s=sd,
            cv_pct=100 * sd / mean, cv_under_10pct=sd < 0.10 * mean,
            shapiro_p=shapiro, dagostino_p=dagostino, normality_pass=normal_ok,
            ci95_low_s=mean - half if normal_ok else None,
            ci95_high_s=mean + half if normal_ok else None,
            speedup=np.mean(samples[g, 1, m]) / mean)
    with (OUT / "statistics.csv").open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=next(iter(results.values())).keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(results.values())
    return results


def scaling(results, metric, name):
    fig, axes = plt.subplots(1, 2, figsize=(10, 3.65))
    fig.subplots_adjust(left=.052, bottom=.18, right=.985, top=.77, wspace=.16)
    for graph, marker in zip(GRAPHS, ("o", "s")):
        rows = [results[graph, p, metric] for p in THREADS]
        style = dict(color=COLORS[graph], marker=marker, markersize=4.5, lw=2, label=graph)
        axes[0].errorbar(THREADS, [r["mean_s"] for r in rows],
                         yerr=[r["sample_sd_s"] for r in rows], capsize=3, **style)
        axes[1].plot(THREADS, [r["speedup"] for r in rows], **style)
    axes[1].axhline(1, color="#80919d", linestyle=(0, (4, 3)), linewidth=1, zorder=0)
    axes[0].set_title("Все вычисления, с" if metric == "total_s" else "Только BFS, с", loc="left")
    axes[1].set_title("Ускорение, раз", loc="left")
    for ax in axes:
        ax.set_xticks(THREADS)
        ax.set_xlabel("Число потоков")
        ax.set_ylim(bottom=0)
        ax.grid(axis="y", color="#dce4e8", lw=.8)
        ax.set_axisbelow(True)
        ax.tick_params(length=0, pad=5)
        ax.spines[:].set_visible(False)
    handles, labels = axes[1].get_legend_handles_labels()
    fig.legend(handles, labels, loc="upper center", ncol=2, frameon=False, fontsize=11)
    svg = StringIO()
    fig.savefig(svg, format="svg", metadata={"Date": None})
    (OUT / name).write_text(svg.getvalue().replace(" \n", "\n"), encoding="utf-8")
    plt.close(fig)


def histograms(samples, results):
    fig, axes = plt.subplots(len(THREADS), 4, figsize=(12, 14.5), sharey=True)
    fig.subplots_adjust(left=.075, right=.985, top=.917, bottom=.04, wspace=.18, hspace=.65)
    fig.suptitle("Распределение времени по 10 замерам", fontsize=17, y=.992)
    fig.text(.5, .96, "По горизонтали — секунды, по вертикали — число замеров. "
             "Бежевый фон — p ≤ 0,05 хотя бы в одном тесте.", ha="center")
    for j, (g, m) in enumerate(product(GRAPHS, METRICS)):
        label = "все вычисления" if m == "total_s" else "BFS"
        axes[0, j].set_title(f"{g}  ·  {label}", color=COLORS[g], pad=12)
        for i, p in enumerate(THREADS):
            ax = axes[i, j]
            values = samples[g, p, m]
            ax.hist(values, bins=6, color=COLORS[g], rwidth=.9)
            ax.set_ylim(0, 10)
            ax.set_yticks([0, 5, 10])
            ax.set_xticks(np.linspace(values.min(), values.max(), 3))
            ax.xaxis.set_major_formatter(lambda x, pos: f"{x:.2f}".replace(".", ","))
            ax.tick_params(length=0, labelsize=8, pad=3)
            ax.spines[:].set_visible(False)
            ax.set_facecolor("#edf3f6" if results[g, p, m]["normality_pass"] else "#ffdfb5")
            if j == 0:
                ax.set_ylabel(f"{p} пот.", rotation=0, labelpad=25, va="center")
    fig.savefig(OUT / "histograms.png", dpi=155)
    plt.close(fig)


def pm(row):
    """One significant digit of deviation, two for a leading one. Match the mean."""
    sd = Decimal(str(row["sample_sd_s"]))
    precision = sd.adjusted() - (sd.as_tuple().digits[0] == 1)
    unit = Decimal(1).scaleb(precision)
    mean = Decimal(str(row["mean_s"])).quantize(unit, rounding=ROUND_HALF_UP)
    return f"{mean:f} ± {sd.quantize(unit, rounding=ROUND_HALF_UP):f}".replace(".", ",")


def document(results):
    table = []
    for p in THREADS:
        cells = [str(p)]
        for g in GRAPHS:
            total = results[g, p, "total_s"]
            cells += [pm(total), pm(results[g, p, "bfs_s"]), f"{total['speedup']:.2f}".replace(".", ",")]
        table.append("| " + " | ".join(cells) + " |")
    peak_cv = f"{max(r['cv_pct'] for r in results.values()):.2f}".replace(".", ",")
    flagged = [f"{g} ({p} потоков)" for g, p in product(GRAPHS, THREADS)
               if any(not results[g, p, m]["normality_pass"] for m in METRICS)]
    passed = sum(bool(r["normality_pass"]) for r in results.values())
    source = f"""Bancai  /  QTreeBancai  ·  22 декабря 2026  ·  Серия 2

# Параллельный BFS в Bancai

**Стенд** · Intel Core i5-14600K, 14 ядер, 20 логических процессоров, 45 ГиБ ОЗУ, swap отключён.
Контейнер Ubuntu 24.04, Zig 0.17.0, ReleaseFast. При нескольких потоках очереди и распределитель памяти используют work stealing. Размер блока — 64 элемента.

**Задача** · Поиск в ширину от вершины 0 с вычислением расстояний (`bfs_level`). Графы [G57 и bcspwr10](https://github.com/danil-zaripov/QTreeBancai/tree/a654dc3df0601a094fc22ac0be5b1ceb5583f66d/experiments_bfs)
из QTreeBancai (`a654dc3`) содержат 5 000 и 5 300 вершин соответственно.

![Среднее время всех вычислений и ускорение Bancai по числу потоков](scaling.svg)

## Время и ускорение

Время в секундах дано как среднее ± выборочное стандартное отклонение.
**T** включает построение матрицы, начального вектора и обход. **BFS** — только обход.
Компиляция исключена. Ускорение **S** = T(1) / T(k) рассчитано до округления для k потоков.

| Потоки | G57 · T | G57 · BFS | G57 · S | bcspwr10 · T | bcspwr10 · BFS | bcspwr10 · S |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
{chr(10).join(table)}

**Проверка** · Все 200 замеров совпали с таймерами в логах, векторы расстояний — с независимым BFS.
Учтены все 10 повторов с паузой 1 с для каждой точки. [Методика СПбГУ](https://github.com/spbu-se/measurements/blob/3c3c3b7de1cc34146839a9e6feb076e09576c0d5/measurements_cheat_sheet.pdf) рекомендует более 20 повторов.
Максимальный коэффициент вариации — {peak_cv} % при пороге 10 %.

**Нормальность** · В {passed} из {len(results)} выборок оба теста (Шапиро — Уилка и Д’Агостино — Пирсона) дали p > 0,05.
Исключения для обеих метрик — {" и ".join(flagged)}.

**Данные** · `qtree-results.zip → qtree-results/{RUN}/raw.csv`
"""
    path = OUT / "bancai-bfs.md"
    path.write_text(source, encoding="utf-8")
    body = markdown.markdown(path.read_text(encoding="utf-8"), extensions=["tables"])
    html = HTML(string='<html lang="ru"><title>Параллельный BFS в Bancai</title>' + body + '</html>',
                base_url=str(OUT))
    doc = html.render(stylesheets=[CSS(filename=str(OUT / "report.css"))])
    if len(doc.pages) != 1:
        raise ValueError("Check page layout: expected one A4 page")
    doc.write_pdf(OUT / "bancai-bfs.pdf")


if __name__ == "__main__":
    plt.rcParams.update({"svg.hashsalt": "bancai", "axes.titleweight": "bold",
                         "text.color": "#142b3c", "axes.labelcolor": "#365266",
                         "xtick.color": "#365266", "ytick.color": "#365266"})
    with zipfile.ZipFile(ROOT / "qtree-results.zip") as archive:
        data = load_samples(archive)
    results = analyze(data)
    scaling(results, "total_s", "scaling.svg")
    scaling(results, "bfs_s", "bfs.svg")
    histograms(data, results)
    document(results)
    print(f"{RUN}: 200 runs verified, {len(results)} samples analyzed. See {OUT}")
