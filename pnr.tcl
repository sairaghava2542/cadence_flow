################################################################################
# Full RTL-to-GDSII Physical Design Flow - Cadence Innovus
################################################################################

set DESIGN "counter_top"
set LEF_FILES [list ../pdk/lef/tech.lef ../pdk/lef/stdcells.lef]
set NETLIST "../outputs/${DESIGN}_netlist.v"
set MMMC_FILE "./view_definition.tcl"

file mkdir ../reports
file mkdir ../outputs

#-------------------------------------------------------------------------------
# 1. Design Import & Initialization
#-------------------------------------------------------------------------------
set init_verilog $NETLIST
set init_design_netlisttype "Verilog"
set init_design_settop 1
set init_top_cell $DESIGN
set init_lef_file $LEF_FILES
set init_mmmc_file $MMMC_FILE
set init_pwr_net {VDD}
set init_gnd_net {VSS}

init_design

set in_ports    [dbGet -e [dbGet -p top.terms.direction input].name]
set out_ports   [dbGet -e [dbGet -p top.terms.direction output].name]
set inout_ports [dbGet -e [dbGet -p top.terms.direction inout].name]
set all_clks    [dbGet -e head.clocks.name]

puts "Input Ports  ([llength $in_ports])  : $in_ports"
puts "Output Ports ([llength $out_ports]) : $out_ports"
puts "Inout Ports  ([llength $inout_ports]) : $inout_ports"
puts "Active Clocks ([llength $all_clks]) : $all_clks"

# 4. Run Design & Timing Sanity Checks
checkDesign -all -outDir ../reports/import_sanity_checks
check_timing -verbose > ../reports/import_sanity_checks/check_timing.rpt

#-------------------------------------------------------------------------------
# 2. Floorplanning
#-------------------------------------------------------------------------------
# Aspect ratio 1.0, 70% core utilization, 10um core-to-die margins
floorPlan -site CoreSite -r 1.0 0.70 10.0 10.0 10.0 10.0

# Place I/O pins automatically around the boundary
assignIoPins -pin *
 #or we can do like this for set of input pins or clocks 
 set target_inputs {reset_n scan_en test_mode enable_in}

editPin -pin $target_inputs \
        -side LEFT \
        -layer M4 \
        -spreadType CENTER \
        -spacing 2.0 \
        -fixedPin 1
## Option A: Unplace ALL top-level I/O ports
dbSet top.terms.pStatus unplaced
#Fix All Top-Level I/O Ports
dbSet top.terms.pStatus fixed
# Verify all I/O pins sit legally on routing tracks with zero overlaps
checkPinAssignment > ../reports/02_floorplan/check_pins.rpt

# Option B: If macros were placed manually in GUI, lock them so placement cannot move them
setInstancePlacementStatus -allHardMacros -status fixed

# Add placement halo (keepout margin) around all hard macros so std cells do not crowd macro pins
# Margin order: Left Bottom Right Top (in um)
addHaloToBlock {15.0 15.0 15.0 15.0} -allMacro

# Add routing blockage over macros on lower metal layers (M1-M3) to prevent signal shorting
addRoutingHalo -space 5.0 -bottom M1 -top M3 -allMacro

saveDesign ../outputs/01_floorplan.enc

#-------------------------------------------------------------------------------
# 3. Power Planning (Rings & Stripes)
#-------------------------------------------------------------------------------
globalNetConnect VDD -type pgpin -pin VDD -inst * -module {}
globalNetConnect VSS -type pgpin -pin VSS -inst * -module {}
globalNetConnect VDD -type tiehi -inst * -module {}
globalNetConnect VSS -type tielo -inst * -module {}

# Core Power Ring (Metal 5 & Metal 6)
addRing -nets {VDD VSS} -type core_rings -follow core \
        -layer {top M5 bottom M5 left M6 right M6} \
        -width {top 2.0 bottom 2.0 left 2.0 right 2.0} \
        -spacing {top 1.0 bottom 1.0 left 1.0 right 1.0} \
        -offset {top 2.0 bottom 2.0 left 2.0 right 2.0}

