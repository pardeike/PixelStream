#!/usr/bin/env python3
"""Builds the bake-off report page from pixelstream-lab result files.

  python3 Scripts/report.py OUT.html MAIN.json [MAIN.json …] [--ablation FILE.json] [--live FILE.json]

The page is self-contained: charts are inline SVG drawn to one scale each, colours come from theme tokens.
"""
import html
import json
import math
import sys

PIPELINES = ["hybrid", "video444", "video420", "baseline"]
NAMES = {"hybrid": "Hybrid", "video444": "Video 4:4:4", "video420": "Video 4:2:0", "baseline": "Baseline",
         "hybrid-nohints": "No host hints", "hybrid-stale": "No video placeholder", "hybrid-nocopy": "No copy",
         "hybrid-nocache": "No cache", "exact-only": "Exact layer only"}
WORKLOADS = {"typing": "Typing", "scroll-code": "Scroll code", "scroll-web": "Scroll article", "drag": "Drag window", "menus": "Menus",
             "switch": "Switch tabs", "video": "Film in a window", "idle": "Idle", "animation": "Window animation"}


def esc(text):
    return html.escape(str(text), quote=True)


def find(runs, workload, pipeline, rate):
    return next((r for r in runs if r["workload"] == workload and r["pipeline"] == pipeline and r["kbps"] == rate), None)


def mean(values):
    values = list(values)
    return sum(values) / len(values) if values else 0.0


def legend(series):
    items = "".join(f'<span class="key"><i style="background:var(--s{i + 1})"></i>{esc(NAMES[p])}</span>' for i, p in enumerate(series))
    return f'<div class="legend">{items}</div>'


def dotplot(runs, rate, series, value, lo, hi, ticks, fmt, log=False):
    """One row per workload, one dot per pipeline, all on one horizontal scale."""
    width, left, right, row, top = 760, 150, 30, 34, 26
    rows = [w for w in WORKLOADS if any(find(runs, w, p, rate) for p in series)]
    height = top + row * len(rows) + 30

    def x(v):
        v = min(max(v, lo), hi)
        t = (math.log10(v) - math.log10(lo)) / (math.log10(hi) - math.log10(lo)) if log else (v - lo) / (hi - lo)
        return left + t * (width - left - right)

    out = [f'<svg viewBox="0 0 {width} {height}" role="img">']
    for tick in ticks:
        out.append(f'<line class="grid" x1="{x(tick):.1f}" x2="{x(tick):.1f}" y1="{top - 8}" y2="{height - 26}"/>')
        out.append(f'<text class="tick" x="{x(tick):.1f}" y="{height - 8}" text-anchor="middle">{esc(fmt(tick))}</text>')
    for index, workload in enumerate(rows):
        y = top + row * index + row / 2
        out.append(f'<line class="rowline" x1="{left}" x2="{width - right}" y1="{y:.1f}" y2="{y:.1f}"/>')
        out.append(f'<text class="label" x="{left - 12}" y="{y + 4:.1f}" text-anchor="end">{esc(WORKLOADS[workload])}</text>')
        for slot, pipeline in reversed(list(enumerate(series))):
            run = find(runs, workload, pipeline, rate)
            if run is None:
                continue
            tip = f'{NAMES[pipeline]}, {WORKLOADS[workload]}: {fmt(value(run))}'
            out.append(f'<circle class="dot" cx="{x(value(run)):.1f}" cy="{y:.1f}" r="6.5" style="fill:var(--s{slot + 1})" data-tip="{esc(tip)}"/>')
    out.append("</svg>")
    return "".join(out)


