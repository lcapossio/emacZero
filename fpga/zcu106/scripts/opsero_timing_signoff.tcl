# SPDX-License-Identifier: Apache-2.0

proc require_opsero_timing {timing_report} {
    set report_file [open $timing_report r]
    set report [read $report_file]
    close $report_file

    # Expected asynchronous board I/O is constrained separately. Check
    # clock coverage on internal endpoints and generated clocks here.
    foreach check {no_clock pulse_width_clock unconstrained_internal_endpoints multiple_clock generated_clocks} {
        set pattern [format {^[ \t]*[0-9]+\.[ \t]+checking[ \t]+%s[ \t]+\(([0-9]+)\)} $check]
        if {![regexp -line $pattern $report -> count] || $count != 0} {
            error "Timing coverage check $check is missing or failed. See $timing_report"
        }
    }

    # The first summary row has four columns each for setup, hold, and
    # pulse width. Check the endpoint counts as well as the rounded slack.
    set summary {^[ \t]*WNS\(ns\)[^\n]*WPWS\(ns\)[^\n]*\n[ \t-]+\n([^\n]+)}
    if {![regexp -line $summary $report -> row] || [llength $row] != 12} {
        error "Missing timing summary. See $timing_report"
    }

    foreach {label column} {WNS 0 WHS 4 WPWS 8} {
        set slack [lindex $row $column]
        set failing [lindex $row [expr {$column + 2}]]
        if {![regexp {^[+-]?[0-9]+(\.[0-9]+)?$} $slack] || $slack < 0 ||
            ![string is integer -strict $failing] || $failing != 0} {
            error "Timing check $label failed ($slack ns, $failing failing endpoints). See $timing_report"
        }
        puts "$label = $slack ns"
    }
}
