################################################################################
# Cadence Innovus: Multi-Voltage Placement, CTS, Routing & Signoff
################################################################################

set DESIGN "soc_top"

file mkdir ../reports/05_place
file mkdir ../reports/06_cts
file mkdir ../reports/07_route
file mkdir ../reports/08_signoff
file mkdir ../outputs

# Restore the pre-placement database saved at the end of upf_to_preplace.tcl
restoreDesign ../outputs/04_preplace_ready.enc.dat $DESIGN

#-------------------------------------------------------------------------------
# 1. Multi-Voltage Standard-Cell Placement & Pre-CTS Optimization
#-------------------------------------------------------------------------------
# Prevent optimization from buffering across voltage domains illegally or
# touching already-inserted isolation/level-shifter cells
setOptMode -preserveModuleFunction true
setPlaceMode -fp false -timingDriven true -congEffort high -maxDensity 0.70

# Run timing-driven placement and pre-CTS optimization (automatically respects
# PD_SUBSYS_LOW voltage area boundaries and inserts domain-specific buffers)
place_opt_design

# Insert Tie-High / Tie-Low cells separately per power domain so tie cells
# connect to the matching domain power rail (VDD vs VVDD_LOW)
addTieHiLo -cell {TIEHI TIELO} -prefix TIE_TOP    -powerDomain PD_TOP
addTieHiLo -cell {TIEHI TIELO} -prefix TIE_SUBSYS -powerDomain PD_SUBSYS_LOW

# Hook up PG pins for all newly added optimization buffers and tie cells
globalNetConnect VDD      -type pgpin -pin VDD -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VDD      -type pgpin -pin TVDD -inst * -override
globalNetConnect VSS      -type pgpin -pin VSS -inst * -override

# Post-Placement Checks (Legality, UPF crossings, Congestion, Pre-CTS Timing)
checkPlace ../reports/05_place/check_place.rpt
verifyPowerDomain -isoNetPD -xNetPD > ../reports/05_place/verify_upf_postplace.rpt
trialRoute -maxRouteLayer 6
reportCongestion -overflow -hotSpot > ../reports/05_place/congestion.rpt
timeDesign -preCTS -outDir ../reports/05_place/timing_preCTS

saveDesign ../outputs/05_placed.enc

#-------------------------------------------------------------------------------
# 2. Multi-Voltage Clock Tree Synthesis (CTS) & Post-CTS Optimization
#-------------------------------------------------------------------------------
# Configure clock buffers/inverters (use Always-On buffers for clock nets
# crossing shutoff domains before reaching the domain's clock gate)
set_ccopt_property buffer_cells   {CLKBUF_X4 CLKBUF_X8 CLKBUF_X16}
set_ccopt_property inverter_cells {CLKINV_X4 CLKINV_X8}
set_ccopt_property always_on_buffer_cells {AON_CLKBUF_X4 AON_CLKBUF_X8}

# Set skew and transition targets across voltage corners
set_ccopt_property target_skew 0.05
set_ccopt_property target_max_trans 0.12

# Generate clock tree specification (automatically detects power domains & level shifters on clocks)
create_ccopt_clock_tree_spec -file ../outputs/ccopt.spec
source ../outputs/ccopt.spec

# Build and balance clock trees across PD_TOP (1.0V) and PD_SUBSYS_LOW (0.8V)
ccopt_design

# Connect PG pins on newly inserted clock buffers/inverters
globalNetConnect VDD      -type pgpin -pin VDD -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VDD      -type pgpin -pin TVDD -inst * -override
globalNetConnect VSS      -type pgpin -pin VSS -inst * -override

# Post-CTS Setup and Hold Optimization
optDesign -postCTS
optDesign -postCTS -hold

# Post-CTS Checks (Clock Skew/Latency, UPF integrity, Setup/Hold Timing)
report_ccopt_clock_trees -file ../reports/06_cts/clock_trees.rpt
report_ccopt_skew_groups -file ../reports/06_cts/skew_groups.rpt
verifyPowerDomain -isoNetPD -xNetPD > ../reports/06_cts/verify_upf_postcts.rpt
timeDesign -postCTS       -outDir ../reports/06_cts/timing_setup
timeDesign -postCTS -hold -outDir ../reports/06_cts/timing_hold

saveDesign ../outputs/06_cts.enc

#-------------------------------------------------------------------------------
# 3. Detail Routing (NanoRoute) & Post-Route Optimization
#-------------------------------------------------------------------------------
# Enable timing-driven and signal-integrity (crosstalk) driven routing
setNanoRouteMode -quiet -routeWithTimingDriven 1
setNanoRouteMode -quiet -routeWithSiDriven 1
setNanoRouteMode -quiet -drouteFixAntenna 1

# Run global and detail routing across all power domains
routeDesign -globalDetail

# Re-verify PG pin connections in case post-route opt inserts delay/hold buffers
setAnalysisMode -analysisType onChipVariation -cppr both
optDesign -postRoute
optDesign -postRoute -hold

globalNetConnect VDD      -type pgpin -pin VDD -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VDD      -type pgpin -pin TVDD -inst * -override
globalNetConnect VSS      -type pgpin -pin VSS -inst * -override

# Post-Route Timing & UPF Checks
verifyPowerDomain -isoNetPD -xNetPD > ../reports/07_route/verify_upf_postroute.rpt
timeDesign -postRoute       -outDir ../reports/07_route/timing_setup
timeDesign -postRoute -hold -outDir ../reports/07_route/timing_hold

saveDesign ../outputs/07_routed.enc

#-------------------------------------------------------------------------------
# 4. Multi-Voltage Filler Insertion & Signoff Export
#-------------------------------------------------------------------------------
# Insert domain-specific filler cells (standard fillers in PD_TOP; low-leakage
# or domain-specific fillers inside PD_SUBSYS_LOW)
addFiller -cell {FILL64 FILL32 FILL16 FILL8 FILL4 FILL2 FILL1} \
          -prefix FILL_TOP -powerDomain PD_TOP

addFiller -cell {FILL64 FILL32 FILL16 FILL8 FILL4 FILL2 FILL1} \
          -prefix FILL_SUBSYS -powerDomain PD_SUBSYS_LOW

# Final Signoff Verification (Geometry, Signal + Multi-Rail PG Connectivity, UPF)
verifyGeometry -report ../reports/08_signoff/verify_geometry.rpt
verifyConnectivity -type all -report ../reports/08_signoff/verify_connectivity.rpt
verifyPowerDomain -isoNetPD -xNetPD > ../reports/08_signoff/verify_upf_signoff.rpt

# Extract Multi-Corner RC Parasitics (SPEF)
extractRC
rcOut -spef ../outputs/${DESIGN}.spef

# Write Final Gate-Level Netlist (with PG pins for LVS/CLP), DEF, and GDSII
saveNetlist ../outputs/${DESIGN}_final.v
saveNetlist ../outputs/${DESIGN}_pg.v -includePowerGround -excludeLeafCell
defOut -floorplan -netlist -routing ../outputs/${DESIGN}.def
streamOut ../outputs/${DESIGN}.gds -mapFile ../pdk/gds/gds2.map -libName DesignLib -units 1000 -mode ALL

puts "=== Multi-Voltage Innovus Flow Completed Successfully ==="
exit
