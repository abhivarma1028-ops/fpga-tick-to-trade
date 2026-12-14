# QuestaSim: the 64-bit feed path next to the byte path (tb_feed64_wave.sv).
# Regenerate the data if needed: python3 gen_feed64_wave.py
#   GUI:   cd sim_sv && vsim -do feed64_wave.do       batch: vsim -c -do feed64_wave.do
onerror {if {[batch_mode]} {quit -f -code 1}}
vlib work_feed64
vmap work work_feed64
vlog -sv +acc ../rtl/udp_rx.sv ../rtl/mold_hdr_capture.sv ../rtl/mold_ab_arbiter.sv ../rtl/mold_ab_grant.sv \
    ../rtl/mold_rx.sv ../rtl/mold_feed.sv ../rtl/feed_front64.sv ../rtl/mold_rx64.sv ../rtl/mold_feed64.sv \
    ../sim/feed64_diff_top.sv tb_feed64_wave.sv
vsim -voptargs=+acc work.tb_feed64_wave
if {![batch_mode]} {
    set tb /tb_feed64_wave
    set f64 $tb/dut/u_feed64
    add wave -divider "Markers"
    add wave -radix unsigned $tb/cycle $tb/frame_idx
    add wave $tb/frame_go $tb/m8_first $tb/m64_first
    add wave -radix unsigned $tb/m8_idx $tb/m64_idx
    add wave -divider "Frame in: byte path (1 B/cycle)"
    add wave $tb/a8_tvalid $tb/a8_tready $tb/a8_tlast
    add wave -radix hex $tb/a8_tdata
    add wave -divider "Frame in: 64-bit path (8 B/beat)"
    add wave $tb/a64_tvalid $tb/a64_tready $tb/a64_tlast
    add wave -radix hex $tb/a64_tkeep $tb/a64_tdata
    add wave -divider "feed_front64: funnel + header state"
    add wave -radix unsigned $f64/u_line_a/n
    add wave $f64/u_line_a/fend $f64/u_line_a/st
    add wave -radix unsigned $f64/u_line_a/pop $f64/u_line_a/dg_left
    add wave -divider "feed_front64: MoldUDP64 header"
    add wave $f64/u_line_a/hdr_valid $f64/u_line_a/grant
    add wave -radix hex $f64/u_line_a/hdr_seq
    add wave -radix unsigned $f64/u_line_a/hdr_cnt
    add wave -divider "Tokens (length, then data) -> mold_rx64"
    add wave $f64/p_tvalid $f64/p_tready $f64/p_tlast
    add wave -radix unsigned $f64/u_rx/state
    add wave -radix hex $f64/p_tdata
    add wave -divider "ITCH out: byte path"
    add wave $tb/m8_tvalid $tb/m8_tlast
    add wave -radix hex $tb/m8_tdata
    add wave -divider "ITCH out: 64-bit path (each message from lane 0)"
    add wave $tb/m64_tvalid $tb/m64_tlast
    add wave -radix hex $tb/m64_tkeep $tb/m64_tdata
}
run -all
if {[batch_mode]} { quit -f }
