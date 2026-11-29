# Clock definition (500 MHz)
create_clock -name core_clk -period 2.0 [get_ports clk]

# Clock uncertainty & transition
set_clock_uncertainty -setup 0.15 [get_clocks core_clk]
set_clock_uncertainty -hold  0.08 [get_clocks core_clk]
set_clock_transition 0.10 [get_clocks core_clk]

# Input / Output delays (30% of clock period)
set_input_delay  -clock core_clk -max 0.6 [remove_from_collection [all_inputs] [get_ports clk]]
set_input_delay  -clock core_clk -min 0.2 [remove_from_collection [all_inputs] [get_ports clk]]

set_output_delay -clock core_clk -max 0.6 [all_outputs]
set_output_delay -clock core_clk -min 0.2 [all_outputs]

# Load and driving cell assumptions
set_load 0.05 [all_outputs]
