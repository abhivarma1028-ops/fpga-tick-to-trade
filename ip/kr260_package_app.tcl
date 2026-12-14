# =============================================================================
# kr260_package_app.tcl -- turn the KR260 bitstream into a Linux app for
# `xmutil loadapp` (Ubuntu on the board). Run it in the Vivado Tcl Console after
# "Generate Bitstream" has finished (the project must be open):
#       set APP_NAME firstlight        ;# or hft
#       source ~/Projects/HFT/ip/kr260_package_app.tcl
# Output: <project>/app/<APP_NAME>/  <app>.bit.bin  <app>.dtbo  shell.json
# Deploy: bash ~/Projects/HFT/ip/kr260_deploy.sh <that folder>
#   <app>.bit.bin : bootgen -process_bitstream bin (the form the FPGA manager loads)
#   <app>.dtbo    : firmware name + the 100 MHz pl_clk0 (without it Linux leaves
#                   the fabric clock gated)
#   shell.json    : XRT_FLAT, one slot (same as AMD's k26-starter-kits app)
# Same packaging as the fpga-l3-orderbook board build, which loads and runs.
# =============================================================================
if {![info exists APP_NAME]} { set APP_NAME [expr {[string match *firstlight* [get_property NAME [current_project]]] ? "firstlight" : "hft"}] }
if {![info exists APP_PROJ_DIR]} { set APP_PROJ_DIR [get_property DIRECTORY [current_project]] }
set HFT "/home/abhishek/Projects/HFT"
set bits [glob -nocomplain "$APP_PROJ_DIR/[get_property NAME [current_project]].runs/impl_1/*.bit"]
if {![llength $bits]} { error "no bitstream in impl_1 yet: run Generate Bitstream first" }
set appdir "$APP_PROJ_DIR/app/$APP_NAME"
file mkdir $appdir
file copy -force [lindex $bits 0] "$appdir/$APP_NAME.bit"
set fh [open "$appdir/$APP_NAME.bif" w]; puts $fh "all:\n{\n  $appdir/$APP_NAME.bit\n}"; close $fh
set XB "$::env(XILINX_VIVADO)/bin"
exec "$XB/bootgen" -arch zynqmp -process_bitstream bin -image "$appdir/$APP_NAME.bif" -o "$appdir/$APP_NAME.bit.bin" -w on
set fh [open "$HFT/ip/kr260_app.dts.in"]; set dts [read $fh]; close $fh
set fh [open "$appdir/$APP_NAME.dts" w]; puts $fh [string map [list @APP@ $APP_NAME] $dts]; close $fh
exec "$XB/dtc" -@ -I dts -O dtb -o "$appdir/$APP_NAME.dtbo" "$appdir/$APP_NAME.dts"
set fh [open "$appdir/shell.json" w]; puts $fh "\{\n    \"shell_type\" : \"XRT_FLAT\",\n    \"num_slots\": \"1\"\n\}"; close $fh
file delete "$appdir/$APP_NAME.bit" "$appdir/$APP_NAME.bif" "$appdir/$APP_NAME.dts"
puts "==== board app ready: $appdir\n     deploy: bash $HFT/ip/kr260_deploy.sh $appdir"
