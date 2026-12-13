# One row per physical leaf. Keep missing attributes empty, including for SRAM.
set leaves [get_cells -hierarchical -quiet -filter {is_hierarchical == false}]
set area_by_ref [dict create]
set f [open leaf_power.tsv w]
puts $f "cell\tref\tsequential\tarea\tinternal\tswitching\tleakage\ttotal"
foreach_in_collection cell $leaves {
  set name [get_object_name $cell]
  set ref [get_attribute $cell ref_name]
  if {![dict exists $area_by_ref $ref]} {
    set libcell [get_lib_cells -of_objects $cell]
    if {[sizeof_collection $libcell] != 1} {error "Unresolved or ambiguous cell $name ($ref)"}
    dict set area_by_ref $ref [get_attribute $libcell area]
  }
  set row [list $name $ref [get_attribute -quiet $cell is_sequential] [dict get $area_by_ref $ref]]
  foreach attr {internal_power switching_power leakage_power total_power} {
    lappend row [get_attribute -quiet $cell $attr]
  }
  puts $f [join $row "\t"]
}
close $f
puts "SVT_LEAF_EXPORT count=[sizeof_collection $leaves]"
