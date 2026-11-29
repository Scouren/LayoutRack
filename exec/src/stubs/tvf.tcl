# Calibre compile-time TVF as recording stubs. Runs in the master interpreter: the TVF file
# runs in a safe child, whose `tvf::` commands are child procs and aliases to procs here.
# Every piece of SVRF the file writes is a `svrf` row with the file:line that wrote it.
# Behaviour is LayoutRack's specification, measured on Calibre 2026.1 (verification.md 10).
#
# Inputs (set by tcl_host.c): ::lr::rd, key/value pairs: `arg` (the TVF argument), `version`,
# `argv` (one per word), `env:NAME`, `g:KEY` (the global-variable table); budget, time_ms.
# Rows: `svrf TEXT`, `assumed MSG`, `unknown MSG`, `unsupported MSG`, and last
# `globals KEY VALUE ...`, the table as the file left it.

# ponytail: the sandbox set-up below repeats stubs/netgen.tcl's; a shared prelude file
# would need tcl_host.c to take two.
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
    variable arg ""
    variable version ""
    variable argv {}
    variable env {}
    # Key: the Tcl list `name ?index ...?`.
    variable globals [dict create]
    # The open RULECHECK, its body's indentation, and `block_transcript`.
    variable rule ""
    variable indent "    "
    variable blocked 0
    # SETLAYER names (outside any RULECHECK, and all) as arrays, whose `array names` order
    # is the order Calibre answers `-getnames` in; and their expressions.
    variable names_global
    variable names_all
    array set names_global {}
    array set names_all {}
    variable exprs [dict create]
    # What has been recorded as assumed, once each.
    variable told [dict create]
    variable conflicts 0
}
::lr::setkid $::lr::kid
set k $::lr::kid
$k eval {namespace eval ::tvf {}; namespace eval ::lrack {}}
# Lines inside a RULECHECK body: `uplevel` of a body passed as an argument keeps its place.
interp debug $k -frame 1

proc ::lr::deny {cmd args} {
    ::lr::error denied "$cmd: refused by the sandbox"
    return -code error "denied by the sandbox: $cmd"
}
$k hide zlib
foreach c [$k hidden] {
    interp alias $k $c {} ::lr::deny $c
}
interp alias $k source {} ::lr::source
proc ::lr::file {sub args} {
    if {$sub in {join dirname tail extension rootname split}} {
        return [::file $sub {*}$args]
    }
    ::lr::deny "file $sub"
}
interp alias $k file {} ::lr::file

# Reading data files: `open name ?r?` through the include resolver, then `gets`, `read`, `eof`
# and `close` on the handle. The file is read whole into the child; any other mode, channel or
# `fconfigure`/`seek` is refused.
interp alias $k ::lrfs::deny {} ::lr::deny
interp alias $k ::lrfs::readfile {} ::lr::readfile
$k eval {
    namespace eval ::lrfs { variable n 0; variable data; variable pos; variable eof }
    proc ::lrfs::check {cmd ch} {
        if {![info exists ::lrfs::data($ch)]} { ::lrfs::deny "$cmd $ch" }
    }
    proc open {name {mode r} args} {
        if {$mode ne "r" || [llength $args]} { ::lrfs::deny "open $name $mode" }
        set d [::lrfs::readfile $name]
        set ch lrfile[incr ::lrfs::n]
        set ::lrfs::data($ch) $d
        set ::lrfs::pos($ch) 0
        set ::lrfs::eof($ch) 0
        return $ch
    }
    proc gets {ch args} {
        ::lrfs::check gets $ch
        set d $::lrfs::data($ch)
        set p $::lrfs::pos($ch)
        set len [string length $d]
        if {$p >= $len} {
            set ::lrfs::eof($ch) 1
            set line ""
            set got -1
        } else {
            set e [string first "\n" $d $p]
            if {$e < 0} { set e $len; set ::lrfs::eof($ch) 1 }
            set line [string range $d $p [expr {$e - 1}]]
            set ::lrfs::pos($ch) [expr {$e + 1}]
            set got [string length $line]
        }
        if {[llength $args] == 0} { return $line }
        upvar 1 [lindex $args 0] var
        set var $line
        return $got
    }
    proc read {args} {
        set trim 0
        if {[lindex $args 0] eq "-nonewline"} { set trim 1; set args [lrange $args 1 end] }
        lassign $args ch n
        ::lrfs::check read $ch
        set d $::lrfs::data($ch)
        set p $::lrfs::pos($ch)
        if {$n eq ""} {
            set out [string range $d $p end]
            set ::lrfs::pos($ch) [string length $d]
            set ::lrfs::eof($ch) 1
        } else {
            set out [string range $d $p [expr {$p + $n - 1}]]
            incr ::lrfs::pos($ch) [string length $out]
            if {[string length $out] < $n} { set ::lrfs::eof($ch) 1 }
        }
        if {$trim && [string index $out end] eq "\n"} { set out [string range $out 0 end-1] }
        return $out
    }
    proc eof {ch} {
        ::lrfs::check eof $ch
        return $::lrfs::eof($ch)
    }
    proc close {ch} {
        ::lrfs::check close $ch
        unset ::lrfs::data($ch) ::lrfs::pos($ch) ::lrfs::eof($ch)
        return
    }
}

