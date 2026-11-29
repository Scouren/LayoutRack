# Phase 0: Magic's sky130 DRC on the fixtures, written as "rule<TAB>llx lly urx ury" in nm.
#   magic -dnull -noconsole -rcfile $SKY/libs.tech/magic/sky130A.magicrc magic_drc.tcl   (env FIX, OUT, EUCLID)
gds read $env(FIX)
load top
select top cell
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
close $f
quit -noprompt
