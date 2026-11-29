# Standalone DUAL FHT engine ONLY; no baseline source lists or reports touched.
# Call with DUAL_DC_SETUP=/absolute/verified/library_setup.tcl dc_shell -f ...
set package_root [file normalize [file join [file dirname [info script]] ..]]
if {[info exists env(DUAL_DC_SETUP)]} {
  source $env(DUAL_DC_SETUP)
}
if {![info exists target_library] || [llength $target_library]==0} {
  error "DUAL_FHT_DC_BLOCKED: provide existing verified target/link library setup"
}
if {[info exists link_library]} {
  foreach db [concat $target_library $link_library] {
    if {$db!="*"} {
      set resolved [which $db]
      if {$resolved!="" && [file exists $resolved]} {read_db $resolved}
    }
  }
}
if {[sizeof_collection [get_lib_cells -quiet */TEM5N28HPCPLVTA64X64M4SWSO]]==0} {
  error "DUAL_FHT_DC_BLOCKED: required characterized 64x64 SRAM macro missing"
}
set report_root [file join $package_root results dc_[clock format [clock seconds] -format %Y%m%d_%H%M%S]]
file mkdir $report_root
define_design_lib WORK -path [file join $report_root work]
analyze -format sverilog -define {DUAL_FHT_TSMC_HSSRAM} [list \
  [file join $package_root rtl dual_fht_bank_1rw.sv] \
  [file join $package_root rtl dual_fht8_pipe.sv] \
  [file join $package_root rtl dual_fht_engine.sv]]
elaborate dual_fht_engine
current_design dual_fht_engine
link
if {![check_design]} {error "DUAL_FHT_DC_BLOCKED: check_design failed"}
set period 1.0
if {[info exists env(DUAL_FHT_CLOCK_NS)]} {set period $env(DUAL_FHT_CLOCK_NS)}
create_clock -name clk -period $period [get_ports clk]
set_false_path -from [get_ports rst_n]
set_input_delay [expr {$period*0.1}] -clock clk [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
set_output_delay [expr {$period*0.1}] -clock clk [all_outputs]
compile_ultra
redirect -file [file join $report_root check_design.rpt] {check_design}
redirect -file [file join $report_root qor.rpt] {report_qor}
redirect -file [file join $report_root area.rpt] {report_area -hierarchy}
redirect -file [file join $report_root timing_setup.rpt] {report_timing -delay_type max -max_paths 20}
redirect -file [file join $report_root timing_hold.rpt] {report_timing -delay_type min -max_paths 20}
redirect -file [file join $report_root references.rpt] {report_reference -hierarchy}
write -format ddc -hierarchy -output [file join $report_root dual_fht_engine.ddc]
write -format verilog -hierarchy -output [file join $report_root dual_fht_engine.v]
write_sdc [file join $report_root dual_fht_engine.sdc]
puts "DUAL_FHT_STANDALONE_DC_COMPLETE: $report_root"
puts "Inspect setup/hold and SRAM references; this is not DUAL E2E signoff or power measurement."
quit