def timeline(series_runs, phases):
    width, height, left, right, top, bottom = 760, 300, 46, 96, 30, 34
    frames = max(len(r["seriesFidelity"]) for r in series_runs)
    lo, hi = 15, 60

    def x(frame):
        return left + frame / (frames - 1) * (width - left - right)

    def y(v):
        return top + (hi - min(max(v, lo), hi)) / (hi - lo) * (height - top - bottom)

    out = [f'<svg viewBox="0 0 {width} {height}" role="img">']
    for start, end, name in phases:
        out.append(f'<rect class="band" x="{x(start):.1f}" y="{top}" width="{x(end) - x(start):.1f}" height="{height - top - bottom}"/>')
        out.append(f'<text class="tick" x="{(x(start) + x(end)) / 2:.1f}" y="{top - 8}" text-anchor="middle">{esc(name)}</text>')
    for tick in range(20, 61, 10):
        out.append(f'<line class="grid" x1="{left}" x2="{width - right}" y1="{y(tick):.1f}" y2="{y(tick):.1f}"/>')
        out.append(f'<text class="tick" x="{left - 8}" y="{y(tick) + 4:.1f}" text-anchor="end">{tick}</text>')
    for second in range(0, frames // 60 + 1):
        out.append(f'<text class="tick" x="{x(second * 60):.1f}" y="{height - 10}" text-anchor="middle">{second} s</text>')
    out.append(f'<text class="tick" x="{left - 8}" y="{top - 8}" text-anchor="end">dB</text>')
    ends = []
    for slot, run in enumerate(series_runs):
        values = run["seriesFidelity"]
        smooth = [mean(values[max(0, i - 2):i + 3]) for i in range(len(values))]
        points = " ".join(f"{x(i):.1f},{y(v):.1f}" for i, v in enumerate(smooth))
        out.append(f'<polyline class="line" points="{points}" style="stroke:var(--s{slot + 1})"/>')
        ends.append([y(smooth[-1]), slot, run["pipeline"]])
    ends.sort()
    for index in range(1, len(ends)):                      # keep the end labels 13 px apart
        ends[index][0] = max(ends[index][0], ends[index - 1][0] + 13)
    for position, slot, pipeline in ends:
        out.append(f'<circle cx="{width - right + 8}" cy="{position - 4:.1f}" r="4" style="fill:var(--s{slot + 1})"/>')
        out.append(f'<text class="label" x="{width - right + 16}" y="{position:.1f}">{esc(NAMES[pipeline])}</text>')
    step = 6
    for frame in range(0, frames, step):
        tip = f"{frame / 60:.1f} s: " + ", ".join(f'{NAMES[r["pipeline"]]} {mean(r["seriesFidelity"][frame:frame + step]):.0f} dB' for r in series_runs)
        out.append(f'<rect class="hit" x="{x(frame):.1f}" y="{top}" width="{x(step) - x(0):.1f}" height="{height - top - bottom}" data-tip="{esc(tip)}"/>')
    out.append("</svg>")
    return "".join(out)


def rates_chart(runs, series, rates):
    width, height, left, right, top, bottom = 760, 280, 46, 130, 16, 34
    lo, hi = 20, 55

    def x(rate):
        if len(rates) < 2:                                   # one link rate: its points sit in the middle
            return left + (width - left - right) / 2
        return left + (math.log2(rate) - math.log2(rates[0])) / (math.log2(rates[-1]) - math.log2(rates[0])) * (width - left - right)

    def y(v):
        return top + (hi - min(max(v, lo), hi)) / (hi - lo) * (height - top - bottom)

    out = [f'<svg viewBox="0 0 {width} {height}" role="img">']
    for tick in range(20, 56, 5):
        out.append(f'<line class="grid" x1="{left}" x2="{width - right}" y1="{y(tick):.1f}" y2="{y(tick):.1f}"/>')
        out.append(f'<text class="tick" x="{left - 8}" y="{y(tick) + 4:.1f}" text-anchor="end">{tick}</text>')
    for rate in rates:
        out.append(f'<text class="tick" x="{x(rate):.1f}" y="{height - 10}" text-anchor="middle">{rate / 1000:g} Mbit/s</text>')
    ends = []
    for slot, pipeline in enumerate(series):
        values = [mean(r["fidelityPSNR"] for r in runs if r["pipeline"] == pipeline and r["kbps"] == rate) for rate in rates]
        out.append(f'<polyline class="line" points="{" ".join(f"{x(r):.1f},{y(v):.1f}" for r, v in zip(rates, values))}" style="stroke:var(--s{slot + 1})"/>')
        for rate, v in zip(rates, values):
            out.append(f'<circle class="dot" cx="{x(rate):.1f}" cy="{y(v):.1f}" r="5" style="fill:var(--s{slot + 1})" data-tip="{esc(f"{NAMES[pipeline]} at {rate / 1000:g} Mbit/s: {v:.1f} dB mean")}"/>')
        ends.append([y(values[-1]) + 4, slot, pipeline])
    ends.sort()
    for index in range(1, len(ends)):
        ends[index][0] = max(ends[index][0], ends[index - 1][0] + 13)
    for position, slot, pipeline in ends:
        out.append(f'<text class="label" x="{width - right + 12}" y="{position:.1f}">{esc(NAMES[pipeline])}</text>')
    out.append("</svg>")
    return "".join(out)


def table(headers, rows, numeric_from=1):
    head = "".join(f'<th class="{"num" if i >= numeric_from else ""}">{esc(h)}</th>' for i, h in enumerate(headers))
    body = "".join("<tr>" + "".join(f'<td class="{"num" if i >= numeric_from else ""}">{esc(c)}</td>' for i, c in enumerate(row)) + "</tr>" for row in rows)
    return f'<div class="scroll"><table><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table></div>'


STYLE = """
/* Layout: one reading column of 760 px, charts and tables at full column width, facts in a two-column grid. */
:root {
  --page: #f6f7f9; --surface: #ffffff; --ink: #16181d; --ink2: #5b6270; --rule: #e3e6eb; --axis: #c3c8d1; --band: #f0f2f6;
  --s1: #257de0; --s2: #f47230; --s3: #00b894; --s4: #f2a600; --good: #006c10;
  --display: "Space Grotesk", "Avenir Next", "Segoe UI", sans-serif;
  --text: "Inter", -apple-system, "Segoe UI", sans-serif;
  --mono: "JetBrains Mono", ui-monospace, "SF Mono", Menlo, monospace;
}
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) {
  --page: #0c0d10; --surface: #17191e; --ink: #eceef2; --ink2: #9aa1ad; --rule: #2a2d35; --axis: #474c57; --band: #1e2127;
  --s1: #338ced; --s2: #e76624; --s3: #00a888; --s4: #d28e05; --good: #53c556; color-scheme: dark } }
:root[data-theme="dark"] {
  --page: #0c0d10; --surface: #17191e; --ink: #eceef2; --ink2: #9aa1ad; --rule: #2a2d35; --axis: #474c57; --band: #1e2127;
  --s1: #338ced; --s2: #e76624; --s3: #00a888; --s4: #d28e05; --good: #53c556; color-scheme: dark }
body { background: var(--page); color: var(--ink); font: 15px/1.55 var(--text); }
.page { max-width: 792px; margin: 0 auto; padding-block: 36px 64px; padding-left: max(16px, env(safe-area-inset-left, 0px)); padding-right: max(16px, env(safe-area-inset-right, 0px)); display: flex; flex-direction: column; gap: 30px; }
h1 { font: 600 30px/1.15 var(--display); margin: 0; text-wrap: balance; letter-spacing: -0.01em; }
h2 { font: 600 19px/1.25 var(--display); margin: 0 0 4px; text-wrap: balance; }
p { margin: 0; max-width: 68ch; }
.lede { font-size: 16.5px; color: var(--ink); }
.note { color: var(--ink2); font-size: 13.5px; }
section { display: flex; flex-direction: column; gap: 12px; min-width: 0; }
.eyebrow { font: 500 12px/1 var(--mono); letter-spacing: 0.08em; text-transform: uppercase; color: var(--ink2); }
.tiles { display: grid; grid-template-columns: repeat(auto-fit, minmax(170px, 1fr)); gap: 12px; }
.tile { background: var(--surface); border: 1px solid var(--rule); border-radius: 10px; padding: 14px 16px; display: flex; flex-direction: column; gap: 4px; min-width: 0; }
.tile b { font: 600 24px/1.1 var(--display); font-variant-numeric: tabular-nums; }
.tile span { color: var(--ink2); font-size: 13px; }
.chart { background: var(--surface); border: 1px solid var(--rule); border-radius: 10px; padding: 16px 14px 10px; min-width: 0; }
.chart svg { display: block; width: 100%; height: auto; overflow: visible; }
.grid { stroke: var(--rule); stroke-width: 1; }
.rowline { stroke: var(--rule); stroke-width: 1; stroke-dasharray: 2 4; }
.band { fill: var(--band); }
.tick { fill: var(--ink2); font: 11px var(--text); font-variant-numeric: tabular-nums; }
.label { fill: var(--ink); font: 12px var(--text); }
.dot { stroke: var(--surface); stroke-width: 2; }
.line { fill: none; stroke-width: 2; stroke-linejoin: round; stroke-linecap: round; }
.hit { fill: transparent; }
.legend { display: flex; flex-wrap: wrap; gap: 6px 16px; font-size: 13px; color: var(--ink2); padding: 0 4px 8px; }
.key { display: inline-flex; align-items: center; gap: 6px; }
.key i { width: 10px; height: 10px; border-radius: 50%; display: inline-block; }
.scroll { overflow-x: auto; }
table { border-collapse: collapse; width: 100%; font-size: 13.5px; font-variant-numeric: tabular-nums; }
th, td { text-align: left; padding: 7px 10px; border-bottom: 1px solid var(--rule); white-space: nowrap; }
th { color: var(--ink2); font-weight: 500; }
.num { text-align: right; }
details { background: var(--surface); border: 1px solid var(--rule); border-radius: 10px; padding: 10px 14px; }
summary { cursor: pointer; color: var(--ink2); font-size: 13.5px; }
summary:focus-visible { outline: 2px solid var(--s1); outline-offset: 3px; }
ul { margin: 0; padding-left: 20px; display: flex; flex-direction: column; gap: 6px; max-width: 70ch; }
code, pre { font: 13px/1.5 var(--mono); }
pre { background: var(--surface); border: 1px solid var(--rule); border-radius: 10px; padding: 12px 14px; margin: 0; overflow-x: auto; }
.facts { display: grid; grid-template-columns: repeat(auto-fit, minmax(300px, 1fr)); gap: 12px 28px; }
.facts div { min-width: 0; }
.facts b { display: block; font-weight: 600; }
#tip { position: fixed; pointer-events: none; background: var(--ink); color: var(--page); font: 12.5px/1.35 var(--text); padding: 6px 9px; border-radius: 6px; max-width: 280px; z-index: 5; }
"""

SCRIPT = """
const tip = document.getElementById('tip');
document.addEventListener('pointermove', event => {
  const target = event.target.closest('[data-tip]');
  if (!target) { tip.hidden = true; return; }
  tip.textContent = target.dataset.tip;
  tip.hidden = false;
  const width = tip.offsetWidth, x = Math.min(window.innerWidth - width - 8, Math.max(8, event.clientX + 14));
  tip.style.left = x + 'px';
  tip.style.top = Math.max(8, event.clientY - tip.offsetHeight - 12) + 'px';
});
document.addEventListener('pointerleave', () => { tip.hidden = true; });
"""


def main():
    args = sys.argv[1:]
    out_path, files, ablation, live = args[0], [], None, None
    index = 1
    while index < len(args):
        if args[index] == "--ablation":
            ablation = json.load(open(args[index + 1])); index += 2
        elif args[index] == "--live":
            live = json.load(open(args[index + 1])); index += 2
        else:
            files.append(args[index]); index += 1
    runs = []
    for path in files:
        runs += json.load(open(path))
    rates = sorted({r["kbps"] for r in runs})
    focus = 3000 if 3000 in rates else rates[0]
    top = rates[-1]

    def at(workload, pipeline, key, rate=focus):
        run = find(runs, workload, pipeline, rate)
        return run[key] if run else float("nan")

    parts = []
    parts.append('<title>PixelStream bake-off</title>')
    parts.append('<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600&family=Space+Grotesk:wght@500;600&family=JetBrains+Mono:wght@400;500&display=swap">')
    parts.append(f"<style>{STYLE}</style><div class=\"page\">")
    parts.append('<section><span class="eyebrow">Mac to iPhone screen streaming</span><h1>PixelStream bake-off</h1>'
                 '<p class="lede">A desktop is mostly text and interface graphics. The hybrid codec sends that content as exact pixels, moves it with '
                 'copy operations when it scrolls, and gives the hardware video encoder only what behaves like film. This page compares it with '
                 'video-only streaming on nine scripted desktop interactions over an emulated link.</p></section>')

    tiles = [
        (f'{at("typing", "hybrid", "usedKbps"):.0f} kbit/s', f'to type with exact text. Video 4:4:4 needs {at("typing", "video444", "usedKbps"):.0f} kbit/s and is never exact.'),
        (f'{at("typing", "hybrid", "fidelityExact") * 100:.0f} %', f'of all pixels are bit-exact while typing. Video-only reaches {at("typing", "video444", "fidelityExact") * 100:.0f} %, and only where nothing ever changed.'),
    ]
    if live:
        tiles.append((live["exactChecks"], "exactness checks passed on an iPhone 11 Pro: the phone's hash of its exact tiles equals the Mac's."))
        tiles.append((live["lanLatency"], "median from encode to presented frame on the local network, for exact updates."))
    parts.append('<div class="tiles">' + "".join(f'<div class="tile"><b>{esc(b)}</b><span>{esc(s)}</span></div>' for b, s in tiles) + "</div>")

    parts.append(f'<section><h2>Picture fidelity at {focus / 1000:g} Mbit/s</h2>'
                 '<p>Fidelity is the PSNR of the phone picture against the Mac frame it was made from, averaged over the interaction and capped at 60 dB. '
                 'It leaves delay out. Exact text scores above 50 dB because only the wallpaper and photographs stay approximate.</p>'
                 f'<div class="chart">{legend(PIPELINES)}{dotplot(runs, focus, PIPELINES, lambda r: r["fidelityPSNR"], 20, 55, range(20, 56, 5), lambda v: f"{v:.0f} dB")}</div></section>')

    parts.append(f'<section><h2>Share of bit-exact pixels at {focus / 1000:g} Mbit/s</h2>'
                 '<p>About 40 % of this desktop is wallpaper, photographs and a translucent sidebar. Those stay video in every pipeline, so about 60 % is the ceiling here.</p>'
                 f'<div class="chart">{legend(PIPELINES)}{dotplot(runs, focus, PIPELINES, lambda r: r["fidelityExact"] * 100, 0, 100, range(0, 101, 20), lambda v: f"{v:.0f} %")}</div></section>')

    parts.append(f'<section><h2>Bitrate used when the link allows {top / 1000:g} Mbit/s</h2>'
                 '<p>The scale is logarithmic. With room to spare, the hybrid still sends only what changed.</p>'
                 f'<div class="chart">{legend(PIPELINES)}{dotplot(runs, top, PIPELINES, lambda r: max(r["usedKbps"], 5), 5, 20000, [10, 100, 1000, 10000], lambda v: f"{v:,.0f} kbit/s", log=True)}</div></section>')

    scroll = [find(runs, "scroll-code", p, focus) for p in PIPELINES]
    scroll = [r for r in scroll if r]
    if scroll:
        phases = [(10, 70, "wheel, 4 px a frame"), (70, 190, "flick, up to 96 px a frame"), (220, 270, "reverse, 33 px a frame")]
        parts.append(f'<section><h2>One scroll through source code at {focus / 1000:g} Mbit/s</h2>'
                     '<p>During the slow scroll the hybrid moves exact pixels and adds four new rows a frame. The flick exceeds the link, so it hands the region '
                     'to the video layer and takes it back when the scroll slows.</p>'
                     f'<div class="chart">{timeline(scroll, phases)}</div></section>')

    parts.append('<section><h2>Mean fidelity against link rate</h2><p>The mean over all nine interactions.</p>'
                 f'<div class="chart">{rates_chart(runs, PIPELINES, rates)}</div></section>')

    rows = []
    for workload in WORKLOADS:
        for pipeline in PIPELINES:
            run = find(runs, workload, pipeline, focus)
            if run:
                settle = "never" if run["settle45Ms"] < 0 else f'{run["settle45Ms"]:.0f} ms'
                rows.append([WORKLOADS[workload], NAMES[pipeline], f'{run["fidelityPSNR"]:.1f}', f'{run["fidelityPSNRp5"]:.1f}', f'{run["fidelityExact"] * 100:.0f}',
                             f'{run["usedKbps"]:.0f}', f'{run["latencyP50"]:.0f}', f'{run["latencyP95"]:.0f}', settle])
    parts.append(f'<details><summary>All runs at {focus / 1000:g} Mbit/s as a table</summary>'
                 + table(["Interaction", "Pipeline", "Fidelity dB", "5th pct dB", "Exact %", "kbit/s", "Delay p50 ms", "Delay p95 ms", "To 45 dB"], rows, numeric_from=2) + "</details>")

    if ablation:
        rows = []
        covered = {r["workload"] for r in ablation}
        for pipeline in ["hybrid"] + [p for p in dict.fromkeys(r["pipeline"] for r in ablation)]:
            source = runs if pipeline == "hybrid" else ablation
            selected = [r for r in source if r["pipeline"] == pipeline and r["kbps"] == focus and r["workload"] in covered]
            if selected:
                rows.append([NAMES.get(pipeline, pipeline), f'{mean(r["fidelityPSNR"] for r in selected):.1f}', f'{mean(r["fidelityExact"] for r in selected) * 100:.0f}',
                             f'{mean(r["usedKbps"] for r in selected):.0f}', f'{mean(r["latencyP95"] for r in selected):.0f}'])
        parts.append(f'<section><h2>What each mechanism contributes</h2><p>The hybrid with one mechanism removed, as means over six interactions at {focus / 1000:g} Mbit/s: typing, both scrolls, drag, menus and tab switches.</p>'
                     + table(["Variant", "Fidelity dB", "Exact %", "kbit/s", "Delay p95 ms"], rows) + "</section>")

    if live:
        parts.append('<section><h2>Live on an iPhone 11 Pro</h2><p>' + esc(live["intro"]) + "</p>"
                     + table(live["headers"], live["rows"]) + f'<p class="note">{esc(live["note"])}</p></section>')
        parts.append('<section><h2>What the platform does</h2><div class="facts">' + "".join(f"<div><b>{esc(t)}</b>{esc(d)}</div>" for t, d in live["facts"]) + "</div></section>")
        parts.append('<section><h2>Limits of this result</h2><ul>' + "".join(f"<li>{esc(item)}</li>" for item in live["limits"]) + "</ul></section>")
        parts.append('<section><h2>Run it</h2><pre>' + esc(live["commands"]) + "</pre></section>")

    parts.append('</div><div id="tip" hidden></div>')
    parts.append(f"<script>{SCRIPT}</script>")
    open(out_path, "w").write("".join(parts))


if __name__ == "__main__":
    main()
