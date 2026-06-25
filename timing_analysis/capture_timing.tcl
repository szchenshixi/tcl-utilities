# capture_timing.tcl
#
# Capture critical timing paths from Cadence Innovus and write two CSV files:
#
#   1. path_index.csv
#      One row per timing path.
#
#   2. path_info.csv
#      One row per timing point / hop.
#
# Intended usage inside Innovus:
#
#   source capture_timing.tcl
#   etp::capture_timing 1000 5 ./timing_A
#
# Optional path group:
#
#   etp::capture_timing 1000 5 ./timing_A reg2reg
#
# To omit -path_group completely:
#
#   etp::capture_timing 1000 5 ./timing_A ""
#
# Notes:
#   - No slack threshold filtering is applied.
#   - All paths returned by report_timing are written.
#   - Path comparison across versions is intentionally not performed here.
#   - This script only uses the Innovus APIs requested in the task:
#       report_timing -collection -max_paths -nworst -path_group
#       foreach_in_collection
#       sizeof_collection
#       index_collection
#       get_property
#       get_pins
#       get_cells -of_objects
#     This script does not use get_db/dbGet/etc.

namespace eval etp {
    variable script_version "1.0"
}

# -----------------------------------------------------------------------------
# Internal helper: validate positive integer arguments.
# -----------------------------------------------------------------------------
proc etp::_require_positive_integer {name value} {
    if {![string is integer -strict $value]} {
        error "$name must be a positive integer, got '$value'"
    }

    if {[expr {$value <= 0}]} {
        error "$name must be a positive integer, got '$value'"
    }
}

# -----------------------------------------------------------------------------
# Internal helper: escape one CSV field.
#
# This function always quotes fields. This is simple, robust, and pandas can
# read the resulting CSV without issue.
# -----------------------------------------------------------------------------
proc etp::_csv_field {value} {
    set s [string map [list "\"" "\"\""] $value]
    return "\"$s\""
}

# -----------------------------------------------------------------------------
# Internal helper: build one CSV line from a Tcl list of fields.
# -----------------------------------------------------------------------------
proc etp::_csv_line {fields} {
    set out_fields {}

    foreach field $fields {
        lappend out_fields [etp::_csv_field $field]
    }

    return [join $out_fields ","]
}

# -----------------------------------------------------------------------------
# Internal helper: safely get collection size.
#
# Returns:
#   >= 0 : collection size
#   -1   : not a valid collection handle for sizeof_collection
# -----------------------------------------------------------------------------
proc etp::_safe_collection_size {collection} {
    if {[catch {sizeof_collection $collection} n]} {
        return -1
    }

    return $n
}

# -----------------------------------------------------------------------------
# Internal helper: get hierarchical_name from a pin collection.
#
# Important:
#   get_property is only called on a collection object. If the input does not
#   look like a valid collection, this helper returns an empty string.
# -----------------------------------------------------------------------------
proc etp::_pin_hierarchical_name {pin_collection} {
    set n [etp::_safe_collection_size $pin_collection]

    if {$n < 0} {
        return ""
    }

    if {$n == 0} {
        return ""
    }

    if {$n > 1} {
        set pin_collection [index_collection $pin_collection 0]
    }

    if {[catch {get_property $pin_collection hierarchical_name} name]} {
        return ""
    }

    return $name
}

# -----------------------------------------------------------------------------
# Internal helper: get direction from a pin collection.
#
# Expected Innovus direction strings for this task:
#   in
#   out
# -----------------------------------------------------------------------------
proc etp::_pin_direction {pin_collection} {
    set n [etp::_safe_collection_size $pin_collection]

    if {$n < 0} {
        return ""
    }

    if {$n == 0} {
        return ""
    }

    if {$n > 1} {
        set pin_collection [index_collection $pin_collection 0]
    }

    if {[catch {get_property $pin_collection direction} direction]} {
        return ""
    }

    return $direction
}