# Vertical Power Stripes (Metal 6)
addStripe -nets {VDD VSS} -layer M6 -direction vertical \
          -width 1.5 -spacing 1.0 -set_to_set_distance 25.0 \
          -start_from left -start_offset 10.0

# Follow-pin routing for standard cell rails (Metal 1)
sroute -connect { blockPin padPin padRing corePin floatingStripe } \
       -layerChangeRange { M1 M6 } \
       -allowJogging 1 -allowLayerChange 1


# do tafter placemnt : checkPlace ../reports/04_preplace/preplace_check_place.rpt
verifyConnectivity -nets {VDD VDD_LOW VSS} -type special -noAntenna \
                   -report ../reports/04_preplace/final_pg_check.rpt
                   
saveDesign ../outputs/02_powerplan.enc

#-------------------------------------------------------------------------------
# 4. Placement & Pre-CTS Optimization
#-------------------------------------------------------------------------------
setPlaceMode -fp false -timingDriven true -congEffort high
place_opt_design

# Add Tie-High / Tie-Low cells
addTieHiLo -cell {TIEHI TIELO} -prefix TIE

timeDesign -preCTS -outDir ../reports/preCTS
saveDesign ../outputs/03_placement.enc

#-------------------------------------------------------------------------------
# 5. Clock Tree Synthesis (CTS) & Post-CTS Optimization
#-------------------------------------------------------------------------------
# Configure CTS buffers and inverters (adjust cell names per PDK)
set_ccopt_property buffer_cells {CLKBUF_X4 CLKBUF_X8 CLKBUF_X16}
set_ccopt_property inverter_cells {CLKINV_X4 CLKINV_X8}
set_ccopt_property target_skew 0.05
set_ccopt_property target_max_trans 0.12

create_ccopt_clock_tree_spec
ccopt_design

# Hold and setup fixing post-CTS
optDesign -postCTS
optDesign -postCTS -hold

timeDesign -postCTS -outDir ../reports/postCTS
timeDesign -postCTS -hold -outDir ../reports/postCTS_hold
saveDesign ../outputs/04_cts.enc

#-------------------------------------------------------------------------------
# 6. NanoRoute & Post-Route Optimization
#-------------------------------------------------------------------------------
setNanoRouteMode -quiet -timingEngine {}
setNanoRouteMode -quiet -routeWithTimingDriven 1
setNanoRouteMode -quiet -routeWithSiDriven 1
setNanoRouteMode -quiet -drouteEndIteration default

routeDesign -globalDetail

# Post-route timing and SI optimization
setAnalysisMode -analysisType onChipVariation -cppr both
optDesign -postRoute
optDesign -postRoute -hold

timeDesign -postRoute -outDir ../reports/postRoute
timeDesign -postRoute -hold -outDir ../reports/postRoute_hold
saveDesign ../outputs/05_routed.enc

#-------------------------------------------------------------------------------
# 7. Signoff Checks, Fillers & Stream Out
#-------------------------------------------------------------------------------
# Add Filler Cells (largest to smallest)
addFiller -cell {FILL64 FILL32 FILL16 FILL8 FILL4 FILL2 FILL1} -prefix FILLER

# Physical Verification (Geometry & Connectivity)
verifyGeometry -report ../reports/verify_geometry.rpt
verifyConnectivity -type all -report ../reports/verify_connectivity.rpt

# Extract Parasitics (SPEF)
extractRC
rcOut -spef ../outputs/${DESIGN}.spef

# Write Final Netlist, DEF, and GDSII
saveNetlist ../outputs/${DESIGN}_final.v
defOut -floorplan -netlist -routing ../outputs/${DESIGN}.def
streamOut ../outputs/${DESIGN}.gds -mapFile ../pdk/gds/gds2.map -libName DesignLib -units 1000 -mode ALL

# Summary Area & Power Reports
report_area  > ../reports/final_area.rpt
report_power > ../reports/final_power.rpt

puts "=== Innovus PnR Flow Completed Successfully ==="
exit
