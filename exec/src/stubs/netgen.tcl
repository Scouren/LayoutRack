# Netgen setup commands as recording stubs. Runs in the master interpreter: the deck runs
# in a safe child, and every child command that reaches outside is an alias to a proc here.
# Inputs (set by tcl_host.c): ::lr::deck_text cells rd symbolic cells_regexp blackbox
# budget time_ms. Ported from the measurement session's prototype (verification.md 3).

# The script library is embedded (no install path exists): `source` in the master serves
# only those files, so init.tcl's auto-loading works and nothing reads the disk.
set tcl_library /lrack-embedded/tcl8.6
proc source {args} {
    set path [lindex $args end]
    if {[file dirname $path] ne $::tcl_library} {
        return -code error "denied by the sandbox: source $path"
    }
    uplevel 1 [::lr::lib [file tail $path]]
}
uplevel #0 [::lr::lib init.tcl]

namespace eval ::lr {
    variable kid [interp create -safe]
    variable over 0
}
::lr::setkid $::lr::kid

# Every command a safe interpreter hides (exec, open, socket, file, cd, ...) is refused
# with a `denied` row; zlib too, since it allocates outside the memory cap.
proc ::lr::deny {cmd args} {
    ::lr::error denied "$cmd: refused by the sandbox"
    return -code error "denied by the sandbox: $cmd"
}
$::lr::kid hide zlib
foreach c [$::lr::kid hidden] {
    interp alias $::lr::kid $c {} ::lr::deny $c
}
interp alias $::lr::kid source {} ::lr::source

# `file` keeps its path arithmetic.
proc ::lr::file {sub args} {
    if {$sub in {join dirname tail extension rootname split}} {
        return [::file $sub {*}$args]
    }
    ::lr::deny "file $sub"
}
interp alias $::lr::kid file {} ::lr::file

# Recording stubs. Any command the child does not know records a row too (Netgen has many).
foreach c {permute property equate ignore format lvs puts} {
    interp alias $::lr::kid $c {} ::lr::row $c
}
interp alias $::lr::kid unknown {} ::lr::row

# `model blackbox` asks Netgen's state: a decision the caller answers (Options.blackbox).
proc ::lr::model {args} {
    ::lr::row model {*}$args
    if {$args eq "blackbox"} {
        return $::lr::blackbox
    }
    return [expr {$::lr::blackbox ? "blackbox" : ""}]
}
interp alias $::lr::kid model {} ::lr::model

# The design's cells: the caller's list, names matching cells_regexp in the deck, and one
# symbolic cell standing for every other cell.
if {$::lr::cells_regexp ne ""} {
    lappend ::lr::cells {*}[lsort -unique [regexp -all -inline $::lr::cells_regexp $::lr::deck_text]]
}
lappend ::lr::cells $::lr::symbolic
proc ::lr::cells {args} {
    return $::lr::cells
}
interp alias $::lr::kid cells {} ::lr::cells

# `regexp` on the symbolic cell is a pattern rule: recorded as a decision and taken, with
# every match variable set to the symbolic cell.
$::lr::kid hide regexp
proc ::lr::regexp {args} {
    set a [lsearch -all -inline -not -glob $args -*]
    if {[lindex $a 1] eq $::lr::symbolic} {
        ::lr::decision regexp [lindex $a 0] [lindex $a 1]
        foreach v [lrange $a 2 end] {
            $::lr::kid eval [list set $v $::lr::symbolic]
        }
        return 1
    }
    return [$::lr::kid invokehidden regexp {*}$args]
}
interp alias $::lr::kid regexp {} ::lr::regexp

# Switches, as the child's globals.
foreach {k v} $::lr::rd {
    $::lr::kid eval [list set ::$k $v]
}

# Budget: commands, and wall time (an empty `while 1 {}` runs no commands).
proc ::lr::over {what} {
    if {!$::lr::over} {
        set ::lr::over 1
        ::lr::error budget "$what budget exhausted"
    }
}
interp limit $::lr::kid commands -value $::lr::budget -command {::lr::over command}
set t [expr {[clock milliseconds] + $::lr::time_ms}]
interp limit $::lr::kid time -seconds [expr {$t / 1000}] -milliseconds [expr {$t % 1000}] \
    -command {::lr::over time}

::lr::source
