# ============================================================
# run_b_queries.tcl
#
# Usage inside Innovus after loading stage-B DB:
#
#   set QUERY_CSV queries.csv
#   set OUT_DIR b_query_out
#   set CHECK_TYPE setup
#   set PATH_TYPE full_clock
#   set MAX_PATHS 3
#   set STOP_ON_FIRST 1
#   set DUMP_REPORT 1
#   source run_b_queries.tcl
#
# If your version supports -path_type full_clock, you may use:
#   set PATH_TYPE full_clock
# ============================================================

if {![info exists QUERY_CSV]}     { set QUERY_CSV "queries.csv" }
if {![info exists OUT_DIR]}       { set OUT_DIR "b_query_out" }
if {![info exists CHECK_TYPE]}    { set CHECK_TYPE "setup" }
if {![info exists PATH_TYPE]}     { set PATH_TYPE "full_clock" }
if {![info exists MAX_PATHS]}     { set MAX_PATHS 3 }
if {![info exists STOP_ON_FIRST]} { set STOP_ON_FIRST 1 }
if {![info exists DUMP_REPORT]}   { set DUMP_REPORT 1 }

file mkdir $OUT_DIR

set MATCH_CSV [file join $OUT_DIR "b_match_raw.csv"]
set POINT_CSV [file join $OUT_DIR "b_point_raw.csv"]

# Optional but recommended.
catch {
    set report_timing_format {
        timing_point
        cell
        arc
        fanout
        load
        slew
        delay
        incr_delay
        arrival
        pin_location
    }
}

proc csv_quote {s} {
    set s [string map [list "\"" "\"\""] $s]
    return "\"$s\""
}

proc csv_puts {fh fields} {
    set out {}
    foreach f $fields {
        lappend out [csv_quote $f]
    }
    puts $fh [join $out ","]
}

proc csv_split {line} {
    set res {}
    set cur ""
    set inq 0
    set len [string length $line]

    for {set i 0} {$i < $len} {incr i} {
        set ch [string index $line $i]

        if {$inq} {
            if {$ch eq "\""} {
                if {$i + 1 < $len && [string index $line [expr {$i + 1}]] eq "\""} {
                    append cur "\""
                    incr i
                } else {
                    set inq 0
                }
            } else {
                append cur $ch
            }
        } else {
            if {$ch eq ","} {
                lappend res $cur
                set cur ""
            } elseif {$ch eq "\""} {
                set inq 1
            } else {
                append cur $ch
            }
        }
    }

    lappend res $cur
    return $res
}

proc read_queries {file} {
    set fh [open $file r]
    if {[gets $fh header_line] < 0} {
        close $fh
        error "Empty query file: $file"
    }

    set header_line [string trimright $header_line "\r"]
    set header [csv_split $header_line]
    set rows {}

    while {[gets $fh line] >= 0} {
        set line [string trimright $line "\r"]
        if {[string trim $line] eq ""} {
            continue
        }

        set vals [csv_split $line]
        set row [dict create]

        for {set i 0} {$i < [llength $header]} {incr i} {
            dict set row [lindex $header $i] [lindex $vals $i]
        }

        lappend rows $row
    }

    close $fh
    return $rows
}

proc coll_size {c} {
    if {$c eq ""} {
        return 0
    }
    if {[catch {sizeof_collection $c} n]} {
        return 0
    }
    return $n
}

proc escape_coll_pattern {s} {
    # Try an escaped variant for bus names and glob-sensitive characters.
    return [string map [list "\\" "\\\\" {[} {\[} {]} {\]} "*" {\*} "?" {\?}] $s]
}

array set ::RESOLVE_CACHE {}

proc resolve_obj {name role} {
    global RESOLVE_CACHE

    set name [string trim $name]
    if {$name eq ""} {
        return ""
    }

    set key "$role|$name"
    if {[info exists RESOLVE_CACHE($key)]} {
        return $RESOLVE_CACHE($key)
    }

    if {$role eq "through"} {
        set getters {get_pins get_ports}
    } else {
        # For -from/-to, allow pins, ports, cells, clocks.
        set getters {get_pins get_ports get_cells get_clocks}
    }

    set patterns [list $name [escape_coll_pattern $name]]

    foreach getter $getters {
        foreach pat $patterns {
            # Exact-style attempt.
            set cmd [list $getter -quiet $pat]
            if {![catch {set col [{*}$cmd]} err]} {
                if {[coll_size $col] > 0} {
                    set RESOLVE_CACHE($key) $col
                    return $col
                }
            }

            # Hierarchical attempt for tools supporting -hierarchical.
            if {$getter eq "get_pins" || $getter eq "get_cells"} {
                set cmd [list $getter -quiet -hierarchical $pat]
                if {![catch {set col [{*}$cmd]} err]} {
                    if {[coll_size $col] > 0} {
                        set RESOLVE_CACHE($key) $col
                        return $col
                    }
                }
            }
        }
    }

    set RESOLVE_CACHE($key) ""
    return ""
}

proc safe_attr {obj attrs} {
    foreach a $attrs {
        if {![catch {set v [get_attribute $obj $a]} err]} {
            return $v
        }
    }
    return ""
}

proc obj_name {obj} {
    if {$obj eq ""} {
        return ""
    }

    foreach a {full_name hierarchical_name name} {
        if {![catch {set v [get_attribute $obj $a]} err]} {
            if {$v ne ""} {
                return $v
            }
        }
    }

    return $obj
}

