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
set f [open [file join $REPORT_DIR leaf_area.tsv] w]
puts $f "cell\treference\tsequential\tsa_only\tbackend\tarea\tancestor_types"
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
  puts $f [join [list $name $ref [get_attribute $cell is_sequential] $sa 1 $area [join $owners ";"]] "\t"]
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
