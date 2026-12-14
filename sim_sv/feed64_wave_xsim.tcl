# Vivado XSim waves for tb_feed64_wave (source in the Tcl Console after launch_simulation).
# Simulation sources: ../rtl/{udp_rx,mold_hdr_capture,mold_ab_arbiter,mold_ab_grant,mold_rx,
#   mold_feed,feed_front64,mold_rx64,mold_feed64}.sv, ../sim/feed64_diff_top.sv,
#   tb_feed64_wave.sv + feed64_wave.svh; top = tb_feed64_wave
set tb /tb_feed64_wave
set f64 $tb/dut/u_feed64
add_wave_divider "Markers"
add_wave -radix unsigned $tb/cycle $tb/frame_idx
add_wave $tb/frame_go $tb/m8_first $tb/m64_first
add_wave -radix unsigned $tb/m8_idx $tb/m64_idx
add_wave_divider "Frame in: byte path"
add_wave $tb/a8_tvalid $tb/a8_tready $tb/a8_tlast
add_wave -radix hex $tb/a8_tdata
add_wave_divider "Frame in: 64-bit path"
add_wave $tb/a64_tvalid $tb/a64_tready $tb/a64_tlast
add_wave -radix hex $tb/a64_tkeep $tb/a64_tdata
add_wave_divider "feed_front64"
add_wave -radix unsigned $f64/u_line_a/n $f64/u_line_a/pop $f64/u_line_a/dg_left
add_wave $f64/u_line_a/fend $f64/u_line_a/st $f64/u_line_a/hdr_valid $f64/u_line_a/grant
add_wave_divider "Tokens -> mold_rx64"
add_wave $f64/p_tvalid $f64/p_tready $f64/p_tlast $f64/u_rx/state
add_wave -radix hex $f64/p_tdata
add_wave_divider "ITCH out"
add_wave $tb/m8_tvalid $tb/m8_tlast
add_wave -radix hex $tb/m8_tdata
add_wave $tb/m64_tvalid $tb/m64_tlast
add_wave -radix hex $tb/m64_tkeep $tb/m64_tdata
restart
run all
