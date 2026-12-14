# kr260 board pins — shared by kr260_hft_top and kr260_firstlight_top (ip/build_kr260.tcl adds this)
# ===========================================================================
# SFP+ cage pins. Every PACKAGE_PIN below is checked against AMD's own KR260
# board files in the Vivado 2025.2 board store:
#   kr260_som/1.1/part0_pins.xml     (SOM240 connector pin -> FPGA ball)
#   kr260_carrier/1.1/board.xml      (carrier sfp_led / sfp_iic -> SOM240 pin)
# The GT / sideband routing from the SOM240 connector to the cage itself is
# from the carrier schematic (XTP743) as traced by the open GhlHub
# open_ethernet_switch project -- confirm against XTP743 before first power-up.
#
# UNVERIFIED (flagged): which MGTREFCLK of quad 224 the U90 156.25 MHz clock
# lands on (Y6/Y5 = REFCLK0 or REFCLK1). That choice is the pcs_10g IP's
# GT reference-clock setting, made in its Customize IP dialog (docs/38 step 3).
# If it is wrong, placement fails with the IBUFDS_GTE4 / GTHE4 refclk placer
# error -- switch REFCLK_SEL and rebuild; nothing else changes.

# ---- 10GBASE-R lane: GTHE4_CHANNEL_X0Y6, bank 224 ----------------------------
set_property PACKAGE_PIN Y5 [get_ports sfp_refclk_n]
set_property PACKAGE_PIN Y6 [get_ports sfp_refclk_p]
set_property LOC GTHE4_CHANNEL_X0Y6 [get_cells {u_phy/u_pcs/inst/i_pcs_10g_gt/inst/gen_gtwizard_gthe4_top.pcs_10g_gt_gtwizard_gthe4_inst/gen_gtwizard_gthe4.gen_channel_container[1].gen_enabled_channel.gthe4_channel_wrapper_inst/channel_inst/gthe4_channel_gen.gen_gthe4_channel_inst[0].GTHE4_CHANNEL_PRIM_INST}]
set_property PACKAGE_PIN T2 [get_ports sfp_rxp]
set_property PACKAGE_PIN T1 [get_ports sfp_rxn]
set_property PACKAGE_PIN R4 [get_ports sfp_txp]
set_property PACKAGE_PIN R3 [get_ports sfp_txn]
create_clock -period 6.400 -name sfp_refclk [get_ports sfp_refclk_p]

# ---- SFP sideband (3.3 V HD bank) -------------------------------------------
set_property PACKAGE_PIN J12 [get_ports sfp_los]
set_property PACKAGE_PIN A10 [get_ports sfp_tx_fault]
set_property PACKAGE_PIN W10 [get_ports sfp_mod_abs]
set_property PACKAGE_PIN Y10 [get_ports sfp_tx_disable]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_los]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_tx_fault]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_mod_abs]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_tx_disable]

# ---- SFP LEDs (1.8 V HP bank, carrier gate drivers: high = on) --------------
set_property PACKAGE_PIN G8 [get_ports {sfp_led[0]}]
set_property PACKAGE_PIN F7 [get_ports {sfp_led[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_led[*]}]

# ---- SFP module I2C (axi_iic in the PS block design) ------------------------
set_property PACKAGE_PIN AC11 [get_ports sfp_iic_sda_io]
set_property PACKAGE_PIN AB11 [get_ports sfp_iic_scl_io]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_iic_sda_io]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_iic_scl_io]

# ---- slow / asynchronous board I/O ------------------------------------------
# sideband inputs are synchronised by sync_2ff (status word) or used by the PCS
# as asynchronous levels; LEDs and TX_DISABLE are static levels.
set_false_path -from [get_ports {sfp_los sfp_tx_fault sfp_mod_abs}]
set_false_path -to [get_ports {sfp_tx_disable {sfp_led[*]}}]
set_false_path -to [get_ports {sfp_iic_sda_io sfp_iic_scl_io}]
set_false_path -from [get_ports {sfp_iic_sda_io sfp_iic_scl_io}]


