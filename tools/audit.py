"""Mutation audit (PLAN 7.2.3-4): run a deck pair on the mutation corpus, attribute markers
to mutants by region, and classify every (mutant, rule) both decks or one deck flagged.

    nix develop .#check -c python3 -I tools/audit.py PAIR OUT [CORPUS]

PAIR: `native` = sky130's Magic deck (drc(full), euclidean) vs sky130's KLayout deck
(sky130A_mr.drc, feol=1 beol=1); `translated` = the same Magic deck vs its translation by
lr.translate("magic", "klayout", ...) run with drc_variant=full. CORPUS (default OUT/corpus)
is built with tools/mutate.py when it has no cases.json. Writes OUT/PAIR/audit.tsv:
mutant, rule (Magic's id; KLayout ids through tools/rule_aliases/sky130A.tsv, an unmapped one
as `klayout:<id>`), count A, count B, kind:
  agree    both decks flag the rule there, every marker hitting one of the other's;
  coverage the rule exists in one deck only;
  semantic the same rule, different markers.
Exit 1 when a semantic row has no class in tools/audit-baseline.tsv (each new class is printed:
rule, mutation kind, count, an example), 2 when a run failed.
"""
import collections
import concurrent.futures
import json
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "python"))
import layoutrack as lr  # noqa: E402
from layoutrack import runs  # noqa: E402

SKY = os.path.join(os.environ.get("PDK_ROOT", os.path.expanduser("~/.volare")), "sky130A", "libs.tech")
MAGIC_TECH = os.path.join(SKY, "magic", "sky130A.tech")
KLAYOUT_DRC = os.path.join(SKY, "klayout", "drc", "sky130A_mr.drc")
ALIASES = os.path.join(HERE, "rule_aliases", "sky130A.tsv")
BASELINE = os.path.join(HERE, "audit-baseline.tsv")
MAGIC_EXTRA = {"style": "drc(full)", "euclidean": True}
TOLERANCE = 200  # nm. PLAN 7.3 says 1 grid; Magic boxes the tiles of a violation, up to the rule distance (li.3: 170) from the edges KLayout reports


def aliases(path=ALIASES):
    """klayout id -> magic id."""
    rows = [ln.split("\t") for ln in open(path, encoding="utf-8") if ln.strip() and not ln.startswith("#")]
    return {k: m for m, k, _ in rows}


def baseline(path=BASELINE):
    """(pair, rule, mutation kind, kind) of every explained disagreement class; mutation may be `*`."""
    rows = [ln.rstrip("\n").split("\t") for ln in open(path, encoding="utf-8") if ln.strip() and not ln.startswith("#")]
    return {tuple(r[:4]) for r in rows}


def uncovered(pair, rows, known):
    """The semantic rows no baseline class explains."""
    return [r for r in rows if r[4] == "semantic"
            and not {(pair, r[1], r[0].rsplit(".", 1)[-1], "semantic"), (pair, r[1], "*", "semantic")} & known]


def output_ids(deck_text):
    """Rule ids a KLayout deck can output (its `.output("id", ...)` calls)."""
    return set(re.findall(r"""\.output\(\s*["']([^"']+)["']""", deck_text))


def magic_ids():
    rules, _ = lr.read_file("magic", MAGIC_TECH)
    return {c.id for c in rules.checks if "full" in dict(c.condition).get("drc_variant", ("full",))}


def deck_b(pair, out):
    """(deck path, -rd extra, klayout id -> magic id), or None when the deck cannot be made yet."""
    if pair == "native":
        return KLAYOUT_DRC, {"feol": 1, "beol": 1}, aliases()
    rc = os.path.join(os.path.dirname(MAGIC_TECH), "sky130A.magicrc")  # says `drc euclidean on`
    try:
        text, report = lr.translate("magic", "klayout", open(MAGIC_TECH, encoding="utf-8").read(),
                                    rc=open(rc, encoding="utf-8", errors="replace").read(), switches={"drc_variant": "full"})
    except NotImplementedError:
        return None
    except ValueError as e:  # a _core built before the KLayout writer: "unknown dialect 'klayout'"
        if "unknown dialect" not in str(e):
            raise
        return None
    path = os.path.join(out, "translated.drc")
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    return path, {"drc_variant": "full"}, {i: i for i in output_ids(text)}


def attribute(markers, cases, batch):
    """mutant -> markers whose centre lies in its region ("?" for none)."""
    got = collections.defaultdict(list)
    for m in markers:
        x, y = (m.box[0] + m.box[2]) / 2, (m.box[1] + m.box[3]) / 2
        mid = next((k for k, c in cases.items() if c["batch"] == batch
                    and c["region"][0] <= x <= c["region"][2] and c["region"][1] <= y <= c["region"][3]), "?")
        got[mid].append(m)
    return got


