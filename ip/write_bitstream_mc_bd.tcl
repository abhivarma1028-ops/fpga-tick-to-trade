# =============================================================================
# write_bitstream_mc_bd.tcl — generate the local verification bitstream from
# the already-routed impl_1 run, without re-running synthesis/implementation.
#
# ip/build_mc_bd.tcl's write_bitstream call failed DRC (NSTD-1 + UCIO-1: all
# 167 top-level ports have no IOSTANDARD/LOC). This is EXPECTED, not a defect:
# cdc_brain_top_wrapper is a Shell-owned OOC-style design (see
# ip/gen_mc_bd_cdc_waivers.py's header) -- on the real AWS F2 target, the
# Shell owns every physical pin and this design is delivered to AWS as an
# out-of-context DCP, never bitstream-generated standalone against real
# package pins. Assigning 167 fake pin/IOSTANDARD constraints purely to
# satisfy DRC on a design that structurally never terminates at a real pin
# would not make the resulting bitstream any more meaningful.
#
# Xilinx's own DRC message for both checks names the standard remedy for
# exactly this situation (IP verification / no real I/O plan yet):
#   set_property SEVERITY {Warning} [get_drc_checks NSTD-1]
#   set_property SEVERITY {Warning} [get_drc_checks UCIO-1]
# This matches the "local verification bitstream" scope explicitly chosen for
# tonight's build (as opposed to a real AWS F2-deployable AFI, which never
# goes through write_bitstream this way at all).
#
#   cd ~/Projects/HFT
#   vivado -mode batch -source ip/write_bitstream_mc_bd.tcl
# =============================================================================

set PROJ_DIR "/home/abhishek/IPs/projects/mc_bd"
set BD       "cdc_brain_top"

open_project $PROJ_DIR/mc_bd.xpr
open_run impl_1

set_property SEVERITY {Warning} [get_drc_checks NSTD-1]
set_property SEVERITY {Warning} [get_drc_checks UCIO-1]

set ID [get_property DIRECTORY [get_runs impl_1]]
write_bitstream -force $ID/${BD}_wrapper.bit

puts "\n================ BITSTREAM ================"
puts "bitstream: $ID/${BD}_wrapper.bit"
puts "size: [file size $ID/${BD}_wrapper.bit] bytes"
puts "============================================="
