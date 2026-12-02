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
################################################################################
# Post-Powerplan Sanity, Connectivity & Rail Checks - Cadence Innovus
################################################################################

file mkdir ../reports/postPowerplan

# 1. Power/Ground Connectivity Check (Opens, Floating Stripes & Unconnected Pins)
# Include all top-level and secondary/switched power nets (e.g., VDD, VDD_LOW, VVDD_LOW, VSS)
verifyConnectivity -nets {VDD VDD_LOW VVDD_LOW VSS} \
                   -type special \
                   -noAntenna \
                   -error 1000 \
                   -report ../reports/postPowerplan/pg_connectivity.rpt

# 2. Physical Geometry / DRC Check on Power Rings, Stripes & Rails
# Catches metal shorts, spacing violations, min-width, and max-width violations
verifyGeometry -noOverlap \
               -error 1000 \
               -report ../reports/postPowerplan/pg_geometry.rpt

# 3. Verify All Macro PG Pins & Endcap/Tap/Switch PG Pins Are Connected
# Lists any macro or physical cell instances whose power/ground pins remain unconnected
set open_pg_insts [dbGet -e [dbGet -p2 top.insts.pgTermNets 0x0].name]
if {[llength $open_pg_insts] > 0} {
    puts "WARNING: Instances with unconnected PG pins: $open_pg_insts"
} else {
    puts "PASS: All placed instances/macros have connected PG pins."
}

# 4. Early Static Rail / IR-Drop Sanity Check (Optional - Requires Power Grid Libraries)
# Verifies that the PG mesh delivers power from top-level PG ports/pads to all rails
set_rail_analysis_mode -method static \
                       -accuracy hd \
                       -power_grid_library {../pdk/pgv/techonly.cl} \
                       -ignore_shorts false
set_pg_nets -net VDD -voltage 1.0 -threshold 0.95
set_pg_nets -net VSS -voltage 0.0 -threshold 0.05
analyze_rail -type net -results_directory ../reports/postPowerplan/rail_check {VDD VSS}


saveDesign ../outputs/02_powerplan.enc
################################################################################
# Pre-Placement Setup, Physical Cell Insertion & Sanity Checks - Cadence Innovus
################################################################################

#-------------------------------------------------------------------------------
# 1. Insert Boundary / Endcap Cells (Prevents Well-Proximity & Row-Edge DRVs)
#-------------------------------------------------------------------------------
# Placed at the left and right ends of every standard-cell row (and macro/VA edges)
we neeed to set before adding 

setEndCapMode -leftEdge FILL2 -rightEdge FILL2 -prefix ENDCAP
addEndCap -coreBoundaryOnly -prefix ENDCAP

then this below is commented 
addEndCap -preCap ENDCAP_LEFT \
          -postCap ENDCAP_RIGHT \
          -prefix ENDCAP

#-------------------------------------------------------------------------------
# 2. Insert Well-Tap Cells (Prevents CMOS Latch-Up)
#-------------------------------------------------------------------------------
# Inserted periodically across standard-cell rows (adjust cellInterval per PDK rule)
addWellTap -cell WELLTAP_X1 \
           -cellInterval 30.0 \
           -checkerBoard \
           -prefix WELLTAP

#-------------------------------------------------------------------------------
# 3. Insert Decoupling Capacitors (Decap) & Spare Cells (Optional / Flow-Dependent)
#-------------------------------------------------------------------------------
# Pre-placed decap cells stabilize local IR drop near high-switching blocks/macros
# addDeCap -cell {DECAP16 DECAP8} -totCap 500.0 -prefix PRE_DECAP

# Spare cells allow post-mask metal-only ECO fixes later in the tapeout cycle
# createSpareModule -moduleName SPARE_MOD -cell {NAND2_X2 NOR2_X2 INV_X4 DFF_X2} -tie {TIEHI TIELO}
# placeSpareModule -moduleName SPARE_MOD -numModules 20 -prefix SPARE

