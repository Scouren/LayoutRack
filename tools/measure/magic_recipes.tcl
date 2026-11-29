# Phase 2 prep: Magic's sky130 DRC on recipe_fixtures.py, written as "rule<TAB>llx lly urx ury" in nm, then "#end"
# (the format layoutrack.runs reads).
#   magic -dnull -noconsole -rcfile /dev/null -T $SKY/libs.tech/magic/sky130A.tech magic_recipes.tcl   (env FIX, OUT, EUCLID)
# sky130's default DRC style is drc(fast), which leaves out the cifmaxwidth/cifspacing
# rules of `variants (full)`; drc(full) has every rule, so that is what runs here.
gds read $env(FIX)
load top
select top cell
drc style drc(full)
drc style
if {$env(EUCLID) ne ""} { drc euclidean $env(EUCLID) }
set f [open $env(OUT) w]
puts $f "#euclidean [drc euclidean]"
drc check
drc catchup
# internal units to nm
set s [cif scale out]
puts $f "#scale $s"
foreach {why boxes} [drc listall why] {
    foreach b $boxes {
        puts $f "$why\t[expr {[lindex $b 0]*$s*1000}] [expr {[lindex $b 1]*$s*1000}] [expr {[lindex $b 2]*$s*1000}] [expr {[lindex $b 3]*$s*1000}]"
    }
}
puts $f "#end"
close $f
quit -noprompt