foreach {key v} $::lr::rd {
    switch -glob -- $key {
        arg { set ::lr::arg $v }
        version { set ::lr::version $v }
        argv { lappend ::lr::argv $v }
        env:* { lappend ::lr::env [string range $key 4 end] $v }
        g:* { dict set ::lr::globals [string range $key 2 end] $v }
    }
}

# ---- what the file writes ----

proc ::lr::emit {text} {
    if {$::lr::blocked} return
    if {$::lr::rule ne ""} { set text $::lr::indent$text }
    ::lr::row svrf $text
}

# A statement's words joined by one space; an empty word writes nothing.
proc ::lr::words {args} {
    return [join [lsearch -all -inline -not -exact $args {}] " "]
}

proc ::lr::kw {kw args} {
    ::lr::emit [::lr::words $kw {*}$args]
    return ""
}

proc ::lr::tell {key msg} {
    if {![dict exists $::lr::told $key]} {
        dict set ::lr::told $key 1
        ::lr::row assumed $msg
    }
}

# The statement families: `tvf::KW words` writes `KW words`; most have a lower-case twin.
foreach kw {
    ATTACH CAPACITANCE CONNECT COPY DEVICE DFM DISCONNECT DRC ERC EXCLUDE EXPAND FLAG FLATTEN
    FRACTURE GROUP HCELL INCLUDE INDUCTANCE LABEL LAYER LAYOUT LITHO LVS MASK MDP MDPMERGE
    MDPSTAT MDPVERIFY PARASITIC PERC PEX POLYGON PORT PRECISION PUSH RESISTANCE RESOLUTION
    SCONNECT SNAP SOURCE TEXT TITLE TRACE TVF UNIT VARIABLE VIRTUAL
} {
    interp alias $k ::tvf::$kw {} ::lr::kw $kw
    if {$kw ni {SOURCE TRACE UNIT VARIABLE}} {
        interp alias $k ::tvf::[string tolower $kw] {} ::lr::kw $kw
    }
}

# `SVRF ERROR|MESSAGE|VERSION text` writes the text quoted; any other `tvf::SVRF` is the old
# way to write raw SVRF.
proc ::lr::svrf {args} {
    set head [string toupper [lindex $args 0]]
    if {$head in {ERROR MESSAGE VERSION}} {
        ::lr::emit "SVRF $head \"[join [lrange $args 1 end] { }]\""
        return ""
    }
    ::lr::tell svrf "tvf::SVRF [lindex $args 0]: written as raw SVRF (an old form)"
    ::lr::emit [::lr::words {*}$args]
    return ""
}
interp alias $k ::tvf::SVRF {} ::lr::svrf
interp alias $k ::tvf::svrf {} ::lr::svrf

proc ::lr::in_rule {cmd} {
    if {$::lr::rule eq ""} {
        return -code error "tvf::$cmd outside a RULECHECK"
    }
}

proc ::lr::rule_begin {name} {
    if {$::lr::rule ne ""} {
        return -code error "tvf::RULECHECK $name inside RULECHECK $::lr::rule"
    }
    ::lr::emit "$name \{"
    set ::lr::rule $name
}

proc ::lr::rule_end {failed} {
    set ::lr::rule ""
    if {!$failed} { ::lr::emit "\}" }
}

proc ::lr::outlayer {args} {
    ::lr::in_rule OUTLAYER
    ::lr::emit [::lr::words {*}$args]
    return ""
}

proc ::lr::comment {args} {
    ::lr::in_rule COMMENT
    ::lr::emit "@ [join $args { }]"
    return ""
}