def classify(a, b, in_a, in_b):
    """a, b: one mutant's markers of one rule (b already renamed). Returns the kind."""
    if not (in_a and in_b):
        return "coverage"
    ra, rb = (runs.Results(t, "drc", not ms, tuple(ms), (), None, "") for t, ms in (("magic", a), ("klayout", b)))
    return "agree" if runs.compare(ra, rb, tolerance_nm=TOLERANCE).agree else "semantic"


def audit(cases, found_a, found_b, ids_a, ids_b, rmap):
    """Rows (mutant, rule, n_a, n_b, kind). found_*: batch -> markers; ids_b and rmap in B's ids."""
    named_b = {i: rmap.get(i, f"klayout:{i}") for i in ids_b}
    in_b = set(named_b.values())
    rows = []
    for batch in sorted(found_a):
        at = attribute(found_a[batch], cases, batch)
        bt = attribute([m._replace(rule=named_b.get(m.rule, f"klayout:{m.rule}")) for m in found_b[batch]], cases, batch)
        for mid in sorted(set(at) | set(bt)):
            by_a, by_b = collections.defaultdict(list), collections.defaultdict(list)
            for m in at.get(mid, []):
                by_a[m.rule].append(m)
            for m in bt.get(mid, []):
                by_b[m.rule].append(m)
            for rule in sorted(set(by_a) | set(by_b)):
                rows.append((mid, rule, len(by_a[rule]), len(by_b[rule]),
                             classify(by_a[rule], by_b[rule], rule in ids_a, rule in in_b)))
    return rows


def main(pair, out, corpus=None):
    t0 = time.time()
    out = os.path.abspath(out)
    corpus = os.path.abspath(corpus or os.path.join(out, "corpus"))
    if not os.path.exists(os.path.join(corpus, "cases.json")):
        subprocess.run(["klayout", "-b", "-r", os.path.join(HERE, "mutate.py"), "-rd", f"out={corpus}"], check=True)
    cases = json.load(open(os.path.join(corpus, "cases.json")))
    os.makedirs(os.path.join(out, pair), exist_ok=True)
    b = deck_b(pair, os.path.join(out, pair))
    if b is None:
        print(f"{pair}: waits on phase 2 (lr.translate('magic', 'klayout') is not implemented)")
        return 0
    deck, extra, rmap = b
    batches = sorted({c["batch"] for c in cases.values()})
    jobs = {}
    for n in batches:
        gds, w = os.path.join(corpus, f"batch_{n:02d}.gds"), os.path.join(out, pair, f"b{n:02d}")
        jobs[n, "a"] = runs.job("magic", "drc", MAGIC_TECH, layout=gds, top="top", workdir=w + "/magic", extra=MAGIC_EXTRA)
        jobs[n, "b"] = runs.job("klayout", "drc", deck, layout=gds, top="top", workdir=w + "/klayout", extra=extra)
    with concurrent.futures.ThreadPoolExecutor(max(1, (os.cpu_count() or 4) // 2)) as pool:
        list(pool.map(runs.run, jobs.values()))
    res = {k: runs.results(j) for k, j in jobs.items()}
    failed = [f"{k}: {r.log[:300]}" for k, r in res.items() if r.clean is None]
    if failed:
        print(f"{pair}: {len(failed)} runs failed\n" + "\n".join(failed), file=sys.stderr)
        return 2
    rows = audit(cases, {n: res[n, "a"].markers for n in batches}, {n: res[n, "b"].markers for n in batches},
                 magic_ids(), output_ids(open(deck, encoding="utf-8").read()), rmap)
    with open(os.path.join(out, pair, "audit.tsv"), "w") as f:
        f.write("mutant\trule\tmagic\tklayout\tkind\n")
        f.writelines("\t".join(map(str, r)) + "\n" for r in rows)
    kinds = collections.Counter(r[4] for r in rows)
    lost = sum(r[2] + r[3] for r in rows if r[0] == "?")
    print(f"{pair}: {len(cases)} cases, {len(batches)} batches, {time.time() - t0:.0f} s; rows {dict(kinds)}"
          + (f"; {lost} markers outside every region" if lost else "") + f"\n  {os.path.join(out, pair, 'audit.tsv')}")
    cov = collections.Counter(r[1] for r in rows if r[4] == "coverage")
    print("  coverage (one deck only, not failures): " + ", ".join(f"{k} {n}" for k, n in sorted(cov.items())))
    new = collections.defaultdict(list)  # (rule, mutation kind) -> mutant ids; the rows are in audit.tsv
    for r in uncovered(pair, rows, baseline()):
        new[r[1], r[0].rsplit(".", 1)[-1]].append(r[0])
    for (rule, kind), ids in sorted(new.items()):
        print(f"  NEW semantic: {rule}\t{kind}\t{len(ids)} mutants, e.g. {ids[0]}")
    return 1 if new else 0


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4) or sys.argv[1] not in ("native", "translated"):
        sys.exit(__doc__)
    sys.exit(main(*sys.argv[1:]))
