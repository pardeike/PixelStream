#!/usr/bin/env python3
"""Summarises bake-off result files of pixelstream-lab.

  python3 Scripts/summarize.py RESULT.json [RESULT.json …]            # tables on stdout
  python3 Scripts/summarize.py --chart-data OUT.json RESULT.json …    # compact data for charts
"""
import json
import sys


def load(paths):
    runs = []
    for path in paths:
        runs += json.load(open(path))
    return runs


def table(runs, rate):
    rows = [r for r in runs if r["kbps"] == rate]
    workloads = list(dict.fromkeys(r["workload"] for r in rows))
    pipelines = list(dict.fromkeys(r["pipeline"] for r in rows))
    print(f"\n### Link {rate} kbit/s: fidelity dB / exact pixels % / used kbit/s / latency p95 ms\n")
    print("| workload | " + " | ".join(pipelines) + " |")
    print("|---|" + "---|" * len(pipelines))
    for w in workloads:
        cells = []
        for p in pipelines:
            r = next((x for x in rows if x["workload"] == w and x["pipeline"] == p), None)
            cells.append("n/a" if r is None else f'{r["fidelityPSNR"]:.1f} / {r["fidelityExact"] * 100:.0f} / {r["usedKbps"]:.0f} / {r["latencyP95"]:.0f}')
        print(f"| {w} | " + " | ".join(cells) + " |")
    print("| **mean** | " + " | ".join(
        f'{sum(x["fidelityPSNR"] for x in rows if x["pipeline"] == p) / max(1, len([x for x in rows if x["pipeline"] == p])):.1f} / '
        f'{100 * sum(x["fidelityExact"] for x in rows if x["pipeline"] == p) / max(1, len([x for x in rows if x["pipeline"] == p])):.0f} / '
        f'{sum(x["usedKbps"] for x in rows if x["pipeline"] == p) / max(1, len([x for x in rows if x["pipeline"] == p])):.0f} / '
        f'{sum(x["latencyP95"] for x in rows if x["pipeline"] == p) / max(1, len([x for x in rows if x["pipeline"] == p])):.0f}'
        for p in pipelines) + " |")


def main():
    args = sys.argv[1:]
    chart = None
    if args[:1] == ["--chart-data"]:
        chart, args = args[1], args[2:]
    runs = load(args)
    if chart:
        keep = ["workload", "pipeline", "kbps", "usedKbps", "livePSNR", "fidelityPSNR", "fidelityPSNRp5", "fidelityExact", "exactPixels",
                "latencyP50", "latencyP95", "settleExactMs", "settle45Ms", "encodeP50", "decodeP50", "startupSeconds", "startupUsableSeconds", "startupKB"]
        data = [{k: (round(r[k], 2) if isinstance(r[k], float) else r[k]) for k in keep} for r in runs]
        series = [{"workload": r["workload"], "pipeline": r["pipeline"], "kbps": r["kbps"], "fidelity": r["seriesFidelity"], "kB": r["seriesKB"]}
                  for r in runs if r["kbps"] == 3000 and r["workload"] in ("scroll-code", "menus", "switch")]
        json.dump({"runs": data, "series": series}, open(chart, "w"), separators=(",", ":"))
        return
    for rate in sorted({r["kbps"] for r in runs}):
        table(runs, rate)


if __name__ == "__main__":
    main()