proc ::lr::slashes {args} {
    ::lr::emit [string trimright "// [join $args { }]"]
    return ""
}

# `name = words`: writes it and returns the name. `-getnames -global|-local` and
# `name -getexpr` answer from what was written.
proc ::lr::setlayer {args} {
    lassign $args a b
    if {$a eq "-getnames"} {
        switch -- $b {
            -global { return [array names ::lr::names_global] }
            -local { return [array names ::lr::names_all] }
        }
        return -code error "tvf::SETLAYER -getnames: expected -global or -local"
    }
    if {$b eq "-getexpr"} {
        if {![dict exists $::lr::exprs $a]} {
            return -code error "tvf::SETLAYER $a -getexpr: no such layer"
        }
        return [dict get $::lr::exprs $a]
    }
    if {[llength $args] < 3 || $b ne "="} {
        return -code error "tvf::SETLAYER: expected name = expression"
    }
    set expr [::lr::words {*}[lrange $args 2 end]]
    ::lr::emit "$a = $expr"
    dict set ::lr::exprs $a $expr
    set ::lr::names_all($a) 1
    if {$::lr::rule eq ""} { set ::lr::names_global($a) 1 }
    return $a
}

proc ::lr::verbatim {args} {
    ::lr::emit [join $args { }]
    return ""
}

foreach {cmd target} {
    OUTLAYER outlayer @ comment COMMENT comment // slashes SETLAYER setlayer
    VERBATIM verbatim
} {
    interp alias $k ::tvf::$cmd {} ::lr::$target
    interp alias $k ::tvf::[string tolower $cmd] {} ::lr::$target
}
interp alias $k ::tvf::output_to_svrf {} ::lr::verbatim
interp alias $k ::tvf::echo_to_svrf_file {} ::lr::verbatim

# ---- output and transcript controls ----

proc ::lr::noop {args} { return "" }
foreach c {echo_svrf do_echo_svrf insert_tvf_line_info set_traceback_line} {
    interp alias $k ::tvf::$c {} ::lr::noop
}
# The header Calibre writes in place of its own; LayoutRack writes no header of its own.
interp alias $k ::tvf::set_disclaimer {} ::lr::verbatim
proc ::lr::block {on} {
    set ::lr::blocked $on
    return ""
}
interp alias $k ::tvf::block_transcript {} ::lr::block 1
interp alias $k ::tvf::unblock_transcript {} ::lr::block 0
proc ::lr::is_blocked {} { return $::lr::blocked }
interp alias $k ::tvf::is_transcript_blocked {} ::lr::is_blocked
proc ::lr::indentation {s} {
    set ::lr::indent $s
    return ""
}
interp alias $k ::tvf::set_rule_check_indentation {} ::lr::indentation

# `#IFDEF` guards for each name, then a VARIABLE that fails to compile unless exactly one
# of the names is defined.
proc ::lr::conflict {args} {
    set group ""
    if {[set i [lsearch -exact $args -group]] >= 0} {
        set group [lindex $args $i+1]
        set args [lreplace $args $i $i+1]
    }
    set n [incr ::lr::conflicts]
    set none NO_TECHNOLOGY_IS_SET_${n}_$group
    if {$group eq ""} {
        set group CONTROL_VARIABLE_$n
        set none NO_TECHNOLOGY_IS_SET_$n
    }
    foreach name $args {
        ::lr::emit "#ifdef $name"
        ::lr::emit "VARIABLE $group \"$name\""
        ::lr::emit "#endif"
    }
    ::lr::emit "VARIABLE $none $group"
    return ""
}
interp alias $k ::tvf::switch_conflict_check {} ::lr::conflict

# ---- inputs: the TVF argument, the version, globals between files ----

proc ::lr::get_arg {} {
    ::lr::tell arg "tvf::get_tvf_arg answered '$::lr::arg'"
    return $::lr::arg
}
interp alias $k ::tvf::get_tvf_arg {} ::lr::get_arg
proc ::lr::get_version {} {
    ::lr::tell version "tvf::get_calibre_version answered '$::lr::version'"
    return $::lr::version
}
interp alias $k ::tvf::get_calibre_version {} ::lr::get_version

