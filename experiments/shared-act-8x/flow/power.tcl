
set_app_var sh_continue_on_error false
set report_default_significant_digits 6
source $::env(SIXWAY_POWER_INPUT)
set power_enable_analysis true
set power_analysis_mode averaged
if {![read_verilog $NETLIST]} {error "Cannot read bound sixway netlist"}
current_design $TOP
if {![link_design $TOP]} {error "Cannot link bound sixway netlist"}
set AXCORE_CLOCK_NS 1.000
source $SDC
set macros [get_cells -hierarchical -quiet -filter {ref_name == TEM5N28HPCPLVTA64X64M4SWSO}]
if {[sizeof_collection $macros] != 24} {error "Expected 24 SRAM64 macros"}
redirect [file join $REPORT_DIR pt_units.rpt] {report_units}
redirect [file join $REPORT_DIR pt_clock.rpt] {report_clock}
redirect [file join $REPORT_DIR pt_check_timing.rpt] {check_timing -verbose}
redirect [file join $REPORT_DIR pt_coverage.rpt] {report_analysis_coverage}
redirect [file join $REPORT_DIR pt_disable_timing.rpt] {report_disable_timing -nosplit}
redirect [file join $REPORT_DIR pt_setup.rpt] {report_timing -delay_type max -slack_lesser_than 1000000 -max_paths 3 -nworst 1}
set paths [get_timing_paths -delay_type max -max_paths 1]
if {[sizeof_collection $paths] != 1} {error "No constrained setup path"}
set slack [get_attribute [index_collection $paths 0] slack]

redirect [file join $REPORT_DIR library_thresholds.rpt] {
foreach_in_collection lib [get_libs *] {
 report_lib [get_object_name $lib]
}
}
# Read an inert TSV plan: no eval/source of waveform names.
# Bound RTL directly connects each u_word/rdata_o[bit] to macro Q[bit].
set mapping_count 0
if {$::env(MAP_SRAM_OUTPUTS) eq "1"} {
  set buses [dict create]
  set f [open [file join $REPORT_DIR sram_mapping_plan.tsv] r]
  gets $f header
  while {[gets $f row] >= 0} {
    set fields [split $row "\t"]
    if {[llength $fields] != 3} {error "Invalid SRAM mapping plan row"}
    lassign $fields bank word bus
    set key "$bank,$word"
    if {[dict exists $buses $key]} {error "Duplicate RTL bus key"}
    dict set buses $key $bus
  }
  close $f
  if {[dict size $buses] != 24} {error "Expected 24 RTL buses"}
  set used_rtl [dict create]
  set used_gate [dict create]
  set used_cells [dict create]
  set f [open [file join $REPORT_DIR sram_output_mapping.tsv] w]
  puts $f "cell\tpin\trtl\tgate"
  foreach_in_collection cell $macros {
    set cn [get_object_name $cell]
    if {![regexp {^u_frontend/gen_replay_sram_([01])__u_group_sram/gen_payload_768_gen_words_(10|11|[0-9])__u_word/gen_64_u_sram$} $cn -> bank word]} {
      error "Unsupported SRAM cell path: $cn"
    }
    set key "$bank,$word"
    if {![dict exists $buses $key] || [dict exists $used_cells $key]} {error "Non-bijective SRAM bus/cell match"}
    dict set used_cells $key 1
    set bus [dict get $buses $key]
    set bits [dict create]
    foreach_in_collection pin [get_pins -of_objects $cell] {
      set pn [get_object_name $pin]
      if {![regexp {/Q\[([0-9]+)\]$} $pn -> bit]} {continue}
      if {$bit < 0 || $bit >= 64 || [dict exists $bits $bit]} {error "Invalid Q bit"}
      if {[get_attribute $pin direction] ne "out"} {error "Q pin is not an output"}
      dict set bits $bit 1
      set nets [get_nets -of_objects $pin]
      if {[sizeof_collection $nets] != 1} {error "Q pin does not have exactly one connected net"}
      set gate [get_object_name [index_collection $nets 0]]
      set rtl "${bus}\[$bit\]"
      if {[dict exists $used_rtl $rtl] || [dict exists $used_gate $gate]} {error "Duplicate SRAM bit mapping"}
      dict set used_rtl $rtl 1
      dict set used_gate $gate 1
      if {$::env(SRAM_Q_OVERLAY) ne "1"} {set_rtl_to_gate_name -rtl $rtl -gate $gate}
      puts $f [join [list $cn $pn $rtl $gate] "\t"]
      incr mapping_count
    }
    if {[dict size $bits] != 64} {error "Expected 64 Q pins per SRAM"}
  }
  close $f
  if {$mapping_count != 1536} {error "Expected 1536 explicit SRAM mappings"}
  redirect [file join $REPORT_DIR pt_sram_name_mapping.rpt] {report_name_mapping}
  puts "E2E SRAM OUTPUT MAPPING: GENERATED count=$mapping_count"
}