proc dump_timing_points {path pid attempt cand point_fh} {
    set pts [safe_attr $path {timing_points points path_points}]
    if {[coll_size $pts] <= 0} {
        return
    }

    set i 0
    foreach_in_collection tp $pts {
        set pin_obj [safe_attr $tp {pin object timing_point point}]
        set pname [obj_name $pin_obj]

        if {$pname eq ""} {
            set pname [safe_attr $tp {name point_name}]
        }

        set trans [safe_attr $tp {transition edge}]
        set incr  [safe_attr $tp {incr_delay incremental_delay delay}]
        set arr   [safe_attr $tp {arrival arrival_time}]
        set cell  [safe_attr $tp {cell inst instance}]

        csv_puts $point_fh [list \
            $pid \
            $attempt \
            $cand \
            $i \
            $pname \
            $trans \
            $incr \
            $arr \
            [obj_name $cell] \
        ]

        incr i
    }
}

proc run_one_query {row match_fh point_fh} {
    global OUT_DIR CHECK_TYPE PATH_TYPE MAX_PATHS DUMP_REPORT

    set pid     [dict get $row PathId]
    set attempt [dict get $row AttemptId]
    set level   [dict get $row Level]
    set sp      [dict get $row StartPoint]
    set ep      [dict get $row EndPoint]
    set thr_str [dict get $row ThroughList]
    set min_res [dict get $row MinResolvedThrough]
    set reason  [dict get $row Reason]

    set from_obj ""
    set to_obj ""

    if {$sp ne ""} {
        set from_obj [resolve_obj $sp endpoint]
    }

    if {$ep ne ""} {
        set to_obj [resolve_obj $ep endpoint]
    }

    set through_objs {}
    set resolved_through {}
    set missing_through {}

    foreach t [split $thr_str ";"] {
        set t [string trim $t]
        if {$t eq ""} {
            continue
        }

        set obj [resolve_obj $t through]
        if {[coll_size $obj] > 0} {
            lappend through_objs $obj
            lappend resolved_through $t
        } else {
            lappend missing_through $t
        }
    }

    if {[llength $resolved_through] < $min_res} {
        csv_puts $match_fh [list \
            $pid $attempt $level 0 "SKIP_NOT_ENOUGH_ANCHORS" "" "" "" \
            [join $resolved_through ";"] \
            [join $missing_through ";"] \
            [llength $resolved_through] \
            "" \
            "reason=$reason" \
        ]
        return 0
    }

    set cmd_base [list report_timing]

    if {$CHECK_TYPE ne ""} {
        lappend cmd_base -check_type $CHECK_TYPE
    }

    if {$PATH_TYPE ne ""} {
        lappend cmd_base -path_type $PATH_TYPE
    }

    lappend cmd_base -max_paths $MAX_PATHS

    if {[coll_size $from_obj] > 0} {
        lappend cmd_base -from $from_obj
    }

    if {[coll_size $to_obj] > 0} {
        lappend cmd_base -to $to_obj
    }

    foreach obj $through_objs {
        lappend cmd_base -through $obj
    }

    set cmd_coll $cmd_base
    lappend cmd_coll -collection

    if {[catch {set paths [{*}$cmd_coll]} err]} {
        csv_puts $match_fh [list \
            $pid $attempt $level 0 "ERROR" "" "" "" \
            [join $resolved_through ";"] \
            [join $missing_through ";"] \
            [llength $resolved_through] \
            "" \
            $err \
        ]
        return 0
    }

    if {[coll_size $paths] <= 0} {
        csv_puts $match_fh [list \
            $pid $attempt $level 0 "NO_PATH" "" "" "" \
            [join $resolved_through ";"] \
            [join $missing_through ";"] \
            [llength $resolved_through] \
            "" \
            "reason=$reason" \
        ]
        return 0
    }

    set report_file ""
    if {$DUMP_REPORT} {
        set report_file [file join $OUT_DIR [format "%s_%s.rpt" $pid $attempt]]
        if {[catch {redirect -file $report_file { {*}$cmd_base }} rerr]} {
            set report_file "redirect_failed:$rerr"
        }
    }

    set cand 0
    foreach_in_collection p $paths {
        incr cand

        set slack [safe_attr $p {slack path_slack}]
        set bsp   [obj_name [safe_attr $p {startpoint start_point launching_point}]]
        set bep   [obj_name [safe_attr $p {endpoint end_point capturing_point}]]

        csv_puts $match_fh [list \
            $pid \
            $attempt \
            $level \
            $cand \
            "OK" \
            $slack \
            $bsp \
            $bep \
            [join $resolved_through ";"] \
            [join $missing_through ";"] \
            [llength $resolved_through] \
            $report_file \
            "reason=$reason" \
        ]

        dump_timing_points $p $pid $attempt $cand $point_fh

        if {$cand >= $MAX_PATHS} {
            break
        }
    }

    return 1
}

# Main
set rows [read_queries $QUERY_CSV]

set mfh [open $MATCH_CSV w]
csv_puts $mfh {
    PathId
    AttemptId
    Level
    CandidateId
    Status
    SlackB
    StartpointB
    EndpointB
    ResolvedThrough
    MissingThrough
    ResolvedThroughCount
    ReportFile
    Message
}

set pfh [open $POINT_CSV w]
csv_puts $pfh {
    PathId
    AttemptId
    CandidateId
    PointIndex
    PointName
    Transition
    IncrDelay
    Arrival
    Cell
}

set done [dict create]

foreach row $rows {
    set pid [dict get $row PathId]

    if {$STOP_ON_FIRST && [dict exists $done $pid]} {
        continue
    }

    set ok [run_one_query $row $mfh $pfh]

    if {$STOP_ON_FIRST && $ok} {
        dict set done $pid 1
    }
}

close $mfh
close $pfh

puts "\[INFO\] Wrote $MATCH_CSV"
puts "\[INFO\] Wrote $POINT_CSV"