"""Validate QTree runs and report Bancai scaling, optionally alongside Inpla."""

import ast
import csv
import re
import shutil
import sys
from collections import defaultdict, deque
from pathlib import Path
from statistics import median

BOTH = ("Inpla", "Bancai")


def bfs_reference(path):
    """Compute BFS independently once, outside the timed Bancai process."""
    if path.stem == "smoke":
        levels, size = [0, 1, 1, 2], 4
    else:
        src = path.read_text()
        dims = re.search(r"SMFromCoordinateList\(graph\)\s*~\s*\((\d+),\s*(\d+),\s*(\d+),", src)
        if not dims:
            raise SystemExit(f"Cannot read graph dimensions in {path}")
        n, m, size = map(int, dims.groups())
        if n != m or not 0 < n <= size or size & (size - 1):
            raise SystemExit(f"Invalid graph dimensions in {path}")
        coords = dict(re.findall(r"^(v?coo)\s*~\s*(\[[^]]*\]);", src, re.M))
        neighbors = [[] for _ in range(n)]
        for i, j, _ in ast.literal_eval(coords["coo"]):
            neighbors[i].append(j)
        levels = [None] * n
        queue = deque(i for i, _ in ast.literal_eval(coords["vcoo"]))
        for i in queue:
            levels[i] = 0
        while queue:
            i = queue.popleft()
            for j in neighbors[i]:
                if levels[j] is None:
                    levels[j] = levels[i] + 1
                    queue.append(j)

    # QTree compresses identical sibling leaves and pads to a power of two.
    leaves = ["None" if level is None else f"Some({level})" for level in levels]
    tree = [f"BTreeLeaf(UserValue({value}))" for value in leaves]
    tree += ["BTreeLeaf(Dummy)"] * (size - len(levels))
    while len(tree) > 1:
        tree = [a if a == b and a.startswith("BTreeLeaf") else f"BTreeNode({a},{b})"
                for a, b in zip(tree[::2], tree[1::2])]
    visited = len(levels) - levels.count(None)
    return f"SparseVector({len(levels)},{visited},{size},{tree[0]})"


def read_run(log):
    text = log.read_text()
    times = [int(n) for n in re.findall(r"^eval_ns=(\d+)$", text, re.M)]
    vectors = re.findall(r"^SparseVector\(.*\)$", text, re.M)
    if len(times) != 5 or not times[-1] or len(vectors) != 1:
        raise SystemExit(f"Expected 5 timings and 1 BFS vector in {log}")
    # Inpla prints Dummy and None, Bancai prints Dummy() and None().
    vector = vectors[0].replace(" ", "").replace("()", "")
    return times, vector


def collect(out, graph, threads, run, block, attempts=None, code="0"):
    logs = out / "logs"
    engines = BOTH if attempts is not None else ("Bancai",)
    if (threads, run) == ("1", "1"):
        reference = out / "bancai" / "inputs" / f"{graph}.in"
        expected = bfs_reference(reference)
    else:
        reference = logs / f"{graph}-1-1-Bancai.log"
        _, expected = read_run(reference)
    rows = []
    for engine in engines:
        if engine == "Inpla" and code != "0":
            rows.append([graph, engine, threads, run, "", "", "", "failed", attempts, code])
            continue
        log = logs / f"{graph}-{threads}-{run}-{engine}.log"
        times, vector = read_run(log)
        if vector != expected:
            raise SystemExit(f"BFS result in {log} differs from {reference}")
        ws = block if engine == "Bancai" and threads != "1" else ""
        count = attempts if engine == "Inpla" else 1
        rows.append([graph, engine, threads, run, ws, times[-1] / 1e9, sum(times) / 1e9, "ok", count, 0])
    with (out / "raw.csv").open("a", newline="") as f:
        csv.writer(f, lineterminator="\n").writerows(rows)


def resume(out, previous, graph, block, *threads):
    """Revalidate only CSV entries for the requested engines."""
    previous = Path(previous)
    engines = BOTH if (out / "inpla").is_dir() else ("Bancai",)
    with (previous / "raw.csv").open() as f:
        rows = {(r["threads"], r["run"], r["engine"]): r for r in csv.DictReader(f)
                if r["graph"] == graph and r["threads"] in threads and r["engine"] in engines}
    if not rows:
        return
    paths = [f"bancai/inputs/{graph}.in"]
    if "Inpla" in engines:
        paths.append(f"inpla/{graph}.in")
    for path in paths:
        if (previous / path).read_bytes() != (out / path).read_bytes():
            raise SystemExit(f"Input changed: {path}")
    imported = 0
    for run in map(str, range(1, 11)):
        for t in threads:
            if not all((t, run, e) in rows for e in engines):
                continue
            if t != "1" and rows[t, run, "Bancai"]["block_size"] != block:
                raise SystemExit("Cannot resume with a different WS block size")
            for engine in engines:
                for log in (previous / "logs").glob(f"{graph}-{t}-{run}-{engine}*.log"):
                    shutil.copyfile(log, out / "logs" / log.name)
            row = rows.get((t, run, "Inpla"))
            stats = (row.get("attempts", "1"), row.get("exit_code", "0")) if row else ()
            collect(out, graph, t, run, block, *stats)
            imported += 1
    print(f"{graph}: restored {imported * len(engines)} measurements from {previous}")