# Both event files retain their original timestamps. read_vcd -time uses ns,
# independently of the $timescale in the VCD (do not convert these to ps).
set ok [read_vcd -rtl -format systemverilog -strip_path $::env(VCD_STRIP) -time [list $::env(VCD_START_NS) $::env(VCD_STOP_NS)] $::env(VCD_FILE)]
if {$ok ne "1"} {error "No sixway RTL VCD activity annotated"}
proc assert_primary_file_activity {} {
  global REPORT_DIR
  set total 0
  set annotated 0
  set f [open [file join $REPORT_DIR primary_activity_preflight.tsv] w]
  puts $f "port\tsource"
  foreach_in_collection port [get_ports -filter {direction == in}] {
    incr total
    set nets [get_nets -of_objects $port]
    set activity QUERY_ERROR
    if {[sizeof_collection $nets] == 1} {
      catch {set activity [get_attribute [index_collection $nets 0] activity_source]}
    }
    if {[string tolower $activity] eq "file"} {incr annotated}
    puts $f [join [list [get_object_name $port] $activity] "\t"]
  }
  close $f
  puts "SIXWAY PRIMARY ACTIVITY: file=$annotated total=$total expected=$::env(EXPECTED_PRIMARY_BITS)"
  if {$total != $::env(EXPECTED_PRIMARY_BITS) || $annotated != $::env(EXPECTED_PRIMARY_BITS)} {
    puts stderr "SIXWAY PRIMARY ACTIVITY BLOCKED: file=$annotated total=$total; no supplemental activity or final power reporting"
    exit 4
  }
}
proc overlay_guard_snapshot {path macros} {
  set f [open $path w]
  puts $f "object\tsource\ttoggle_rate\tstatic_probability"
  set objects [get_ports -filter {direction == in}]
  foreach_in_collection cell $macros {
    foreach_in_collection pin [get_pins -of_objects $cell] {
      set pn [get_object_name $pin]
      if {[regexp {/(CLK|D\[[0-9]+\])$} $pn]} {append_to_collection objects $pin}
    }
  }
  foreach_in_collection object $objects {
    set nets [get_nets -of_objects $object]
    if {[sizeof_collection $nets] != 1} {error "Invalid protected input connection"}
    set n [index_collection $nets 0]
    puts $f [join [list [get_object_name $object] [get_attribute $n activity_source] \
      [get_attribute $n toggle_rate] [get_attribute $n static_probability]] "\t"]
  }
  close $f
}

proc sram_control_snapshot {path macros} {
  set f [open $path w]
  puts $f "object\tsource\ttoggle_rate\tstatic_probability"
  foreach_in_collection cell $macros {
    foreach_in_collection pin [get_pins -of_objects $cell] {
      set name [get_object_name $pin]
      if {![regexp {/(A\[[0-9]+\]|BWEB\[[0-9]+\]|CEB|WEB)$} $name]} {continue}
      set nets [get_nets -of_objects $pin]
      if {[sizeof_collection $nets]!=1} {error "Invalid SRAM control net"}
      set net [index_collection $nets 0]
      puts $f [join [list $name [get_attribute $net activity_source] [get_attribute $net toggle_rate] [get_attribute $net static_probability]] "\t"]
    }
  }
  close $f
}
update_power
assert_primary_file_activity
overlay_guard_snapshot [file join $REPORT_DIR control_primary_before.tsv] $macros
redirect [file join $REPORT_DIR pt_control_overlay_read.rpt] {
  set control_ok [read_vcd -format systemverilog -strip_path tb_sram_control_overlay/dut \
    -time [list $::env(VCD_START_NS) $::env(VCD_STOP_NS)] $::env(CONTROL_OVERLAY_FILE)]
}
if {$control_ok ne "1"} {error "No SRAM control event activity annotated"}
update_power
assert_primary_file_activity
overlay_guard_snapshot [file join $REPORT_DIR control_primary_after.tsv] $macros
sram_control_snapshot [file join $REPORT_DIR control_before_q.tsv] $macros

