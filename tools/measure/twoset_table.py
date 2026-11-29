"""twoset.sh's table: for each Magic rule, which KLayout forms flag exactly its cases."""
import json
import re
import sys
import xml.etree.ElementTree as ET

out = sys.argv[1]
cases = json.load(open(out + "/twoset_cases.json"))


def case_of(nums):
    x, y = sum(nums[0::2]) / len(nums[0::2]), sum(nums[1::2]) / len(nums[1::2])
    return next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")


magic = {}
for ln in open(out + "/magic.txt"):
    why, box = ln.rstrip("\n").split("\t")
    n = [float(v) for v in box.strip("{}").split()]
    magic.setdefault(why, {}).setdefault(case_of([n[0], n[1], n[2], n[3]]), set()).add(tuple(n))
kl = {}
for it in ET.parse(out + "/kl.lyrdb").getroot().iter("item"):
    cat = it.find("category").text.strip("'")
    nums = [float(v) for v in re.findall(r"-?\d+\.?\d*", it.find("values").find("value").text)]
    kl.setdefault(cat, {}).setdefault(case_of([v * 1000 for v in nums]), 0)
    kl[cat][case_of([v * 1000 for v in nums])] += 1
for rule in sorted(magic):
    pass
rules = sorted({c.split("|")[0] for c in kl})
for r in sorted(set(k.replace("_ok", "").replace("_ill", "") for k in magic) | set()):
    pass
for mr in sorted(set(magic) | {"r_a_b_ok", "r_a_ab_ok", "r_ac_bc_ok", "r_a_a_ok", "r_a_b_ill", "r_a_ab_ill", "r_ac_bc_ill", "r_a_a_ill", "r_a_e_ill", "r_ab_a_ok", "r_ab_a_ill"}):
    flagged = sorted(magic.get(mr, {}))
    base = mr.rsplit("_", 1)[0]
    print(f"\n{mr}: magic flags {flagged}")
    for cat in sorted(kl):
        if cat.split("|")[0] != base:
            continue
        got = sorted(kl[cat])
        print(f"   {cat.split('|')[1]:14} {'MATCH' if got == flagged else 'diff: +' + str(sorted(set(got) - set(flagged))) + ' -' + str(sorted(set(flagged) - set(got)))}")