#-------------------------------------------------------------------------------
# 4. Re-Connect Power/Ground Pins for All Newly Inserted Physical Cells
#-------------------------------------------------------------------------------
globalNetConnect VDD -type pgpin -pin VDD -inst * -override
globalNetConnect VSS -type pgpin -pin VSS -inst * -override
globalNetConnect VDD -type tiehi -inst * -override
globalNetConnect VSS -type tielo -inst * -override

#-------------------------------------------------------------------------------
# 5. Apply Placement Constraints, Path Groups & Density Controls
#-------------------------------------------------------------------------------
# Prevent standard cells from crowding narrow channels between hard macros
# createPlaceBlockage -type hard -box {x1 y1 x2 y2}
# createPlaceBlockage -type partial -density 55 -box {x1 y1 x2 y2}

# Group critical timing paths so place_opt_design prioritizes register-to-register paths

this weight is not working remove this switch and run this cmmds
group_path -name reg2reg -from [all_registers] -to [all_registers] -weight 5
group_path -name in2reg  -from [all_inputs]    -to [all_registers] -weight 2
group_path -name reg2out -from [all_registers] -to [all_outputs]   -weight 2

# Set Don't-Use attributes on slow, weak, or clock-only cells during data-path placement
set_dont_use [get_lib_cells */*CLKBUF*]
set_dont_use [get_lib_cells */*CLKINV*]
set_dont_use [get_lib_cells */*_X0*]

# Configure placement engine modes (timing-driven, congestion effort, max cell density)
setPlaceMode -reset
setPlaceMode -fp false \
             -timingDriven true \
             -congEffort high \
             -maxDensity 0.70 \
             -place_global_place_io_pins false

# Configure pre-CTS optimization modes
setOptMode -reset
setOptMode -fixCap true \
           -fixTran true \
           -fixFanoutLoad true \
           -usefulSkew true

#-------------------------------------------------------------------------------
# 6. Pre-Placement Sanity & Legality Checks
#-------------------------------------------------------------------------------
file mkdir ../reports/prePlacement

# Verify endcaps, well taps, and macros sit legally on standard-cell rows
checkPlace ../reports/prePlacement/check_place.rpt

# Verify no floating PG pins exist on endcaps/well-taps and no DRC shorts on power grid
verifyConnectivity -nets {VDD VSS} -type special -noAntenna \
                   -report ../reports/prePlacement/pg_connectivity.rpt

# Verify SDC constraints, active clocks, and path groups before optimization starts
check_timing -verbose > ../reports/prePlacement/check_timing.rpt

# Save clean Pre-Placement checkpoint
saveDesign ../outputs/pre_placement.enc
#-------------------------------------------------------------------------------
# 4. Placement & Pre-CTS Optimization
#-------------------------------------------------------------------------------
setPlaceMode -fp false -timingDriven true -congEffort high
place_opt_design

# Add Tie-High / Tie-Low cells
addTieHiLo -cell {TIEHI TIELO} -prefix TIE

timeDesign -preCTS -outDir ../reports/preCTS
saveDesign ../outputs/03_placement.enc

################################################################################
# Cadence Innovus: Detailed Placement & Pre-CTS Optimization Script
################################################################################

set DESIGN "soc_top"
file mkdir ../reports/placement
file mkdir ../outputs

# Restore pre-placement database (with floorplan, power grid, endcaps, well taps)
restoreDesign ../outputs/pre_placement.enc.dat $DESIGN

#-------------------------------------------------------------------------------
# 1. Scan Chain Configuration (Required if Netlist Contains DFT Scan Chains)
#-------------------------------------------------------------------------------
# Load scan chain definitions (SCANDEF) so placement reorders scan flops to
# minimize routing congestion and wirelength instead of dragging long scan nets
# defIn ../inputs/${DESIGN}_scan.def
# setScanReorderMode -compLogic true

#-------------------------------------------------------------------------------
# 2. Configure Placement Engine Modes (Global + Detail Placement)
#-------------------------------------------------------------------------------
setPlaceMode -reset
setPlaceMode -fp false \
             -timingDriven true \
             -congEffort high \
             -maxDensity 0.70 \
             -place_global_place_io_pins false \
             -place_global_uniform_density true \
             -place_detail_legalization_inst_gap 2 \
             -place_detail_check_cut_spacing true

#-------------------------------------------------------------------------------
# 3. Configure Pre-CTS Timing & DRV Optimization Modes
#-------------------------------------------------------------------------------
setOptMode -reset
setOptMode -fixCap true \
           -fixTran true \
           -fixFanoutLoad true \
           -maxLength 300 \
           -usefulSkew true \
           -usefulSkewPreCTS true \
           -effort high \
           -leakageToDynamicRatio 0.5

#-------------------------------------------------------------------------------
# 4. Run Integrated Global Placement, Detail Placement & Pre-CTS Optimization
#-------------------------------------------------------------------------------
# place_opt_design executes:
#   1) Timing- and congestion-driven global placement
#   2) Scan-chain reordering (if SCANDEF is loaded)
#   3) Detail placement & site legalization (refinePlace)
#   4) Pre-CTS buffer insertion, gate sizing, and DRV/setup optimization
place_opt_design

#-------------------------------------------------------------------------------
# 5. Optional: Incremental Congestion / Timing Recovery Pass (If Needed)
#-------------------------------------------------------------------------------
# Uncomment if initial placement shows residual setup WNS < 0 or overflow > 1%
# optDesign -preCTS -incr

#-------------------------------------------------------------------------------
# 6. Insert Tie-High / Tie-Low Cells & Re-Hook Power/Ground Nets
#-------------------------------------------------------------------------------
# Replace any direct 1'b0 / 1'b1 net connections with dedicated TIEHI/TIELO cells
setTieHiLoMode -reset -cell {TIEHI TIELO} -maxDistance 50.0 -maxFanOut 8
addTieHiLo -cell {TIEHI TIELO} -prefix TIE

# Re-run globalNetConnect so newly added buffers, inverters, and tie cells
# have their VDD/VSS pins hooked up before verification and CTS
globalNetConnect VDD -type pgpin -pin VDD -inst * -override
globalNetConnect VSS -type pgpin -pin VSS -inst * -override
globalNetConnect VDD -type tiehi -inst * -override
globalNetConnect VSS -type tielo -inst * -override

#-------------------------------------------------------------------------------
# 7. Detail Placement Legality & Final Legalization Check
#-------------------------------------------------------------------------------
# Run refinePlace if any post-placement tie cells need snapping to legal rows
refinePlace -preserveTeardrop true

# Verify 0 cell overlaps, 0 row/site violations, and 0 out-of-core instances
checkPlace ../reports/placement/check_place.rpt

#-------------------------------------------------------------------------------
# 8. Post-Placement Congestion, Timing & Utilization Reports
#-------------------------------------------------------------------------------
# Trial route to measure early global routing congestion
trialRoute -maxRouteLayer 6
reportCongestion -overflow -hotSpot > ../reports/placement/congestion.rpt

# Extract pre-route RC parasitics and generate pre-CTS setup & DRV reports
setExtractRCMode -engine preRoute
extractRC
timeDesign -preCTS -outDir ../reports/placement/preCTS_timing
report_constraint -all_violators > ../reports/placement/preCTS_violators.rpt

# Generate cell utilization, instance count, and area summary
summaryReport -noHtml -outfile ../reports/placement/summary.rpt

# Verify PG rail connectivity on all newly placed standard cells
verifyConnectivity -nets {VDD VSS} -type special -noAntenna \
                   -report ../reports/placement/pg_connectivity.rpt

# Save checkpoint ready for Clock Tree Synthesis (CTS)
saveDesign ../outputs/post_placement.enc

puts "=== Placement & Pre-CTS Optimization Completed Successfully ==="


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
 # new script 

 ################################################################################
# Cadence Innovus: Clock Tree Synthesis (CCOpt) & Post-CTS Optimization Script
################################################################################

set DESIGN "soc_top"
file mkdir ../reports/cts
file mkdir ../outputs

# Restore post-placement database (clean checkPlace, zero DRVs, tie cells inserted)
restoreDesign ../outputs/post_placement.enc.dat $DESIGN

#-------------------------------------------------------------------------------
# 1. Define Non-Default Rules (NDR) for Clock Trunk & Leaf Routing
#-------------------------------------------------------------------------------
# Double-Width, Double-Spacing (2W2S) reduces clock wire resistance (EM/IR)
# and minimizes crosstalk coupling onto adjacent signal nets.
# (Adjust width/spacing multipliers to match your PDK tech LEF minimum rules)
add_ndr -name NDR_2W2S \
        -width_multiplier   {M3:M6 2} \
        -spacing_multiplier {M3:M6 2} \
        -generate_via

# Optional: Single-Width, Double-Spacing (1W2S) for dense leaf-level clock nets
add_ndr -name NDR_1W2S \
        -width_multiplier   {M2:M4 1} \
        -spacing_multiplier {M2:M4 2}

# Create route types associating NDRs, preferred metal layers, and VSS shielding
# Top/Trunk clock nets: high metal layers (M5-M6), 2W2S NDR, and ground shielding
create_route_type -name clk_trunk_type \
                  -non_default_rule NDR_2W2S \
                  -top_preferred_layer M6 \
                  -bottom_preferred_layer M5 \
                  -preferred_routing_layer_effort high \
                  -shield_net VSS \
                  -shield_side both_side

# Leaf clock nets: intermediate layers (M3-M4), 1W2S NDR (no shield to save track space)
create_route_type -name clk_leaf_type \
                  -non_default_rule NDR_1W2S \
                  -top_preferred_layer M4 \
                  -bottom_preferred_layer M3 \
                  -preferred_routing_layer_effort high

# Assign route types to CCOpt net categories
set_ccopt_property route_type -net_type top   clk_trunk_type
set_ccopt_property route_type -net_type trunk clk_trunk_type
set_ccopt_property route_type -net_type leaf  clk_leaf_type

#-------------------------------------------------------------------------------
# 2. Configure CCOpt Clock Cells, Skew/Transition Targets & Multi-Voltage Rules
#-------------------------------------------------------------------------------
set_ccopt_mode -reset

# Specify balanced clock buffers, clock inverters, and integrated clock gates (ICGs)
# Avoid ultra-weak (_X1/_X2) or ultra-large (_X32) cells to keep slew uniform
set_ccopt_property buffer_cells         {CLKBUF_X4 CLKBUF_X8 CLKBUF_X12 CLKBUF_X16}
set_ccopt_property inverter_cells       {CLKINV_X4 CLKINV_X8 CLKINV_X12 CLKINV_X16}
set_ccopt_property clock_gating_cells   {CLKGATE_X4 CLKGATE_X8}

# For multi-voltage / power-gated domains: specify Always-On (AON) clock buffers
# used on clock paths traversing a shutoff domain before the domain's sleep gate
set_ccopt_property always_on_buffer_cells   {AON_CLKBUF_X4 AON_CLKBUF_X8}
set_ccopt_property always_on_inverter_cells {AON_CLKINV_X4 AON_CLKINV_X8}

# Set target clock skew, max transition (slew), and max fanout limits
set_ccopt_property target_skew            0.050   ;# 50 ps target local/global skew
set_ccopt_property target_max_trans       0.120   ;# 120 ps max clock transition
set_ccopt_property max_fanout             24
set_ccopt_property cts_use_inverters      true    ;# Prefer inverter pairs for better duty cycle

# Enable useful skew during CTS if needed (disable if strict zero-skew is required)
set_ccopt_property useful_skew            true
set_ccopt_property useful_skew_max_allowed_delay 0.150

#-------------------------------------------------------------------------------
# 3. Generate & Source Clock Tree Specification (CCOpt Spec)
#-------------------------------------------------------------------------------
# Automatically builds skew groups from active SDC clocks, generated clocks,
# and multi-mode analysis views
create_ccopt_clock_tree_spec -file ../outputs/ccopt.spec
source ../outputs/ccopt.spec

#-------------------------------------------------------------------------------
# 4. Run Clock Tree Synthesis & Clock Routing (ccopt_design)
#-------------------------------------------------------------------------------
# ccopt_design builds the clock tree, balances skew across sinks, and routes
# clock nets using NanoRoute with the assigned NDR and VSS shielding rules
ccopt_design -outDir ../reports/cts/ccopt_logs

#-------------------------------------------------------------------------------
# 5. Re-Connect Power/Ground Pins for Newly Inserted Clock Buffers & Shielding
#-------------------------------------------------------------------------------
# Critical in multi-voltage flows so clock buffers inside PD_SUBSYS_LOW connect
# to VVDD_LOW while AON buffers connect their backup pin (TVDD) to always-on VDD
globalNetConnect VDD      -type pgpin -pin VDD  -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD  -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VDD      -type pgpin -pin TVDD -inst * -override
globalNetConnect VSS      -type pgpin -pin VSS  -inst * -override

#-------------------------------------------------------------------------------
# 6. Post-CTS Setup & Hold Timing Optimization
#-------------------------------------------------------------------------------
# Switch clocks from ideal mode to propagated mode across all active views
set_propagated_clock [all_clocks]

# Enable On-Chip Variation (OCV / AOCV / POCV) and Clock Path Pessimism Removal (CPPR)
setAnalysisMode -analysisType onChipVariation -cppr both

# Configure optimization engine to fix setup, hold, and residual DRVs
setOptMode -reset
setOptMode -fixCap true \
           -fixTran true \
           -fixFanoutLoad true \
           -usefulSkew true \
           -usefulSkewPostCTS true \
           -holdTargetSlack 0.020 \
           -setupTargetSlack 0.010

# Run Post-CTS Setup Optimization first, followed by Hold Fixing
optDesign -postCTS
optDesign -postCTS -hold

# Re-hook PG pins in case optDesign inserted delay buffers for hold fixing
globalNetConnect VDD      -type pgpin -pin VDD  -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD  -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VDD      -type pgpin -pin TVDD -inst * -override
globalNetConnect VSS      -type pgpin -pin VSS  -inst * -override

# Legalize placement of any newly added clock/hold buffers
refinePlace -preserveTeardrop true

#-------------------------------------------------------------------------------
# 7. Post-CTS Verification: Skew, Latency, Pulse Width, Timing & UPF Checks
#-------------------------------------------------------------------------------
# 1) Detailed Clock Tree Structure, Buffer Count & Insertion Delay (Latency)
report_ccopt_clock_trees -file ../reports/cts/clock_trees.rpt

# 2) Skew Group Summary (Min/Max Insertion Delay, Global & Local Skew)
report_ccopt_skew_groups -file ../reports/cts/skew_groups.rpt

# 3) Minimum Pulse Width & Duty-Cycle Distortion Check on Clock Pins
report_min_pulse_width -all_violators > ../reports/cts/min_pulse_width.rpt

# 4) Post-CTS Setup & Hold Timing Reports (Propagated Clocks + OCV/CPPR)
timeDesign -postCTS       -outDir ../reports/cts/postCTS_setup
timeDesign -postCTS -hold -outDir ../reports/cts/postCTS_hold
report_constraint -all_violators > ../reports/cts/postCTS_violators.rpt

# 5) Check Clock Net Routing Status, NDR Application & Shielding Coverage
verify_drc -check_only regular -report ../reports/cts/clock_route_drc.rpt

# 6) Verify Placement Legality, PG Connectivity & UPF Domain Integrity
checkPlace ../reports/cts/check_place.rpt
verifyPowerDomain -isoNetPD -xNetPD > ../reports/cts/verify_upf_postcts.rpt
verifyConnectivity -nets {VDD VVDD_LOW VSS} -type special -noAntenna \
                   -report ../reports/cts/pg_connectivity.rpt

# Save clean Post-CTS checkpoint ready for Detail Routing (routeDesign)
saveDesign ../outputs/post_cts.enc

puts "=== CTS & Post-CTS Optimization Completed Successfully ==="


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
#new script 
################################################################################
# Cadence Innovus: Detail Routing (NanoRoute), Post-Route SI Opt & Signoff
################################################################################

set DESIGN "soc_top"
file mkdir ../reports/route
file mkdir ../reports/postRoute_opt
file mkdir ../reports/signoff
file mkdir ../outputs

# Restore post-CTS database (clock trees routed, post-CTS setup/hold closed)
restoreDesign ../outputs/post_cts.enc.dat $DESIGN

#-------------------------------------------------------------------------------
# 1. Configure NanoRoute Modes (Timing, SI/Crosstalk, Multi-Cut Vias & Antenna)
#-------------------------------------------------------------------------------
setNanoRouteMode -reset

# Restrict signal routing to legal metal stack (keep top thick power layers free)
setNanoRouteMode -routeTopRoutingLayer    6
setNanoRouteMode -routeBottomRoutingLayer 1

# Enable timing-driven and signal-integrity (crosstalk-aware) detail routing
setNanoRouteMode -routeWithTimingDriven true
setNanoRouteMode -routeWithSiDriven     true

# Enable automatic antenna violation fixing (layer hopping & diode insertion)
setNanoRouteMode -drouteFixAntenna      true
setNanoRouteMode -routeInsertAntennaDiode true
setNanoRouteMode -routeAntennaCellName  "ANTENNA_X1"

# Enable concurrent multi-cut (double-cut) via insertion for yield & EM reliability
setNanoRouteMode -drouteUseMultiCutViaEffort high
setNanoRouteMode -droutePostRouteSwapVia     multiCut

# Protect already-routed clock nets so signal routing does not disturb clock NDR/shields
setNanoRouteMode -routeStrictlyHonorNonDefaultRule true

#-------------------------------------------------------------------------------
# 2. Execute Global & Detail Signal Routing
#-------------------------------------------------------------------------------
routeDesign -globalDetail

# Optional: Run dedicated post-route via/wire optimization pass if single-cut vias remain
routeDesign -viaOpt
routeDesign -wireOpt

# Save checkpoint immediately after detail routing
saveDesign ../outputs/07_routed_raw.enc

#-------------------------------------------------------------------------------
# 3. Post-Route Parasitic Extraction & Timing/SI Analysis Setup
#-------------------------------------------------------------------------------
# Switch RC extraction engine from preRoute to postRoute (detail extraction)
setExtractRCMode -reset
setExtractRCMode -engine postRoute \
                 -effortLevel medium \
                 -coupled true

# Enable Signal Integrity (Crosstalk Delta-Delay & Glitch) and OCV/CPPR analysis
setSIMode -reset
setSIMode -analysisType aae \
          -enable_glitch_report true \
          -enable_delay_report true

setAnalysisMode -reset
setAnalysisMode -analysisType onChipVariation \
                -cppr both

# Extract coupled RC parasitics for post-route timing and crosstalk analysis
extractRC

#-------------------------------------------------------------------------------
# 4. Post-Route Timing, DRV & Crosstalk (SI) Optimization
#-------------------------------------------------------------------------------
setOptMode -reset
setOptMode -fixCap true \
           -fixTran true \
           -fixFanoutLoad true \
           -fixHoldAllowSetupTnsDegrade false \
           -setupTargetSlack 0.010 \
           -holdTargetSlack  0.015 \
           -effort high

# Pass 1: Fix residual setup, max_tran/max_cap DRVs, and SI crosstalk delta delays
optDesign -postRoute

# Pass 2: Fix post-route hold violations (inserts buffers and reroutes incrementally)
optDesign -postRoute -hold

# Re-connect PG pins in case optDesign inserted delay/hold buffers or antenna diodes
globalNetConnect VDD      -type pgpin -pin VDD  -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD  -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VDD      -type pgpin -pin TVDD -inst * -override
globalNetConnect VSS      -type pgpin -pin VSS  -inst * -override

# Incremental detail route cleanup to close any small ECO tracks opened by optDesign
ecoRoute -fix_drc

# Final post-route extraction and timing signoff check
extractRC
timeDesign -postRoute       -outDir ../reports/postRoute_opt/timing_setup
timeDesign -postRoute -hold -outDir ../reports/postRoute_opt/timing_hold
timeDesign -postRoute -si   -outDir ../reports/postRoute_opt/timing_si
report_constraint -all_violators > ../reports/postRoute_opt/postRoute_violators.rpt

saveDesign ../outputs/08_postroute_opt.enc

#-------------------------------------------------------------------------------
# 5. Multi-Voltage Filler Cell & Decap Insertion (N-Well Continuity)
#-------------------------------------------------------------------------------
# Insert domain-scoped filler cells (largest widths first, down to FILL1)
# Keeping filler insertion scoped per power domain prevents N-well/rail shorts
addFiller -cell {DECAP16 DECAP8 FILL64 FILL32 FILL16 FILL8 FILL4 FILL2 FILL1} \
          -prefix FILL_TOP \
          -powerDomain PD_TOP \
          -fitGap

addFiller -cell {DECAP16 DECAP8 FILL64 FILL32 FILL16 FILL8 FILL4 FILL2 FILL1} \
          -prefix FILL_SUBSYS \
          -powerDomain PD_SUBSYS_LOW \
          -fitGap

# Connect PG pins on all newly inserted filler and decap cells
globalNetConnect VDD      -type pgpin -pin VDD -powerDomain PD_TOP        -override
globalNetConnect VVDD_LOW -type pgpin -pin VDD -powerDomain PD_SUBSYS_LOW -override
globalNetConnect VSS      -type pgpin -pin VSS -inst * -override

#-------------------------------------------------------------------------------
# 6. Pre-Signoff Physical, Connectivity, Antenna & UPF Verification
#-------------------------------------------------------------------------------
# 1) Geometry / DRC check (shorts, spacing, min-width, notch, off-grid errors)
verifyGeometry -error 1000 -report ../reports/signoff/verify_geometry.rpt

# 2) Full Connectivity check (both signal nets and special PG nets)
verifyConnectivity -type all -error 1000 -report ../reports/signoff/verify_connectivity.rpt

# 3) Process Antenna check (verifies all gate oxide ratios pass foundry rules)
verifyProcessAntenna -error 1000 -report ../reports/signoff/verify_antenna.rpt

# 4) Multi-cut Via coverage summary
report_route -multi_cut > ../reports/signoff/multicut_via.rpt

# 5) Final Multi-Voltage UPF Domain & Crossing Integrity check
verifyPowerDomain -isoNetPD -xNetPD > ../reports/signoff/verify_upf_signoff.rpt

#-------------------------------------------------------------------------------
# 7. Signoff Exports: SPEF, Gate-Level Netlists (STA & LVS), DEF & GDSII
#-------------------------------------------------------------------------------
# Export coupled parasitic SPEF per RC corner for PrimeTime / Tempus signoff STA
rcOut -spef ../outputs/${DESIGN}_rc_worst.spef -rc_corner rc_worst
rcOut -spef ../outputs/${DESIGN}_rc_best.spef  -rc_corner rc_best

# Export logical Verilog netlist (without PG pins) for post-layout gate-level sim & STA
saveNetlist ../outputs/${DESIGN}_signoff.v

# Export physical Verilog netlist (WITH PG pins, excluding physical-only filler cells
# that have no schematic subcircuit, or matching your LVS blackbox/subckt rules)
saveNetlist ../outputs/${DESIGN}_lvs.v \
            -includePowerGround \
            -excludeLeafCell \
            -phys \
            -excludeCellInst {FILL64 FILL32 FILL16 FILL8 FILL4 FILL2 FILL1}

# Export routed DEF for third-party physical verification or floorplan reuse
defOut -floorplan -netlist -routing ../outputs/${DESIGN}_signoff.def

# Stream out GDSII layout using foundry layer map file
streamOut ../outputs/${DESIGN}_signoff.gds \
          -mapFile ../pdk/gds/gds2.map \
          -libName DesignLib \
          -units 1000 \
          -mode ALL \
          -merge {../pdk/gds/stdcells.gds ../pdk/gds/sram_macro.gds}

# Save final signoff Innovus database
saveDesign ../outputs/09_signoff_final.enc

puts "=== Routing, Post-Route SI Optimization & Signoff Export Completed ==="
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
