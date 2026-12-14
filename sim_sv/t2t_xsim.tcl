# Vivado XSim waves for tb_t2t_latency (source in the Tcl Console after launch_simulation)
set tb /tb_t2t_latency
add_wave_divider "Markers"
add_wave -radix unsigned $tb/scenario $tb/msg_idx $tb/cycle
add_wave $tb/trig_pulse $tb/ouch_first
add_wave -radix unsigned $tb/order_idx
add_wave_divider "ITCH in"
add_wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast
add_wave -radix hex $tb/s_axis_tdata
add_wave_divider "Decision (after risk)"
add_wave $tb/m_axis_tvalid $tb/risk_reject
add_wave -radix hex $tb/m_axis_tdata
add_wave -radix unsigned $tb/risk_reason
add_wave_divider "OUCH out"
add_wave $tb/m_axis_ouch_tvalid $tb/m_axis_ouch_tlast
add_wave -radix hex $tb/m_axis_ouch_tkeep $tb/m_axis_ouch_tdata
add_wave $tb/halt
restart
run all
