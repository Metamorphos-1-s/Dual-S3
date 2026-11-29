set_app_var sh_continue_on_error false
set report_default_significant_digits 6
foreach key {SIXWAY_STAGE SIXWAY_REPORT TOP TARGET_LIB SRAM_DB64 SIXWAY_FLOW SIXWAY_VARIANT EXPECTED_PRIMARY_BITS} {
 if {![info exists ::env($key)] || $::env($key) eq ""} {error "Missing $key"}
}
set ROOT [file normalize $::env(SIXWAY_STAGE)]
set REPORT_DIR [file normalize $::env(SIXWAY_REPORT)]
set TOP $::env(TOP)
set link_path [list * $::env(TARGET_LIB) $::env(SRAM_DB64)]
if {![read_verilog [file join $REPORT_DIR ${TOP}_mapped.v]]} {error "Cannot read mapped netlist"}
current_design $TOP
if {![link_design $TOP]} {error "Cannot link mapped design"}
set AXCORE_CLOCK_NS 1.000
source [file join $::env(SIXWAY_FLOW) matched_pre_layout.sdc]
set macros [get_cells -hierarchical -quiet -filter {ref_name == TEM5N28HPCPLVTA64X64M4SWSO}]
set macro_count [sizeof_collection $macros]
if {$macro_count != 12} {error "Expected twelve SRAM64 macros"}
redirect [file join $REPORT_DIR pt_units.rpt] {report_units}
redirect [file join $REPORT_DIR pt_clock.rpt] {report_clock}
redirect [file join $REPORT_DIR pt_check_timing.rpt] {check_timing -verbose}
redirect [file join $REPORT_DIR pt_analysis_coverage.rpt] {report_analysis_coverage}
redirect [file join $REPORT_DIR pt_setup.rpt] {report_timing -delay_type max -max_paths 50 -nworst 2}
redirect [file join $REPORT_DIR pt_hold_pre_cts.rpt] {report_timing -delay_type min -max_paths 50 -nworst 2}
redirect [file join $REPORT_DIR pt_constraints.rpt] {report_constraint -all_violators}
source [file join $::env(SIXWAY_FLOW) export_scope_area.tcl]
set paths [get_timing_paths -delay_type max -max_paths 1]
if {[sizeof_collection $paths] != 1} {error "No constrained setup path"}
set slack [get_attribute [index_collection $paths 0] slack]
set worst [index_collection $paths 0]
set detail [open [file join $REPORT_DIR pt_worst_path.tsv] w]
puts $detail "startpoint\t[get_object_name [get_attribute $worst startpoint]]"
puts $detail "endpoint\t[get_object_name [get_attribute $worst endpoint]]"
close $detail
set f [open [file join $REPORT_DIR pt_metrics.json] w]
puts $f "{\"top\":\"$TOP\",\"compile_clock_ns\":0.9,\"nominal_clock_ns\":1.0,\"setup_slack_ns\":$slack,\"required_setup_slack_ns\":0.1,\"sram64_count\":$macro_count,\"activity_power_analyzed\":false,\"physical_implementation_run\":false}"
close $f
puts "SIXWAY E2E NOMINAL STA: GENERATED top=$TOP slack=$slack"
exit 0
