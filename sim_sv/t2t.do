# QuestaSim: tick-to-trade latency scenarios (tb_t2t_latency.sv). Regenerate the
# data first if needed: python3 gen_t2t_scenarios.py
#   GUI:   cd sim_sv && vsim -do t2t.do       batch: vsim -c -do t2t.do
onerror {if {[batch_mode]} {quit -f -code 1}}
vlib work_t2t
vmap work work_t2t
vlog -sv +acc -f t2t_sources.f tb_t2t_latency.sv
vsim -voptargs=+acc work.tb_t2t_latency
if {![batch_mode]} {
    set tb /tb_t2t_latency
    add wave -divider "Markers"
    add wave -radix unsigned $tb/scenario $tb/msg_idx $tb/cycle
    add wave $tb/trig_pulse $tb/ouch_first
    add wave -radix unsigned $tb/order_idx
    add wave -divider "ITCH in (byte-wide)"
    add wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast
    add wave -radix hex $tb/s_axis_tdata
    add wave -divider "Decision (after risk)"
    add wave $tb/m_axis_tvalid
    add wave -radix hex $tb/m_axis_tdata
    add wave $tb/risk_reject
    add wave -radix unsigned $tb/risk_reason
    add wave -divider "OUCH out (8 bytes/beat)"
    add wave $tb/m_axis_ouch_tvalid $tb/m_axis_ouch_tlast
    add wave -radix hex $tb/m_axis_ouch_tkeep $tb/m_axis_ouch_tdata
    add wave $tb/halt
}
run -all
if {[batch_mode]} { quit -f }
