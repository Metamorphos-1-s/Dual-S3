set_app_var sh_continue_on_error false
foreach key {SIXWAY_STAGE SIXWAY_REPORT TOP TARGET_LIB SRAM_DB64 DC_MAX_CORES SIXWAY_FLOW} {
 if {![info exists ::env($key)] || $::env($key) eq ""} {error "Missing $key"}
}
set ROOT [file normalize $::env(SIXWAY_STAGE)]
set REPORT_DIR [file normalize $::env(SIXWAY_REPORT)]
set TOP $::env(TOP)
file mkdir [file join $REPORT_DIR dc_work]
define_design_lib WORK -path [file join $REPORT_DIR dc_work]
set target_library [list $::env(TARGET_LIB)]
set link_library [concat * $target_library [list $::env(SRAM_DB64)]]
set synthetic_library dw_foundation.sldb
set cores $::env(DC_MAX_CORES)
if {![string is integer -strict $cores] || $cores < 1 || $cores > 16} {error "DC_MAX_CORES must be 1..16"}
set_host_options -max_cores $cores
set file_list [open [file join $ROOT rtl.f] r]
set SIXWAY_RTL_FILES [split [string trim [read $file_list]] "\n"]
close $file_list
if {$TOP eq "sixway_dual_s3_e2e_top"} {
 lappend SIXWAY_RTL_FILES rtl/preprocess/fp16_pow2_fp4_quantizer.sv
 lappend SIXWAY_RTL_FILES rtl/preprocess/fp16_dual_codebook_frontend_sram.sv
 lappend SIXWAY_RTL_FILES rtl/postprocess/signed_pow2_align_sat.sv
 lappend SIXWAY_RTL_FILES rtl/postprocess/pow2_cacc_dequant_stream.sv
 lappend SIXWAY_RTL_FILES rtl/sixway_dual3/sixway_dual_s3_e2e_top.sv
}
foreach file $SIXWAY_RTL_FILES {
 if {![analyze -format sverilog -define TSMC_HSSRAM [file join $ROOT $file]]} {error "Analyze failed: $file"}
}
if {![elaborate $TOP]} {error "Elaborate failed"}
current_design $TOP
if {![link]} {error "Link failed"}
set AXCORE_CLOCK_NS 0.900
source [file join $::env(SIXWAY_FLOW) matched_pre_layout.sdc]
set_fix_multiple_port_nets -all -buffer_constants
set_dont_touch_network [get_clocks clk]
set macros [get_cells -hierarchical -quiet -filter {ref_name == TEM5N28HPCPLVTA64X64M4SWSO}]
if {[sizeof_collection $macros] != 10} {error "Expected ten SRAM64 macros before compile"}
set_dont_touch $macros
redirect [file join $REPORT_DIR dc_check_design_before.rpt] {check_design}
compile_ultra -no_autoungroup
set macros [get_cells -hierarchical -quiet -filter {ref_name == TEM5N28HPCPLVTA64X64M4SWSO}]
set macro_count [sizeof_collection $macros]
if {$macro_count != 10} {error "Expected ten SRAM64 macros after compile"}
redirect [file join $REPORT_DIR dc_qor.rpt] {report_qor}
redirect [file join $REPORT_DIR dc_area.rpt] {report_area}
redirect [file join $REPORT_DIR dc_area_hier.rpt] {report_area -hierarchy}
redirect [file join $REPORT_DIR dc_reference_hier.rpt] {report_reference -hierarchy}
redirect [file join $REPORT_DIR dc_setup.rpt] {report_timing -path full -delay_type max -nworst 2 -max_paths 30}
redirect [file join $REPORT_DIR dc_constraints.rpt] {report_constraint -all_violators}
redirect [file join $REPORT_DIR dc_check_design_after.rpt] {check_design}
redirect [file join $REPORT_DIR dc_check_timing.rpt] {check_timing}
change_names -rules verilog -hierarchy
write -format verilog -hierarchy -output [file join $REPORT_DIR ${TOP}_mapped.v]
write -format ddc -hierarchy -output [file join $REPORT_DIR ${TOP}.ddc]
write_sdc [file join $REPORT_DIR ${TOP}_mapped.sdc]
set f [open [file join $REPORT_DIR dc_metrics.json] w]
puts $f "{\"top\":\"$TOP\",\"compile_clock_ns\":0.9,\"sram64_count\":$macro_count,\"physical_implementation_run\":false}"
close $f
puts "SIXWAY E2E DC MAPPED: GENERATED top=$TOP"
exit 0
