# LayoutRack

LayoutRack translates physical-verification rule decks (DRC, LVS, ERC) between
Magic, KLayout, Calibre SVRF, Netgen and technology LEF, through one canonical
rule set, and answers rule questions by layer role with the file and line that
states each rule.

- [PDKs, layers and role queries](pdk.md): `lr.pdk(...)` and its queries.
- [What was measured](verification.md): each tool's behaviour on generated
  layouts, and every translation audit.
- [KLayout recipes for Magic rules](dev/klayout-recipes.md): how each Magic rule
  construct is written for KLayout, measured.
- [The plan](dev/PLAN.md): the design, the decisions and what is left.

Source, quick start and examples: [github.com/Scouren/LayoutRack](https://github.com/Scouren/LayoutRack).
