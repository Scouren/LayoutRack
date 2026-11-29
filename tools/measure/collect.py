"""Phase 0: KLayout and Magic on tools/fixtures.py's cases through layoutrack.runs
(job, run, results), plus an optional Calibre ASCII RDB, as one table.

    python3 -I tools/measure/collect.py OUT [CAL.rdb]   # OUT holds fixtures.gds, cases.json

Prints a TSV: case, then one column per tool:rule with the marker count.
"""
import json
import os
import sys

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", "..", "python"))
from layoutrack import runs  # noqa: E402

SKY = os.path.join(os.environ.get("PDK_ROOT", os.path.expanduser("~/.volare")), "sky130A", "libs.tech")
MAGIC_TECH = os.path.join(SKY, "magic", "sky130A.tech")


def plans(out):
    gds = os.path.join(out, "fixtures.gds")
    job = lambda name, *a, **kw: (name, runs.job(*a, layout=gds, top="top", workdir=os.path.join(out, name), **kw))  # noqa: E731
    return [
        job("kl", "klayout", "drc", os.path.join(here, "klayout_variants.drc")),
        job("kl.sky", "klayout", "drc", os.path.join(SKY, "klayout", "drc", "sky130A_mr.drc"), extra={"beol": 1, "feol": 0}),
        job("magic", "magic", "drc", MAGIC_TECH),
        job("magic.euclid", "magic", "drc", MAGIC_TECH, extra={"euclidean": True}),
    ]


def main(out, cal=None):
    out = os.path.abspath(out)
    cases = json.load(open(os.path.join(out, "cases.json")))
    found = []
    for name, j in plans(out):
        runs.run(j)
        found.append((name, runs.results(j)))
    if cal:
        found.append(("cal", runs.results(runs.Job("calibre", "drc", (), out, {}, {}, {"report": cal}))))
    counts = {}  # (column, case) -> n
    columns = []
    for name, r in found:
        if r.clean is None:
            print(f"{name}: {r.log.splitlines()[0]}", file=sys.stderr)
        for m in r.markers:
            col = f"{name}:{m.rule}"
            if col not in columns:
                columns.append(col)
            x, y = (m.box[0] + m.box[2]) / 2, (m.box[1] + m.box[3]) / 2
            case = next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")
            counts[col, case] = counts.get((col, case), 0) + 1
    print("case\t" + "\t".join(columns))
    for case in list(cases) + ["?"]:
        row = [str(counts.get((c, case), "")) for c in columns]
        if case != "?" or any(row):
            print(case + "\t" + "\t".join(row))


if __name__ == "__main__":
    main(*sys.argv[1:])