if {$::env(SRAM_Q_OVERLAY) eq "1"} {
  redirect [file join $REPORT_DIR pt_q_overlay_options.rpt] {report_power_analysis_options}
  update_power
  assert_primary_file_activity
  redirect [file join $REPORT_DIR pt_before_q_overlay_switching.rpt] {report_switching_activity}
  redirect [file join $REPORT_DIR pt_before_q_overlay_power.rpt] {report_power -verbose}
  overlay_guard_snapshot [file join $REPORT_DIR q_overlay_inputs_before.tsv] $macros
  # Averaged mode, identical time window, direct gate pin names; no -rtl mapping.
  redirect [file join $REPORT_DIR pt_q_overlay_read.rpt] {
    set overlay_ok [read_vcd -format systemverilog -strip_path tb_sram_q_overlay/dut \
      -time [list $::env(VCD_START_NS) $::env(VCD_STOP_NS)] $::env(Q_OVERLAY_FILE)]
  }
  if {$overlay_ok ne "1"} {error "No supplemental SRAM Q activity annotated"}
}
update_power
if {$::env(SRAM_Q_OVERLAY) eq "1"} {
  overlay_guard_snapshot [file join $REPORT_DIR q_overlay_inputs_after.tsv] $macros
}

sram_control_snapshot [file join $REPORT_DIR control_after_q.tsv] $macros
redirect [file join $REPORT_DIR pt_options.rpt] {report_power_analysis_options}
redirect [file join $REPORT_DIR pt_switching.rpt] {report_switching_activity}
redirect [file join $REPORT_DIR pt_power.rpt] {report_power -verbose}
redirect [file join $REPORT_DIR pt_power_hierarchy.rpt] {report_power -hierarchy -levels 8}
redirect [file join $REPORT_DIR pt_sram_power.rpt] {report_power -cell_power $macros}
set query_errors 0
proc diagnostic_attr {object attribute} {
  global query_errors
  if {[catch {set value [get_attribute $object $attribute]} message] || $value eq ""} {
    incr query_errors
    return QUERY_ERROR
  }
  return [string map [list "\t" " " "\n" " "] $value]
}
set f [open [file join $REPORT_DIR sram_pin_activity.tsv] w]
puts $f "cell\tpin\tdirection\tnet\tsource\ttoggle_rate\tstatic_probability"
foreach_in_collection cell $macros {
  set cn [get_object_name $cell]
  foreach_in_collection pin [get_pins -of_objects $cell] {
    set pn [get_object_name $pin]
    set direction [diagnostic_attr $pin direction]
    set nets [get_nets -of_objects $pin]
    if {[sizeof_collection $nets] != 1} {
      incr query_errors
      puts $f [join [list $cn $pn $direction NO_SINGLE_NET QUERY_ERROR QUERY_ERROR QUERY_ERROR] "\t"]
      continue
    }
    set n [index_collection $nets 0]
    puts $f [join [list $cn $pn $direction [get_object_name $n] \
      [diagnostic_attr $n activity_source] [diagnostic_attr $n toggle_rate] \
      [diagnostic_attr $n static_probability]] "\t"]
  }
}
close $f
# Positive control: all_connected must find the clock's real sink pins.
set clock_net [get_nets -of_objects [get_ports clk]]
if {[sizeof_collection $clock_net]!=1} {error "Cannot find clock net for connectivity control"}
set clock_connections [all_connected -leaf [index_collection $clock_net 0]]
if {[sizeof_collection $clock_connections]<2} {error "Leaf connectivity positive control failed"}
set default_nets [get_nets -hierarchical -quiet -filter {(activity_source == default) || (activity_source == Default) || (activity_source == DEFAULT)}]
# Complete remaining-default audit, crossing hierarchy at leaf connections.
# Hierarchical segments and canonical electrical nets are counted separately.
if {$::env(AUDIT_DEFAULT_NETS) eq "1"} {
  set audit_nets [get_nets -hierarchical -quiet -top_net_of_hierarchical_group \
    -filter {(activity_source == default) || (activity_source == Default) || (activity_source == DEFAULT)}]
  set nf [open [file join $REPORT_DIR default_nets.tsv] w]
  set cf [open [file join $REPORT_DIR default_connections.tsv] w]
  puts $nf "net\tsource\ttoggle_rate\tstatic_probability\tleaf_drivers\tleaf_loads\tleaf_inouts\tinput_ports\toutput_ports\tinout_ports\tconnection_count"
  puts $cf "net\tobject\tobject_class\tdirection\tcell\treference"
  set affected_cells ""
  set seen_cells [dict create]
  set audit_rows 0
  set audit_connections 0
  foreach_in_collection n $audit_nets {
    set nn [get_object_name $n]
    set leaf_drivers 0
    set leaf_loads 0
    set leaf_inouts 0
    set input_ports 0
    set output_ports 0
    set inout_ports 0
    set connections [all_connected -leaf $n]
    foreach_in_collection object $connections {
      set on [get_object_name $object]
      set class [diagnostic_attr $object object_class]
      set direction [diagnostic_attr $object direction]
      set cn ""
      set reference ""
      if {$class eq "pin"} {
        switch -- $direction {
          out {incr leaf_drivers}
          in {incr leaf_loads}
          inout {incr leaf_inouts}
          default {incr query_errors}
        }
        set cells [get_cells -quiet -of_objects $object]
        if {[sizeof_collection $cells] != 1} {
          incr query_errors
          set cn QUERY_ERROR
          set reference QUERY_ERROR
        } else {
          set cell [index_collection $cells 0]
          set cn [get_object_name $cell]
          set reference [diagnostic_attr $cell ref_name]
          if {![dict exists $seen_cells $cn]} {
            dict set seen_cells $cn 1
            append_to_collection affected_cells $cell
          }
        }
      } elseif {$class eq "port"} {
        switch -- $direction {
          in {incr input_ports}
          out {incr output_ports}
          inout {incr inout_ports}
          default {incr query_errors}
        }
      } else {incr query_errors}
      puts $cf [join [list $nn $on $class $direction $cn $reference] "\t"]
      incr audit_connections
    }
    puts $nf [join [list $nn [diagnostic_attr $n activity_source] \
      [diagnostic_attr $n toggle_rate] [diagnostic_attr $n static_probability] \
      $leaf_drivers $leaf_loads $leaf_inouts $input_ports $output_ports $inout_ports \
      [sizeof_collection $connections]] "\t"]
    incr audit_rows
    if {$audit_rows % 1000 == 0} {puts "DEFAULT NET AUDIT: $audit_rows canonical nets processed"}
  }
  close $nf
  close $cf
  set f [open [file join $REPORT_DIR default_audit_metrics.json] w]
  puts $f "{\"hierarchical_segment_count\":[sizeof_collection $default_nets],\"canonical_net_count\":$audit_rows,\"connection_count\":$audit_connections,\"affected_cell_count\":[dict size $seen_cells]}"
  close $f
  if {$audit_rows > 0} {
    redirect [file join $REPORT_DIR pt_default_net_power.rpt] {report_power -net_power -nosplit $audit_nets}
  } else {
    set f [open [file join $REPORT_DIR pt_default_net_power.rpt] w];puts $f "No default nets";close $f
  }
  if {[dict size $seen_cells] > 0} {
    # These are whole-cell totals, NOT power attributable only to default nets.
    redirect [file join $REPORT_DIR pt_default_affected_cell_power.rpt] {report_power -cell_power -nosplit $affected_cells}
  } else {
    set f [open [file join $REPORT_DIR pt_default_affected_cell_power.rpt] w];puts $f "No affected leaf cells";close $f
  }
  puts "DEFAULT NET AUDIT: GENERATED canonical_nets=$audit_rows connections=$audit_connections"
}