def report(out):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    groups = defaultdict(list)
    blocks = set()
    with (out / "raw.csv").open() as f:
        for row in csv.DictReader(f):
            groups[row["graph"], int(row["threads"]), row["engine"]].append(row)
            if row["block_size"]:
                blocks.add(row["block_size"])

    graphs = sorted({g for g, t, e in groups})
    threads = sorted({t for g, t, e in groups})
    compare = any(e == "Inpla" for g, t, e in groups)
    engines = BOTH if compare else ("Bancai",)
    if not threads or threads[0] != 1 or len(blocks) > 1:
        raise SystemExit("Expected a single-thread baseline and at most one WS block size")
    block = next(iter(blocks), "")
    for graph in graphs:
        for t in threads:
            for engine in engines:
                runs = sorted(int(r["run"]) for r in groups[graph, t, engine])
                if runs != list(range(1, 11)):
                    raise SystemExit(f"Expected runs 1..10 for {graph}, {engine}, {t} threads")

    with (out / "summary.csv").open("w", newline="") as f:
        writer = csv.writer(f, lineterminator="\n")
        header = ["graph", "metric", "threads", "block_size"]
        if compare:
            writer.writerow(header + ["inpla_median_s", "bancai_median_s", "inpla_speedup", "bancai_speedup",
                                      "inpla_over_bancai", "inpla_ok", "inpla_failed"])
        else:
            writer.writerow(header + ["bancai_median_s", "bancai_speedup"])
        for graph in graphs:
            fig, axes = plt.subplots(2, 3 if compare else 2, figsize=(13 if compare else 10, 7),
                                     constrained_layout=True)
            ws = f"     •     WS, блок {block}" if block else ""
            title = "QTree" if compare else "Bancai"
            fig.suptitle(f"{title}  /  {graph}{ws}     •     Медианы успешных запусков", fontsize=16)
            for i, (metric, label) in enumerate([("total_s", "Все вычисления"), ("bfs_s", "Только BFS")]):
                time_ax, speed_ax = axes[i, :2]
                times, speed, counts = {}, {}, {}
                for engine in engines:
                    color = "#bc4622" if engine == "Bancai" else "#1565ae"
                    samples = [[float(r[metric]) for r in groups[graph, t, engine]
                                if r.get("status", "ok") == "ok"] for t in threads]
                    counts[engine] = [len(s) for s in samples]
                    times[engine] = [round(median(s), 10) if s else None for s in samples]
                    baseline = times[engine][0]
                    speed[engine] = [baseline / value if baseline and value else None for value in times[engine]]
                    time_ax.plot(threads, times[engine], "o-", color=color, label=engine)
                    speed_ax.plot(threads, speed[engine], "o-", color=color)
                    for t, values in zip(threads, samples):
                        time_ax.scatter([t] * len(values), values, color=color, alpha=0.25, s=12)

                if compare:
                    ratios = [a / b if a and b else None for a, b in zip(times["Inpla"], times["Bancai"])]
                    axes[i, 2].plot(threads, ratios, "o-", color="#087564")
                    axes[i, 2].set_title("Время Inpla / время Bancai")
                    time_ax.legend(frameon=False)
                for j, t in enumerate(threads):
                    row = [graph, metric, t, block if t > 1 else ""]
                    if compare:
                        row += [times["Inpla"][j], times["Bancai"][j], speed["Inpla"][j], speed["Bancai"][j],
                                ratios[j], counts["Inpla"][j], 10 - counts["Inpla"][j]]
                    else:
                        row += [times["Bancai"][j], speed["Bancai"][j]]
                    writer.writerow(row)

                time_ax.set_title(f"{label}, с")
                speed_ax.set_title("Ускорение  T(1) / T(p)")
                for ax in axes[i, 1:]:
                    ax.axhline(1, color="#8996a5", ls="--", lw=1, zorder=0)
                for ax in axes[i]:
                    ax.set_xticks(threads)
                    ax.set_xlabel("Потоки")
                    ax.set_ylim(bottom=0)
                    ax.grid(axis="y", alpha=0.2)
                    ax.spines["top"].set_visible(False)
                    ax.spines["right"].set_visible(False)
            fig.savefig(out / f"{graph}.png", dpi=160)
            plt.close(fig)
    print(f"CSV and plots in {out}")


if __name__ == "__main__":
    directory = Path(sys.argv[1])
    if sys.argv[2:3] == ["--resume"]:
        resume(directory, *sys.argv[3:])
    elif len(sys.argv) > 2:
        collect(directory, *sys.argv[2:])
    else:
        report(directory)
