# Same 50ps uncertainty / 100ps I/O / 0.010 load contract as existing E2E.
# Only rst_n is excluded; clear_i and all valid/ready controls stay timed.
if {![info exists AXCORE_CLOCK_NS]} {error "Set AXCORE_CLOCK_NS"}
create_clock -name clk -period $AXCORE_CLOCK_NS [get_ports clk]
set_clock_uncertainty 0.050 [get_clocks clk]
set_input_delay 0.100 -clock clk [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
set_output_delay 0.100 -clock clk [all_outputs]
set_false_path -from [get_ports rst_n]
set_load 0.010 [all_outputs]