# Area-only inventory of the mapped implementation. No switching or power queries.
set primary_bits [sizeof_collection [all_inputs]]
if {$primary_bits != $::env(EXPECTED_PRIMARY_BITS)} {error "Wrong primary input bit count: $primary_bits"}
set sa_roots {u_branch0/gen_tiles_0__u_tile/u_array u_branch0/gen_tiles_1__u_tile/u_array u_branch0/gen_tiles_2__u_tile/u_array u_branch0/gen_tiles_3__u_tile/u_array u_branch1/gen_tiles_0__u_tile/u_array u_branch1/gen_tiles_1__u_tile/u_array u_branch1/gen_tiles_2__u_tile/u_array u_branch1/gen_tiles_3__u_tile/u_array}
set cacc_roots {u_branch0/gen_tiles_0__u_tile/u_dequant u_branch0/gen_tiles_1__u_tile/u_dequant u_branch0/gen_tiles_2__u_tile/u_dequant u_branch0/gen_tiles_3__u_tile/u_dequant u_branch1/gen_tiles_0__u_tile/u_dequant u_branch1/gen_tiles_1__u_tile/u_dequant u_branch1/gen_tiles_2__u_tile/u_dequant u_branch1/gen_tiles_3__u_tile/u_dequant}
set scope_roots [concat $sa_roots $cacc_roots]
foreach root $scope_roots {
  if {[sizeof_collection [get_cells -quiet $root]] != 1} {error "Missing scope boundary: $root"}
}
set parents [dict create]
foreach_in_collection cell [get_cells -hierarchical -quiet -filter {is_hierarchical == true}] {
  dict set parents [get_object_name $cell] [get_attribute $cell ref_name]
}
set whole_area 0.0
set sa_area 0.0
set backend_area 0.0
set rows 0
set sa_rows 0
set areas [dict create]
set f [open [file join $REPORT_DIR leaf_cells.tsv] w]
puts $f "cell\treference\tsequential\tsa_only\tbackend\tarea\tinternal\tswitching\tleakage\ttotal\tancestor_types"
foreach_in_collection cell [get_cells -hierarchical -quiet -filter {is_hierarchical == false}] {
  set name [get_object_name $cell]
  set ref [get_attribute $cell ref_name]
  if {![dict exists $areas $ref]} {
    set libcell [get_lib_cells -of_objects $cell]
    if {[sizeof_collection $libcell] != 1} {error "Missing or ambiguous linked library cell: $name"}
    set area [get_attribute $libcell area]
    if {![string is double -strict $area] || $area < 0} {error "Invalid library area: $name"}
    dict set areas $ref $area
  }
  set area [dict get $areas $ref]
  set whole_area [expr {$whole_area+$area}]
  set sa 0
  set cacc 0
  foreach sa_root $sa_roots {
    if {[string first "${sa_root}/" $name]==0} {set sa 1}
  }
  foreach cacc_root $cacc_roots {
    if {[string first "${cacc_root}/" $name]==0} {set cacc 1}
  }
  if {!($sa || $cacc)} {continue}
  set backend_area [expr {$backend_area+$area}]
  if {$sa} {set sa_area [expr {$sa_area+$area}];incr sa_rows}
  set owners {}
  set parent [file dirname $name]
  while {$parent ne "." && $parent ne "/"} {
    if {[dict exists $parents $parent]} {lappend owners "${parent}=[dict get $parents $parent]"}
    set parent [file dirname $parent]
  }
  puts $f [join [list $name $ref [get_attribute $cell is_sequential] $sa 1 $area [get_attribute $cell internal_power] [get_attribute $cell switching_power] [get_attribute $cell leakage_power] [get_attribute $cell total_power] [join $owners ";"]] "\t"]
  incr rows
}
close $f
if {$sa_rows < 1 || $rows <= $sa_rows} {error "Empty or invalid two-scope inventory"}
set f [open [file join $REPORT_DIR scope_area.json] w]
puts $f "{\"whole_design_cell_area\":$whole_area,\"sa_only_cell_area\":$sa_area,\"backend_cell_area\":$backend_area,\"backend_leaf_cells\":$rows,\"sa_leaf_cells\":$sa_rows,\"primary_input_bits\":$primary_bits,\"physical_implementation_run\":false}"
close $f
set f [open [file join $REPORT_DIR scope_paths.tsv] w]
puts $f "scope\troot"
foreach sa_root $sa_roots {puts $f "sa_only\t$sa_root"; puts $f "backend_sa\t$sa_root"}
foreach cacc_root $cacc_roots {puts $f "backend_cacc\t$cacc_root"}
close $f
puts "SIXWAY TWO-SCOPE AREA INVENTORY COMPLETE rows=$rows sa=$sa_rows"

set f [open [file join $REPORT_DIR backend_lib_pins.tsv] w]
puts $f "reference\tlib_cell\tpin\tdirection"
foreach ref [dict keys $areas] {
  set lc [get_lib_cells -quiet */$ref]
  if {[sizeof_collection $lc]!=1} {error "Missing or ambiguous mapped library reference: $ref"}
  foreach_in_collection pin [get_lib_pins -of_objects $lc] {
    puts $f [join [list $ref [get_object_name $lc] [file tail [get_object_name $pin]] [get_attribute $pin direction]] "\t"]
  }
}
close $f

set f [open [file join $REPORT_DIR metrics.json] w]
puts $f "{\"nominal_clock_ns\":1.0,\"setup_slack_ns\":$slack,\"sram64_count\":[sizeof_collection $macros],\"mapping_count\":$mapping_count,\"query_errors\":$query_errors,\"clock_leaf_connections\":[sizeof_collection $clock_connections]}"
close $f
puts "SIXWAY ACTIVITY POWER GENERATED query_errors=$query_errors"
if {$query_errors != 0} {exit 3}
exit 0
