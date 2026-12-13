set_app_var sh_continue_on_error false
set report_default_significant_digits 6
set power_enable_analysis true
set power_analysis_mode averaged
set link_path [list * $::env(TARGET_LIB) $::env(SRAM_DB64)]
set TOP dual_s3_fp16_scale_e2e_top
if {![read_verilog $::env(VT_NETLIST)]} {error "Cannot read bound mapped netlist"}
current_design $TOP
if {![link_design $TOP]} {error "Cannot link bound mapped netlist"}
set AXCORE_CLOCK_NS 1.000
source $::env(VT_SDC)
set macros [get_cells -hierarchical -quiet -filter {ref_name == TEM5N28HPCPLVTA64X64M4SWSO}]
if {[sizeof_collection $macros] != 10} {error "Expected ten SRAM64 macros"}

set window [list $::env(VT_START_NS) $::env(VT_STOP_NS)]
if {[read_vcd -rtl -format systemverilog -strip_path tb_e2e/dut -time $window $::env(VT_VCD)] ne "1"} {
  error "Cannot annotate shared RTL VCD"
}

set activity [dict create]
set input [open $::env(VT_SRAM_ACTIVITY) r]
while {[gets $input line] >= 0} {
  lassign [split $line "\t"] bank word bit toggles probability
  dict set activity "$bank,$word,$bit" [list $toggles $probability]
}
close $input
set duration [expr {$::env(VT_STOP_NS) - $::env(VT_START_NS)}]
set bindings 0
set nets_seen [dict create]
set primary_nets [dict create]
foreach_in_collection port [all_inputs] {
  set nets [get_nets -quiet -of_objects $port]
  if {[sizeof_collection $nets] == 1} {
    dict set primary_nets [get_object_name [index_collection $nets 0]] 1
  }
}
set f [open sram_activity_applied.tsv w]
puts $f "pin\tnet\ttoggles\tstatic_probability"
foreach_in_collection cell $macros {
  set name [get_object_name $cell]
  if {![regexp {^u_frontend/gen_replay_sram_([01])__u_group_sram/gen_payload_320_gen_words_([0-4])__u_word/gen_64_u_sram$} $name -> bank word]} {
    error "Unrecognized SRAM instance $name"
  }
  foreach_in_collection pin [get_pins -of_objects $cell] {
    set path [get_object_name $pin]
    set pin_name [file tail $path]
    set key "$bank,$word,$pin_name"
    if {![dict exists $activity $key]} {continue}
    set nets [get_nets -of_objects $pin]
    if {[sizeof_collection $nets] != 1} {error "Invalid SRAM pin connection: $path"}
    set net [index_collection $nets 0]
    set net_name [get_object_name $net]
    lassign [dict get $activity $key] toggles probability
    incr bindings
    if {[dict exists $nets_seen $net_name]} {
      if {[dict get $nets_seen $net_name] ne [list $toggles $probability]} {
        error "Inconsistent activity for shared SRAM net $net_name"
      }
    } else {
      dict set nets_seen $net_name [list $toggles $probability]
      if {![dict exists $primary_nets $net_name]} {
        set_switching_activity -toggle_count $toggles -period $duration -static_probability $probability $net
      }
    }
    puts $f [join [list $path $net_name $toggles $probability] "\t"]
  }
}
close $f
if {$bindings != [dict size $activity]} {error "SRAM activity binding incomplete: $bindings"}

update_power
set input_count 0
set file_count 0
set f [open primary_activity.tsv w]
puts $f "port\tsource\ttoggle_rate"
foreach_in_collection port [all_inputs] {
  incr input_count
  set name [get_object_name $port]
  set nets [get_nets -quiet -of_objects $port]
  if {[sizeof_collection $nets] != 1} {error "Cannot find input net $name"}
  set net [index_collection $nets 0]
  set activity_source [get_attribute $net activity_source]
  set toggle_rate [get_attribute $net toggle_rate]
  puts $f [join [list $name $activity_source $toggle_rate] "\t"]
  if {[string equal -nocase $activity_source file]} {incr file_count}
  if {$name eq "clk"} {
    if {![string is double -strict $toggle_rate] || $toggle_rate <= 0} {error "No clock activity"}
  } elseif {![string equal -nocase $activity_source file]} {
    error "Primary input $name does not have file activity: $activity_source"
  }
}
close $f
if {$input_count != 464} {error "Unexpected number of primary input bits $input_count"}
puts "VT_ACTIVITY_CHECK file_inputs=$file_count/$input_count sram_pins=$bindings"
redirect pt_switching_activity.rpt {report_switching_activity}
redirect pt_power.rpt {report_power -verbose}
redirect pt_scope_power.rpt {report_power -hierarchy}
source [file join [file dirname [info script]] leaf_power.tcl]
puts "VT_POWER_COMPLETE"
exit 0