# `name ?index ...?` or `name(i, j)`: the key as a list.
proc ::lr::gkey {name args} {
    if {[regexp {^([^(]+)\((.*)\)$} $name -> base idx]} {
        set name $base
        set args [concat [lmap i [split $idx ,] {string trim $i}] $args]
    }
    return [list $name {*}$args]
}
proc ::lr::gset {args} {
    if {[llength $args] < 2} {
        return -code error "tvf::set_global_variable: expected name ?index ...? value"
    }
    dict set ::lr::globals [::lr::gkey {*}[lrange $args 0 end-1]] [lindex $args end]
    return [lindex $args end]
}
proc ::lr::gget {args} {
    set key [::lr::gkey {*}$args]
    if {![dict exists $::lr::globals $key]} {
        return -code error "tvf::get_global_variable: no global variable $key"
    }
    return [dict get $::lr::globals $key]
}
proc ::lr::gexists {args} { return [dict exists $::lr::globals [::lr::gkey {*}$args]] }
proc ::lr::gunset {args} {
    dict unset ::lr::globals [::lr::gkey {*}$args]
    return ""
}
foreach {cmd p} {set gset get gget exists gexists unset gunset} {
    interp alias $k ::tvf::${cmd}_global_variable {} ::lr::$p
}

# ---- what the file cannot do here ----

# Commands that run only while a check runs, against layout data.
proc ::lr::runtime {cmd args} {
    ::lr::row unsupported "tvf::$cmd runs only inside a TVF FUNCTION, while the check runs"
    return -code error "invalid command name \"::tvf::$cmd\""
}
foreach c {
    svrf_var sys_var GET_LAYER_ARGS IS_LAYER_EMPTY GET_LAYER_EXTENT GET_LAYER_NAME
    DELETE_LAYER ERROR print_call_stack epilog
} {
    interp alias $k ::tvf::$c {} ::lr::runtime $c
}

proc ::lr::unknown {cmd args} {
    if {[string match tvf::* [string trimleft $cmd :]]} {
        ::lr::row unknown "unknown TVF command $cmd"
    }
    return -code error "invalid command name \"$cmd\""
}

proc ::lr::readvar {name index op} {
    set var [expr {$index eq "" ? $name : "$name\($index\)"}]
    set have [$::lr::kid eval [list info exists ::$var]]
    set value [expr {$have ? [$::lr::kid eval [list set ::$var]] : ""}]
    ::lr::tell $var [expr {$have ? "$var read: answered '$value'" : "$var read: not set"}]
}

# ---- the child: procs that need its scope, then the run ----

interp alias $k ::lrack::unknown {} ::lr::unknown
interp alias $k ::lrack::rule_begin {} ::lr::rule_begin
interp alias $k ::lrack::rule_end {} ::lr::rule_end
interp alias $k ::lrack::readvar {} ::lr::readvar
interp alias $k ::lrack::tell {} ::lr::tell
$k eval [list array set ::env $::lr::env]
$k eval [list set ::calibre_argv $::lr::argv]
$k eval [list set ::calibre_argc [llength $::lr::argv]]
$k eval {
    set ::calibre_argv0 calibre
    foreach v {env calibre_argv calibre_argc calibre_argv0} {
        trace add variable ::$v read ::lrack::readvar
    }
    unset v
    namespace unknown ::lrack::unknown
    namespace eval ::tvf {
        namespace export *
        namespace unknown ::lrack::unknown
        # The body runs in the caller's scope; an error leaves the block unclosed.
        proc RULECHECK {name body} {
            ::lrack::rule_begin $name
            set code [catch {uplevel 1 $body} res opts]
            ::lrack::rule_end [expr {$code == 1}]
            if {$code == 1} {
                return -code error -errorinfo [dict get $opts -errorinfo] $res
            }
            return ""
        }
        proc run_as_encrypted {body args} {
            ::lrack::tell encrypted "tvf::run_as_encrypted: its SVRF is written in the clear"
            uplevel 1 $body
        }
        proc rulecheck {name body} { uplevel 1 [list ::tvf::RULECHECK $name $body] }
    }
}

proc ::lr::over {what} {
    if {!$::lr::over} {
        set ::lr::over 1
        ::lr::error budget "$what budget exhausted"
    }
}
interp limit $k commands -value $::lr::budget -command {::lr::over command}
set t [expr {[clock milliseconds] + $::lr::time_ms}]
interp limit $k time -seconds [expr {$t / 1000}] -milliseconds [expr {$t % 1000}] \
    -command {::lr::over time}

::lr::source
::lr::row globals {*}$::lr::globals
