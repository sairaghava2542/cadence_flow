set DESIGN "counter_top"

set_db init_lib_search_path ../pdk/lib
set_db init_hdl_search_path ../rtl
set_db library slow_vdd1v0.lib

read_hdl ${DESIGN}.v
elaborate $DESIGN
read_sdc ../constraints/design.sdc

syn_generic
syn_map
syn_opt

write_hdl > ../outputs/${DESIGN}_netlist.v
write_sdc > ../outputs/${DESIGN}_mapped.sdc
report_timing > ../reports/synth_timing.rpt
report_area   > ../reports/synth_area.rpt
exit
