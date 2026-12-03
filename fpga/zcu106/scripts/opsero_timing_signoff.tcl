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

proc require_opsero_bus_skew {skew_report} {
    set report_file [open $skew_report r]
    set report [read $report_file]
    close $report_file

    # Expect one 125 MHz clock period of skew for each read and write
    # pointer crossing. The dedicated count copy has one extra bit.
    set widths {}
    foreach {fifo width} {cmd 5 resp 5 burst 4} {
        foreach direction {rd wr} {
            dict set widths u_${fifo}_fifo/${direction}_pntr_cdc_inst $width
            dict set widths u_${fifo}_fifo/${direction}_pntr_cdc_dc_inst [expr {$width + 1}]
        }
    }
    set found {}
    foreach line [split $report \n] {
        if {![regexp {^set_bus_skew -from (.+) -to (.+)[ \t]+([0-9]+\.[0-9]+)[ \t]*$} \
              $line -> from to limit]} {continue}
        set src_regs [regexp -all -inline {u_jtag_axi/[^{} \t]+/src_gray_ff_reg\[[0-9]+\]} $from]
        set dst_regs [regexp -all -inline {u_jtag_axi/[^{} \t]+/dest_graysync_ff_reg\[0\]\[[0-9]+\]} $to]
        if {![llength $src_regs] && ![llength $dst_regs]} {continue}

        set source [lsort -unique [lmap reg $src_regs {file dirname $reg}]]
        set destination [lsort -unique [lmap reg $dst_regs {file dirname $reg}]]
        set instance_pattern {/(u_(?:cmd|resp|burst)_fifo)/.+/gen_cdc_pntr\.((?:rd|wr)_pntr_cdc(?:_dc)?_inst)$}
        if {[llength $source] != 1 || $source ne $destination ||
            ![regexp $instance_pattern $source -> fifo instance]} {
            error "Unrecognized fcapz FIFO bus-skew endpoints. See $skew_report"
        }
        set crossing $fifo/$instance
        set width [dict get $widths $crossing]
        set indices {}
        for {set bit 0} {$bit < $width} {incr bit} {
            lappend indices $bit
        }
        foreach registers [list $src_regs $dst_regs] {
            set bits [lmap reg $registers {
                regexp {\[([0-9]+)\]$} $reg -> bit
                set bit
            }]
            if {[lsort -integer $bits] ne $indices} {
                error "Expected all $width pointer bits on $crossing. See $skew_report"
            }
        }
        if {abs($limit - 8.0) > 0.01 || $crossing in $found} {
            error "Expected one 8 ns bus-skew constraint on $crossing. See $skew_report"
        }
        lappend found $crossing
    }
    if {[lsort $found] ne [lsort [dict keys $widths]]} {
        error "Found [llength $found] of [dict size $widths] fcapz FIFO bus-skew constraints. See $skew_report"
    }
    set total [regexp -all -line {^Id:[ \t]+[0-9]+} $report]
    set passing [regexp -all -line {^Slack \(MET\)[ \t]*:[ \t]+[0-9.]+ns} $report]
    if {$total < [dict size $widths] || $passing != $total || [regexp -line {^Slack \(VIOLATED\)} $report]} {
        error "Only $passing of $total bus-skew constraints met timing. See $skew_report"
    }
    puts "Bus skew met for all $total constraints"
}
