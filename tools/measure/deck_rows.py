"""Error rows left when LayoutRack reads the IHP and gf180 KLayout DRC decks (verification.md 13).

    PYTHONPATH=python python3 tools/measure/deck_rows.py

Prints, per deck, the checks read, the error rows by code and by the call they name."""
import collections
import os
import re
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../python"))
import layoutrack as lr  # noqa: E402

HOME = os.path.expanduser("~")
GF = os.path.join(os.environ.get("PDK_ROOT", HOME + "/.volare"), "gf180mcuD/libs.tech/klayout/drc/rule_decks")
IHP = os.path.join(HOME, "pdks/IHP-Open-PDK/ihp-sg13g2/libs.tech/klayout/tech/drc/ihp-sg13g2.drc")
RD = {"feol": "true", "beol": "true", "conn_drc": "true", "offgrid": "true", "run_mode": "flat",
      "metal_top": "11K", "metal_level": "5LM", "mim_option": "B"}


def report(name, rules, rows):
    errors = rows.errors
    by_call = collections.Counter()
    for e in errors:
        m = re.search(r"'([A-Za-z_?!]+)'", e.message)
        by_call[m.group(1) if m and "is not read" not in e.message else "(a rule that needs a call above)"] += 1
    print(f"{name}: {len(rules.checks)} checks, {len(errors)} error rows")
    for call, n in by_call.most_common(14):
        print(f"  {n:4d}  {call}")


def main():
    if os.path.isfile(IHP):
        rules, rows = lr.read_file("klayout", IHP)
        report("IHP ihp-sg13g2.drc", rules, rows)
    skip = ("antenna", "density", "main", "layers_def", "tail")
    names = sorted(f for f in os.listdir(GF) if f.endswith(".drc") and not any(s in f for s in skip)) if os.path.isdir(GF) else []
    if names:
        text = "# %include main.drc\n" + "".join(f"# %include {n}\n" for n in names) + "# %include tail.drc\n"
        rules, rows = lr.read("klayout", text, path=os.path.join(GF, "main.drc"), rd=RD)
        report("gf180mcuD main.drc", rules, rows)


main()