# -----------------------------------------------------------------------------
# etp::capture_timing
#
# Arguments:
#   max_paths   : passed to report_timing -max_paths
#   nworst      : passed to report_timing -nworst
#   output_dir  : output directory. Created if it does not exist.
#   path_group  : optional. Defaults to reg2reg.
#                 Pass "" to omit -path_group.
#
# Output:
#   $output_dir/path_index.csv
#   $output_dir/path_info.csv
#
# path_index.csv columns:
#   PathId,StartPoint,EndPoint,Slack,TotalDelay,NumHops
#
# path_info.csv columns:
#   PathId,PointIndex,PointName,Transition,IncrDelay,Type
#
# Type rule:
#   PointIndex == 0:
#       Type      = start
#       IncrDelay = 0
#
#   PointIndex > 0:
#       pin direction == in:
#           Type = arc
#       pin direction == out:
#           Type = cell
# -----------------------------------------------------------------------------
proc etp::capture_timing {max_paths nworst output_dir {path_group reg2reg}} {
    etp::_require_positive_integer "max_paths" $max_paths
    etp::_require_positive_integer "nworst" $nworst

    puts "etp::capture_timing: start"
    puts "  max_paths  = $max_paths"
    puts "  nworst     = $nworst"
    puts "  output_dir = $output_dir"

    if {$path_group eq ""} {
        puts "  path_group = <omitted>"
    } else {
        puts "  path_group = $path_group"
    }

    if {[catch {file mkdir $output_dir} mkdir_msg]} {
        error "Failed to create output directory '$output_dir': $mkdir_msg"
    }

    set index_file [file join $output_dir "path_index.csv"]
    set info_file  [file join $output_dir "path_info.csv"]

    puts "etp::capture_timing: running report_timing ..."

    if {$path_group eq ""} {
        set timing_rc [catch {
            report_timing \
                -collection \
                -max_paths $max_paths \
                -nworst $nworst
        } timing_paths]
    } else {
        set timing_rc [catch {
            report_timing \
                -path_group $path_group \
                -collection \
                -max_paths $max_paths \
                -nworst $nworst
        } timing_paths]
    }

    if {$timing_rc != 0} {
        error "report_timing failed: $timing_paths"
    }

    if {[catch {sizeof_collection $timing_paths} path_count_msg]} {
        error "report_timing did not return a valid timing path collection: $path_count_msg"
    }

    set path_count $path_count_msg
    puts "etp::capture_timing: report_timing returned $path_count path(s)"

    set index_fh ""
    set info_fh  ""
    set path_idx 0
    set hop_count 0

    set write_status [catch {
        set index_fh [open $index_file "w"]
        set info_fh  [open $info_file  "w"]

        puts $index_fh "PathId,StartPoint,EndPoint,Slack,TotalDelay,NumHops"
        puts $info_fh  "PathId,PointIndex,PointName,Transition,IncrDelay,Type"

        foreach_in_collection path $timing_paths {
            incr path_idx
            set path_id [format "P%06d" $path_idx]

            if {[catch {get_property $path slack} slack]} {
                error "Path $path_id: failed to read path slack: $slack"
            }

            if {[catch {get_property $path timing_points} timing_points]} {
                error "Path $path_id: failed to read timing_points: $timing_points"
            }

            if {[catch {sizeof_collection $timing_points} num_hops]} {
                error "Path $path_id: timing_points is not a valid collection: $num_hops"
            }

            set total_delay ""
            set first_timing_point ""
            set last_timing_point  ""

            if {$num_hops > 0} {
                set first_timing_point [index_collection $timing_points 0]
                set last_timing_point  [index_collection $timing_points [expr {$num_hops - 1}]]

                if {[catch {get_property $last_timing_point arrival} total_delay]} {
                    error "Path $path_id: failed to read arrival from last timing_point: $total_delay"
                }
            } else {
                puts "WARNING: Path $path_id has zero timing_points"
            }

            # StartPoint from path property.
            # If unavailable, fall back to first timing_point pin.
            set start_name ""
            if {![catch {get_property $path startpoint} start_pin]} {
                set start_name [etp::_pin_hierarchical_name $start_pin]
            }

            if {$start_name eq "" && $num_hops > 0} {
                if {![catch {get_property $first_timing_point pin} first_pin]} {
                    set start_name [etp::_pin_hierarchical_name $first_pin]
                }
            }

            # EndPoint from path property.
            # If unavailable, fall back to last timing_point pin.
            set end_name ""
            if {![catch {get_property $path endpoint} end_pin]} {
                set end_name [etp::_pin_hierarchical_name $end_pin]
            }

            if {$end_name eq "" && $num_hops > 0} {
                if {![catch {get_property $last_timing_point pin} last_pin]} {
                    set end_name [etp::_pin_hierarchical_name $last_pin]
                }
            }

            puts $index_fh [etp::_csv_line [list \
                $path_id \
                $start_name \
                $end_name \
                $slack \
                $total_delay \
                $num_hops \
            ]]

            set point_idx 0

            foreach_in_collection timing_point $timing_points {
                if {[catch {get_property $timing_point pin} point_pin]} {
                    error "Path $path_id point $point_idx: failed to read pin: $point_pin"
                }

                set point_name [etp::_pin_hierarchical_name $point_pin]

                if {[catch {get_property $timing_point transition_type} transition]} {
                    error "Path $path_id point $point_idx: failed to read transition_type: $transition"
                }

                if {$point_idx == 0} {
                    set incr_delay "0"
                    set point_type "start"
                } else {
                    if {[catch {get_property $timing_point delay} incr_delay]} {
                        error "Path $path_id point $point_idx: failed to read delay: $incr_delay"
                    }

                    set pin_dir [etp::_pin_direction $point_pin]

                    if {$pin_dir eq "in"} {
                        set point_type "arc"
                    } elseif {$pin_dir eq "out"} {
                        set point_type "cell"
                    } else {
                        error "Path $path_id point $point_idx '$point_name': unsupported pin direction '$pin_dir'; expected 'in' or 'out'"
                    }
                }

                puts $info_fh [etp::_csv_line [list \
                    $path_id \
                    $point_idx \
                    $point_name \
                    $transition \
                    $incr_delay \
                    $point_type \
                ]]

                incr point_idx
                incr hop_count
            }

            if {[expr {$path_idx % 100}] == 0} {
                puts "etp::capture_timing: processed $path_idx / $path_count path(s)"
            }
        }
    } write_result]

    if {$index_fh ne ""} {
        catch {close $index_fh}
    }

    if {$info_fh ne ""} {
        catch {close $info_fh}
    }

    if {$write_status != 0} {
        error "etp::capture_timing failed while writing CSV files: $write_result"
    }

    puts "etp::capture_timing: done"
    puts "  wrote path rows        = $path_idx"
    puts "  wrote timing point rows= $hop_count"
    puts "  index CSV             = $index_file"
    puts "  detail CSV            = $info_file"

    return $path_idx
}

# -----------------------------------------------------------------------------
# Example usage.
#
# Uncomment and edit as needed inside Innovus.
# -----------------------------------------------------------------------------
#
# source capture_timing.tcl
#
# # Default path_group is reg2reg:
# # etp::capture_timing 1000 5 ./timing_A
#
# # Explicit path_group:
# # etp::capture_timing 1000 5 ./timing_A reg2reg
#
# # Omit -path_group completely:
# # etp::capture_timing 1000 5 ./timing_A ""
#