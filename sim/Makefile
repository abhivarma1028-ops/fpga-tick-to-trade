# cocotb Makefile
# Usage:
#   make                                                        # itch_parser (default)
#   make TOPLEVEL=order_book_top    MODULE=tb_order_book
#   make TOPLEVEL=order_book_m2     MODULE=tb_order_book_m2
#   make TOPLEVEL=latency_counter   MODULE=tb_latency_counter
#   make TOPLEVEL=tick_to_trade_top MODULE=tb_tick_to_trade
#   make SIM=verilator                                          # quick smoke test

SIM            ?= questa
TOPLEVEL_LANG  ?= verilog
TOPLEVEL       ?= itch_parser
MODULE         ?= tb_itch_parser

# --- Pure-Python golden checks (no simulator needed) ----------------------
# strat-equiv : assert host/strategy_sw.py == golden/strategy_imbalance.py
#               (live software path vs the RTL-validated reference).
# py-golden   : print the phase-2 golden decision trace.
.PHONY: strat-equiv py-golden regression regression-all
strat-equiv:
	python tb_strategy_sw_equiv.py
	python tb_strategy_equiv_all.py
py-golden:
	python phase2_golden.py
# whole-project pure-Python regression (equivalence + HFT logic + maker + smokes)
regression:
	cd .. && ./run_all_tests.sh
# ONE command for everything: pure-Python checks, the whole-project regression,
# every per-strategy Verilator equivalence suite, engine-test, cdc-regression,
# mc-test, the IP lint, and (if packaged locally) the packaged-IP metadata
# check -- with a single PASS/FAIL/SKIP summary table at the end. See
# ../run_full_regression.sh for the step list and ordering rationale.
regression-all:
	cd .. && ./run_full_regression.sh

# --- maker equivalence: RTL strategy_market_maker == golden/mm_rtl.py --------
.PHONY: maker-equiv
maker-equiv:
	$(MAKE) sim SIM=verilator TOPLEVEL=strategy_market_maker MODULE=tb_maker_equiv \
	  SIM_BUILD=sim_build_mmeq \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
	# whole-cent join/lean/pull maker (MM_JOIN=1; reports/pnl_insights_2026-09-27.md)
	MM_JOIN=1 $(MAKE) sim SIM=verilator TOPLEVEL=strategy_market_maker MODULE=tb_maker_equiv \
	  SIM_BUILD=sim_build_mmeq_join \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL -GMM_JOIN=1\\'b1"

# --- fade-maker quote gates: RTL maker_gates == golden/maker_gates.py ------
# random vectors around the session / open-close edges + a real NASDAQ slice
# (GATES_CACHE), then a 16-entry ring that must drop runs and refuse safely,
# then the 100 ms / no-spread / no-window variant
GATES_WAIVE = -Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL
.PHONY: gates-test
gates-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=maker_gates MODULE=tb_maker_gates \
	  SIM_BUILD=sim_build_gates EXTRA_ARGS="$(GATES_WAIVE)"
	GATES_RING_AW=4 $(MAKE) sim SIM=verilator TOPLEVEL=maker_gates MODULE=tb_maker_gates \
	  SIM_BUILD=sim_build_gates_r4 EXTRA_ARGS="$(GATES_WAIVE) -GRING_AW=4"
	GATES_FADE_NS=100000000 GATES_MIN_SPREAD=0 GATES_OC_NS=0 $(MAKE) sim SIM=verilator TOPLEVEL=maker_gates \
	  MODULE=tb_maker_gates SIM_BUILD=sim_build_gates_v2 \
	  EXTRA_ARGS="$(GATES_WAIVE) -GFADE_NS=100000000 -GMIN_SPREAD=0 -GOC_NS=0"

# --- KR260 first light: 10G link self-test traffic in a looped XGMII ------
.PHONY: firstlight-test
firstlight-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=tb_firstlight_loop MODULE=tb_firstlight \
	  SIM_BUILD=sim_build_firstlight \
	  EXTRA_ARGS="$(GATES_WAIVE) $(RTL_DIR)/board/firstlight_traffic.sv $(PWD)/tb_firstlight_loop.sv"

# --- Avellaneda-Stoikov maker equivalence: RTL == golden/avellaneda_rtl.py --
.PHONY: as-equiv
as-equiv:
	$(MAKE) sim SIM=verilator TOPLEVEL=strategy_avellaneda MODULE=tb_strategy_avellaneda \
	  SIM_BUILD=sim_build_aseq \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"

# --- depth-aware maker equivalence: RTL strategy_depth_maker == golden/depth_maker_rtl.py --
.PHONY: depth-equiv
depth-equiv:
	$(MAKE) sim SIM=verilator TOPLEVEL=strategy_depth_maker MODULE=tb_strategy_depth_maker \
	  SIM_BUILD=sim_build_dmeq \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"

# --- strategy engine (taker + market maker in one brain) -------------------
# Proves the quote serialiser: a two-sided maker quote must leave as bid then
# ask, a declined side must be skipped rather than sent zero-priced, and the
# taker modes must keep their single-order shape.
.PHONY: engine-test
engine-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=strategy_engine MODULE=tb_strategy_engine \
	  SIM_BUILD=sim_build_engine \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"

# --- multi-symbol strategy engine ------------------------------------------
# Proves multi_symbol_top's strategy_engine wiring: each symbol's decisions
# come back correctly tagged for both taker and maker modes, a maker's
# serialised bid+ask pair both carry the right symbol even when two symbols'
# quotes interleave inside the pipelined divider, and switching strat_sel
# changes behaviour for whichever symbol is active (one shared brain).
.PHONY: multi-engine-test
multi-engine-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_engine \
	  SIM_BUILD=sim_build_multi_engine \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"

# --- symbol KVS (build-order step 1) ---------------------------------------
# symbol_kvs.sv: stock_locate -> book slot associative lookup (replaces the
# stock_locate low-bits truncation that merged real symbols into one book).
# Unit test vs a Python model, the AXI-Lite CSR block, then multi_symbol_book
# routing/isolation/drops.
.PHONY: kvs-test
kvs-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=symbol_kvs MODULE=tb_symbol_kvs \
	  SIM_BUILD=sim_build_kvs \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
	$(MAKE) sim SIM=verilator TOPLEVEL=symbol_kvs_csr MODULE=tb_symbol_kvs_csr \
	  SIM_BUILD=sim_build_kvs_csr \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
	$(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_book MODULE=tb_multi_symbol_book \
	  SIM_BUILD=sim_build_msb \
	  EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
	              -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
	@echo "==== symbol KVS PASSED ===="

# --- OUCH order-entry encoder (build-order step 2) --------------------------
# ouch_encoder.sv: decision -> SoupBinTCP 'U' + OUCH 4.2 Enter Order bytes,
# byte-exact vs host/ouch.py. Run at 64-bit (DATA_BYTES=8) and byte (=1) width.
OUCH_WAIVE = -Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
             -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL
.PHONY: ouch-test
ouch-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=ouch_encoder MODULE=tb_ouch_encoder \
	  SIM_BUILD=sim_build_ouch8 EXTRA_ARGS="$(OUCH_WAIVE) -GDATA_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=ouch_encoder MODULE=tb_ouch_encoder \
	  SIM_BUILD=sim_build_ouch1 EXTRA_ARGS="$(OUCH_WAIVE) -GDATA_BYTES=1"
	@echo "==== OUCH encoder PASSED ===="

# --- MoldUDP64 feed handler (build-order step 3) ----------------------------
# mold_feed.sv = mold_ab_arbiter (sequence-aware A/B) + mold_rx (sync, dedup,
# gap -> feed_halt), vs host/moldudp64.py's MoldReceiver; then the whole
# multi_symbol_top built with FEED_MOLD=1 (real AAPL over lossy A/B lines).
.PHONY: mold-test
mold-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=mold_feed MODULE=tb_mold_feed \
	  SIM_BUILD=sim_build_mold EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_mold \
	  SIM_BUILD=sim_build_msmold EXTRA_ARGS="$(OUCH_WAIVE) -GFEED_MOLD=1"
	@echo "==== MoldUDP64 feed handler PASSED ===="

# MoldUDP64 gap recovery: mold_rx recover_en + mold_rereq_tx vs a Python
# re-request server (sim/mold_recover_top.sv wrapper), 2026-09-28
.PHONY: mold-recovery-test
mold-recovery-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=mold_recover_top MODULE=tb_mold_recovery \
	  SIM_BUILD=sim_build_moldrec EXTRA_ARGS="$(OUCH_WAIVE)" \
	  VERILOG_SOURCES="$(RTL_DIR)/mold_hdr_capture.sv $(RTL_DIR)/mold_ab_arbiter.sv $(RTL_DIR)/mold_ab_grant.sv $(RTL_DIR)/mold_rx.sv $(RTL_DIR)/mold_feed.sv $(RTL_DIR)/mold_rereq_tx.sv $(CURDIR)/mold_recover_top.sv"
	@echo "==== MoldUDP64 gap recovery PASSED ===="

# --- TCP order session (build-order step 4) --------------------------------
# tcp_frame_tx/rx.sv: Ethernet/IPv4/TCP framing with hardware checksums,
# byte-exact vs host/tcpip.py and cross-checked with scapy; tcp_engine.sv:
# the TCP client against a Python TCP peer over a lossy/reordering channel.
.PHONY: tcp-test
tcp-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=tcp_frame_tx MODULE=tb_tcp_frame_tx \
	  SIM_BUILD=sim_build_tcptx EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tcp_frame_tx64 MODULE=tb_tcp_frame_tx \
	  SIM_BUILD=sim_build_tcptx64 EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tcp_frame_rx MODULE=tb_tcp_frame_rx \
	  SIM_BUILD=sim_build_tcprx EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tcp_engine MODULE=tb_tcp_engine \
	  SIM_BUILD=sim_build_tcpeng EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tcp_engine MODULE=tb_tcp_engine \
	  SIM_BUILD=sim_build_tcpeng8 EXTRA_ARGS="$(OUCH_WAIVE) -GTXB=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=soup_client MODULE=tb_soup_client \
	  SIM_BUILD=sim_build_soup EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=order_session MODULE=tb_order_session \
	  SIM_BUILD=sim_build_osess EXTRA_ARGS="$(OUCH_WAIVE)"
	@echo "==== TCP order session PASSED ===="

# Step 4d: the whole chain in multi_symbol_top (ORDER_TCP=1): ITCH -> strategy
# -> OUCH -> SoupBinTCP -> TCP -> Ethernet -> Python exchange, configured via CSR.
.PHONY: tcp-top-test
tcp-top-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_tcp \
	  SIM_BUILD=sim_build_mstcp \
	  EXTRA_ARGS="$(OUCH_WAIVE) -GORDER_TCP=1 -GOUCH_DATA_BYTES=1"
	@echo "==== full chain over TCP PASSED ===="

# --- 10G MAC over XGMII (build-order step 5) --------------------------------
# xgmii_mac_tx.sv vs cocotbext-eth's XgmiiSink; xgmii_mac_rx.sv vs its XgmiiSource
# (lane-0/lane-4 starts, DIC, FCS errors, runts).
.PHONY: mac-test
mac-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=xgmii_mac_tx MODULE=tb_xgmii_mac_tx \
	  SIM_BUILD=sim_build_mactx EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=xgmii_mac_rx MODULE=tb_xgmii_mac_rx \
	  SIM_BUILD=sim_build_macrx EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tcp_over_10g MODULE=tb_tcp_over_10g \
	  SIM_BUILD=sim_build_tcp10g EXTRA_ARGS="$(OUCH_WAIVE)"
	@echo "==== 10G MAC PASSED ===="

# 10G system end to end: 3 clock domains, XGMII feeds A/B + order port, host AXI-Lite
.PHONY: system-test
system-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_top MODULE=tb_hft_system \
	  SIM_BUILD=sim_build_system EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE"

# KR260 shared 10G port: per-path RX class filter, feed build then order build
.PHONY: filter-test
filter-test:
	FILTER_MODE=feed $(MAKE) sim SIM=verilator TOPLEVEL=eth_rx_filter MODULE=tb_eth_rx_filter \
	  SIM_BUILD=sim_build_filter_feed EXTRA_ARGS="$(OUCH_WAIVE) -GACCEPT_UDP=1\\'b1"
	FILTER_MODE=order $(MAKE) sim SIM=verilator TOPLEVEL=eth_rx_filter MODULE=tb_eth_rx_filter \
	  SIM_BUILD=sim_build_filter_order EXTRA_ARGS="$(OUCH_WAIVE) -GACCEPT_TCP=1\\'b1 -GACCEPT_ARP=1\\'b1"

# KR260: the whole system on ONE 10G port (feed + order session share the SFP+),
# then the negative control without the RX class filter
# exchange trading state ('H' / 'Y' / 'S'), the unit behind risk_check's market gates
# docs/34 stage 2: the 64-bit feed path against the byte-wide one, side by side
FEED64_SRC = $(RTL_DIR)/udp_rx.sv $(RTL_DIR)/mold_hdr_capture.sv $(RTL_DIR)/mold_ab_arbiter.sv \
             $(RTL_DIR)/mold_ab_grant.sv $(RTL_DIR)/mold_rx.sv $(RTL_DIR)/mold_feed.sv \
             $(RTL_DIR)/feed_front64.sv $(RTL_DIR)/mold_rx64.sv $(RTL_DIR)/mold_feed64.sv \
             $(CURDIR)/feed64_diff_top.sv
.PHONY: feed64-diff-test
feed64-diff-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=feed64_diff_top MODULE=tb_feed64_diff SIM_BUILD=sim_build_feed64 \
	  VERILOG_SOURCES="$(FEED64_SRC)" EXTRA_ARGS="-Wno-fatal"

# docs/34 stages 2 + 3 in the whole system (the last two runs = the KR260's exact settings): real AAPL over XGMII -> exact OUCH at the
# exchange with the 64-bit feed path (2 lines; 1 shared port), and the latency
# breakdown at the KR260 widths (feed 8, order 8)
.PHONY: feed64-system-test
feed64-system-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_top MODULE=tb_hft_system \
	  SIM_BUILD=sim_build_system_f8 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GFEED_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_hft_system_1port \
	  SIM_BUILD=sim_build_system1p_f8 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GFEED_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_kr260_latency \
	  SIM_BUILD=sim_build_kr260lat_f8 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GFEED_BYTES=8 -GORDER_TX_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_hft_system_1port \
	  SIM_BUILD=sim_build_system1p_kr EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GFEED_BYTES=8 -GORDER_TX_BYTES=8 -GTX_CUT_THROUGH=1 -GTX_CT_WORDS=2 -GRX_FAST_DRAIN=1"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_kr260_latency \
	  SIM_BUILD=sim_build_kr260lat_kr EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GFEED_BYTES=8 -GORDER_TX_BYTES=8 -GTX_CUT_THROUGH=1 -GTX_CT_WORDS=2 -GRX_FAST_DRAIN=1"

# the packet CDC FIFO on its own: store-and-forward, FAST_DRAIN, CUT_THROUGH, RX drop
PF_SRC = $(RTL_DIR)/cdc/packet_async_fifo.sv $(RTL_DIR)/cdc/axis_packet_fifo.sv
.PHONY: packet-fifo-test
packet-fifo-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=axis_packet_fifo MODULE=tb_packet_fifo SIM_BUILD=sim_build_pf_sf \
	  VERILOG_SOURCES="$(PF_SRC)" EXTRA_ARGS="-Wno-fatal -GDEPTH=64"
	$(MAKE) sim SIM=verilator TOPLEVEL=axis_packet_fifo MODULE=tb_packet_fifo SIM_BUILD=sim_build_pf_fd \
	  VERILOG_SOURCES="$(PF_SRC)" EXTRA_ARGS="-Wno-fatal -GDEPTH=64 -GFAST_DRAIN=1"
	PF_CT=1 $(MAKE) sim SIM=verilator TOPLEVEL=axis_packet_fifo MODULE=tb_packet_fifo SIM_BUILD=sim_build_pf_ct \
	  VERILOG_SOURCES="$(PF_SRC)" EXTRA_ARGS="-Wno-fatal -GDEPTH=64 -GCUT_THROUGH=1 -GCT_WORDS=2"
	PF_DROP=1 $(MAKE) sim SIM=verilator TOPLEVEL=axis_packet_fifo MODULE=tb_packet_fifo SIM_BUILD=sim_build_pf_rx \
	  VERILOG_SOURCES="$(PF_SRC)" EXTRA_ARGS="-Wno-fatal -GDEPTH=64 -GDROP_ON_FULL=1 -GFAST_DRAIN=1"
	PF_DROP=1 $(MAKE) sim SIM=verilator TOPLEVEL=axis_packet_fifo MODULE=tb_packet_fifo SIM_BUILD=sim_build_pf_rx0 \
	  VERILOG_SOURCES="$(PF_SRC)" EXTRA_ARGS="-Wno-fatal -GDEPTH=64 -GDROP_ON_FULL=1"
	PF_RXC=1 PF_MAXW=24 $(MAKE) sim SIM=verilator TOPLEVEL=axis_packet_fifo MODULE=tb_packet_fifo SIM_BUILD=sim_build_pf_rxc \
	  VERILOG_SOURCES="$(PF_SRC)" EXTRA_ARGS="-Wno-fatal -GDEPTH=64 -GDROP_ON_FULL=1 -GRX_CUT=1 -GMAX_FRAME_WORDS=24"

# tick-to-trade UNDER LOAD at the KR260's exact settings: idle reference,
# 8 messages per datagram paced, and a line-rate microburst
KR_ARGS = -GFEED_BYTES=8 -GORDER_TX_BYTES=8 -GTX_CUT_THROUGH=1 -GTX_CT_WORDS=2 -GRX_FAST_DRAIN=1
.PHONY: kr260-load-test
LOAD_RUN = $(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_kr260_load \
	  SIM_BUILD=sim_build_kr260load EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(KR_ARGS)"
kr260-load-test:
	CORE_NS=5 LOAD_MSGS=600 LOAD_MIX=19 LOAD_MAXP=1 LOAD_GAP=150 $(LOAD_RUN)
	CORE_NS=5 LOAD_MSGS=600 LOAD_MIX=19 LOAD_MAXP=8 LOAD_GAP=0 $(LOAD_RUN)
	CORE_NS=5 LOAD_MSGS=600 LOAD_MIX=19 LOAD_MAXP=8 LOAD_GAP=0 LOAD_BURST=40 LOAD_PAUSE=600 $(LOAD_RUN)
	CORE_NS=5 LOAD_MSGS=1500 LOAD_MIX=0 LOAD_MAXP=8 LOAD_GAP=0 LOAD_OVERLOAD=1 $(LOAD_RUN)

# resting quotes in the OUCH encoder: Enter / Replace / Cancel vs a Python model
.PHONY: quote-test
quote-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=ouch_encoder MODULE=tb_quote_encoder SIM_BUILD=sim_build_quote \
	  VERILOG_SOURCES="$(RTL_DIR)/ouch_encoder.sv" EXTRA_ARGS="-Wno-fatal -GNSLOTS=2 -GDATA_BYTES=8"

# resting quotes end to end: KR260 system, maker strategy, strict exchange model
.PHONY: quote-system-test
QS_RUN = $(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_quote_system \
	  SIM_BUILD=sim_build_quotesys EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(KR_ARGS)"
quote-system-test:
	QS_STRAT=2 QS_FILL=0 $(QS_RUN)
	QS_STRAT=2 QS_FILL=0.05 $(QS_RUN)
	QS_STRAT=4 QS_FILL=0.25 $(QS_RUN)
	QS_STRAT=5 QS_FILL=0.05 $(QS_RUN)
	QS_STRAT=2 QS_FILL=0.25 QS_LOSS=500 $(QS_RUN)

# H-030: thin book + volatility gaps + position at its limit, all at once
.PHONY: stress-combined-test
stress-combined-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_stress_combined \
	  SIM_BUILD=sim_build_quotesys EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(KR_ARGS)"

# four symbols live through the KR260 system (NSYMBOLS = 4, real data per symbol)
.PHONY: multi-symbol-system-test
multi-symbol-system-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_multi_symbol_system \
	  SIM_BUILD=sim_build_ms4 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(KR_ARGS) -GNSYMBOLS=4"

# the volatility breaker: original behaviour, and the spread gate of multi-symbol builds
.PHONY: vol-test
vol-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=volatility_breaker MODULE=tb_volatility_breaker_unit SIM_BUILD=sim_build_vol0 \
	  VERILOG_SOURCES="$(RTL_DIR)/volatility_breaker.sv" EXTRA_ARGS="$(OUCH_WAIVE)"
	$(MAKE) sim SIM=verilator TOPLEVEL=volatility_breaker MODULE=tb_volatility_spread SIM_BUILD=sim_build_vol5k \
	  VERILOG_SOURCES="$(RTL_DIR)/volatility_breaker.sv" EXTRA_ARGS="$(OUCH_WAIVE) -GMAX_SPREAD_TICKS=5000"

# the hardware daily loss limit (mark-to-market P&L)
.PHONY: pnl-test
pnl-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=pnl_guard MODULE=tb_pnl_guard SIM_BUILD=sim_build_pnl \
	  VERILOG_SOURCES="$(RTL_DIR)/pnl_guard.sv" EXTRA_ARGS="$(OUCH_WAIVE) -GNSYMBOLS=4"

.PHONY: market-state-test
market-state-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=market_state MODULE=tb_market_state SIM_BUILD=sim_build_mkt \
	  VERILOG_SOURCES="$(abspath ../rtl/market_state.sv)" EXTRA_ARGS="-GNSYMBOLS=4"

.PHONY: harness-test
harness-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=tb_xgmii_harness_loop MODULE=$(or $(HX_MODULE),tb_xgmii_harness) \
	  VERILOG_SOURCES="$(abspath ../rtl/board/xgmii_harness.sv) $(abspath ../rtl/cdc/packet_async_fifo.sv) $(abspath ../rtl/cdc/async_fifo.sv) $(abspath ../rtl/cdc/sync_2ff.sv) $(abspath ../rtl/cdc/handshake_mcp.sv) $(abspath ../rtl/xgmii_mac_tx.sv) $(abspath ../rtl/xgmii_mac_rx.sv) $(abspath tb_xgmii_harness_loop.sv)" \
	  SIM_BUILD=sim_build_harness EXTRA_ARGS="-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDSIGNAL"

.PHONY: harness-system-test
harness-system-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=tb_harness_system MODULE=tb_harness_system \
	  SIM_BUILD=sim_build_hxsys_kr EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GORDER_TX_BYTES=8 -GFEED_BYTES=8 -GTX_CUT_THROUGH=1 -GRX_FAST_DRAIN=1 $(RTL_DIR)/board/xgmii_harness.sv $(PWD)/tb_harness_system.sv"

# the same with RX cut-through + order templates, as kr260_hft_top builds it (2026-10-09)
# MoldUDP64 gap recovery in the whole one-port system (re-requests on the order
# path, replies through the feed RX FIFO): KR settings, then + RX cut-through + templates
.PHONY: system-recovery-test
system-recovery-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_system_recovery \
	  SIM_BUILD=sim_build_sysrec_kr EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(KR_ARGS)"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_system_recovery \
	  SIM_BUILD=sim_build_sysrec_krfull EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(KR_ARGS) -GRX_CUT_THROUGH=1 -GTX_TEMPLATE=1"

.PHONY: harness-system-kr-test
harness-system-kr-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=tb_harness_system MODULE=tb_harness_system \
	  SIM_BUILD=sim_build_hxsys_krfull EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GORDER_TX_BYTES=8 -GFEED_BYTES=8 -GTX_CUT_THROUGH=1 -GRX_FAST_DRAIN=1 -GRX_CUT_THROUGH=1 -GTX_TEMPLATE=1 $(RTL_DIR)/board/xgmii_harness.sv $(PWD)/tb_harness_system.sv"

.PHONY: system-1port-test
system-1port-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_hft_system_1port \
	  SIM_BUILD=sim_build_system1p EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE"
	SP_NOFILTER=1 $(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_hft_system_1port \
	  SIM_BUILD=sim_build_system1p_nofilt EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GRX_FILTER=1\\'b0"

# KR260 one-port path: MEASURED tick-to-trade + per-stage breakdown (docs/35)
.PHONY: rx-cut-test
# RX cut-through safety (registry H-037): a decision made on a feed frame whose
# FCS has not arrived waits for it; a bad frame never produces an order and halts
RXC_ARGS = $(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GFEED_BYTES=8 -GORDER_TX_BYTES=8 -GTX_CUT_THROUGH=1 -GTX_CT_WORDS=2 -GRX_FAST_DRAIN=1 -GRX_CUT_THROUGH=1
rx-cut-test:
	RXC_FCS=good $(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_rx_cut SIM_BUILD=sim_build_rxcut EXTRA_ARGS="$(RXC_ARGS)"
	RXC_FCS=bad $(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_rx_cut SIM_BUILD=sim_build_rxcut EXTRA_ARGS="$(RXC_ARGS)"

.PHONY: kr260-latency-test
# Datapath widening stage 1 (docs/34): the ORDER TRANSMIT path at 8 bytes per
# beat (ORDER_TX_BYTES=8: ouch_encoder -> soup_client -> tcp_engine ->
# tcp_frame_tx64 -> arp_responder -> order TX packet FIFO, no 8->64 pack).
# The same benches as the byte-wide build: exact golden OUCH orders at the
# exchange, lossy links, and the wire-to-wire latency re-measured.
widen-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_tcp \
	  SIM_BUILD=sim_build_mstcp8 \
	  EXTRA_ARGS="$(OUCH_WAIVE) -GORDER_TCP=1 -GOUCH_DATA_BYTES=8 -GORDER_TX_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_top MODULE=tb_hft_system \
	  SIM_BUILD=sim_build_system8 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GORDER_TX_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_hft_system_1port \
	  SIM_BUILD=sim_build_system1p8 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GORDER_TX_BYTES=8"
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_kr260_latency \
	  SIM_BUILD=sim_build_kr260lat8 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GORDER_TX_BYTES=8"
	@echo "==== order TX path at 8 bytes/beat PASSED ===="

kr260-latency-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_kr260_latency \
	  SIM_BUILD=sim_build_kr260lat EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE"

# fills -> position over the full chain (ORDER_TCP=1): real AAPL orders, OUCH
# replies from the exchange, exposure / filled position read via the snapshot
# bank; then the negative control with FILL_TRACK=0
.PHONY: fills-test
fills-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_fills \
	  SIM_BUILD=sim_build_fills EXTRA_ARGS="$(OUCH_WAIVE) -GORDER_TCP=1 -GOUCH_DATA_BYTES=1 -GFILL_TRACK=1"
	FILLS_NEG=1 $(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_fills \
	  SIM_BUILD=sim_build_fills_neg EXTRA_ARGS="$(OUCH_WAIVE) -GORDER_TCP=1 -GOUCH_DATA_BYTES=1 -GFILL_TRACK=0"
	@echo "==== fills -> position PASSED ===="

# fills -> position: order_tracker parses OUCH replies vs a Python model
.PHONY: tracker-test
tracker-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=order_tracker MODULE=tb_order_tracker \
	  SIM_BUILD=sim_build_tracker EXTRA_ARGS="$(OUCH_WAIVE)"

# KR260 one-port system in the K26 BUILD configuration: 196,608-order narrow
# store (V3_K26_ARGS) + whole-cent join maker (MM_JOIN=1), as kr260_hft_top sets
.PHONY: system-1port-k26-test
system-1port-k26-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=hft_system_1port MODULE=tb_hft_system_1port \
	  SIM_BUILD=sim_build_system1p_k26 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE $(V3_K26_ARGS) -GMM_JOIN=1\\'b1 -GORDER_TX_BYTES=8"

# 10G order port: ARP responder, vs scapy
.PHONY: arp-test
arp-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=arp_responder MODULE=tb_arp_responder \
	  SIM_BUILD=sim_build_arp EXTRA_ARGS="$(OUCH_WAIVE)"

# 10G system: Ethernet/IPv4/UDP receive for the MoldUDP64 feed lines
.PHONY: udp-test
udp-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=udp_rx MODULE=tb_udp_rx \
	  SIM_BUILD=sim_build_udprx EXTRA_ARGS="$(OUCH_WAIVE)"

# order-book redesign B2: order store (docs/30), default 32k build + small stress build
.PHONY: store-test
store-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=order_store MODULE=tb_order_store \
	  SIM_BUILD=sim_build_ostore EXTRA_ARGS="$(OUCH_WAIVE)"
	OS_SMALL=1 $(MAKE) sim SIM=verilator TOPLEVEL=order_store MODULE=tb_order_store \
	  SIM_BUILD=sim_build_ostore_small EXTRA_ARGS="$(OUCH_WAIVE) -GBUCKETS=32 -GWAYS=4 -GSTASH=4"
	OS_NARROW=1 $(MAKE) sim SIM=verilator TOPLEVEL=order_store MODULE=tb_order_store \
	  SIM_BUILD=sim_build_ostore_narrow EXTRA_ARGS="$(OUCH_WAIVE) -GBUCKETS=32 -GWAYS=5 -GSTASH=4 -GKEY_STORE_W=32 -GSHARES_W=20 -GSTORE_PRICE=0"

# order-book redesign B3: price ladder, ask side then bid side
.PHONY: ladder-test
ladder-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=price_ladder MODULE=tb_price_ladder \
	  SIM_BUILD=sim_build_ladder_ask EXTRA_ARGS="$(OUCH_WAIVE)"
	LADDER_BID=1 $(MAKE) sim SIM=verilator TOPLEVEL=price_ladder MODULE=tb_price_ladder \
	  SIM_BUILD=sim_build_ladder_bid EXTRA_ARGS="$(OUCH_WAIVE) -GIS_BID=1\'b1"

# order-book redesign B4: order_book_v3 vs the TRUE book on every real day + fuzz + overflow
# The K26 (KR260) order store, docs/33: 2 x 8192 x 12 = 196,608 orders, 72-bit entries
V3_K26_ARGS = -GORDER_BUCKETS=8192 -GORDER_WAYS=12 -GORDER_KEY_W=32 -GORDER_SHARES_W=20 -GORDER_STORE_PRICE=0
.PHONY: v3-test
v3-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=order_book_v3 MODULE=tb_order_book_v3 \
	  SIM_BUILD=sim_build_v3 EXTRA_ARGS="$(OUCH_WAIVE)"
	V3_SMALL=1 $(MAKE) sim SIM=verilator TOPLEVEL=order_book_v3 MODULE=tb_order_book_v3 \
	  SIM_BUILD=sim_build_v3_small EXTRA_ARGS="$(OUCH_WAIVE) -GORDER_BUCKETS=4 -GORDER_WAYS=2 -GORDER_STASH=2"
	V3_NSYM=4 $(MAKE) sim SIM=verilator TOPLEVEL=order_book_v3 MODULE=tb_order_book_v3 \
	  SIM_BUILD=sim_build_v3_4sym EXTRA_ARGS="$(OUCH_WAIVE) -GNSYMBOLS=4"
	$(MAKE) sim SIM=verilator TOPLEVEL=order_book_v3 MODULE=tb_order_book_v3 \
	  SIM_BUILD=sim_build_v3_fast EXTRA_ARGS="$(OUCH_WAIVE) -GFAST_DIV=1\\'b1"
	V3_K26=1 $(MAKE) sim SIM=verilator TOPLEVEL=order_book_v3 MODULE=tb_order_book_v3 \
	  SIM_BUILD=sim_build_v3_k26 EXTRA_ARGS="$(OUCH_WAIVE) $(V3_K26_ARGS)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_tick_to_trade \
	  SIM_BUILD=sim_build_t2t_v3 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GBOOK_V3=1\\'b1"
	MST_BOOK_V3=1 $(MAKE) sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_top \
	  SIM_BUILD=sim_build_mst_v3 EXTRA_ARGS="$(OUCH_WAIVE) -Wno-CASEINCOMPLETE -GBOOK_V3=1\\'b1"

# --- Benches that were not in any regression (found stale 2026-09-26) ------
# OFI-maker equivalence (latency search was stuck at the pre-DIV_W=40 value),
# and four byte-per-beat benches that need BYTES_PER_BEAT=1 builds.
LEGACY_W = $(OUCH_WAIVE) -Wno-CASEINCOMPLETE
.PHONY: legacy-test
legacy-test:
	$(MAKE) sim SIM=verilator TOPLEVEL=strategy_ofi_maker MODULE=tb_strategy_ofi_maker \
	  SIM_BUILD=sim_build_ofimk EXTRA_ARGS="$(LEGACY_W)"
	$(MAKE) sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_phase3_pipeline \
	  SIM_BUILD=sim_build_lg1 EXTRA_ARGS="$(LEGACY_W) -GBYTES_PER_BEAT=1"
	$(MAKE) sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_shadow_quotes \
	  SIM_BUILD=sim_build_lg1 EXTRA_ARGS="$(LEGACY_W) -GBYTES_PER_BEAT=1"
	$(MAKE) sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_replay_regression \
	  SIM_BUILD=sim_build_lg1 EXTRA_ARGS="$(LEGACY_W) -GBYTES_PER_BEAT=1"
	$(MAKE) sim SIM=verilator TOPLEVEL=cl_tick_to_trade_core MODULE=tb_cl_csr \
	  SIM_BUILD=sim_build_lgcl EXTRA_ARGS="$(LEGACY_W) -GBYTES_PER_BEAT=1"
	@echo "==== legacy benches PASSED ===="

# --- CDC IP-library regression (multi-clock RTL, Verilator) ----------------
# Each block is a standalone toplevel compiled from just the cdc/ sources
# (CDC=1 overrides VERILOG_SOURCES below). Runs both clock directions where
# the TB defines them. Green here = data integrity across unrelated clocks.
.PHONY: cdc-regression
CDC_BLOCKS := sync_2ff:tb_sync_2ff reset_sync:tb_reset_sync pulse_sync:tb_pulse_sync \
              async_fifo:tb_async_fifo axis_async_fifo:tb_axis_async_fifo \
              handshake_mcp:tb_handshake_mcp
cdc-regression:
	@for b in $(CDC_BLOCKS); do \
	  top=$${b%%:*}; mod=$${b##*:}; \
	  echo "==== CDC $$top / $$mod ===="; \
	  $(MAKE) -s sim CDC=1 SIM=verilator TOPLEVEL=$$top MODULE=$$mod \
	    SIM_BUILD=sim_build_cdc/$$top || exit 1; \
	done
	@echo "==== CDC regression PASSED ===="

# --- Phase 2: the 3-clock-domain top ---------------------------------------
# Same ITCH stimulus as tb_tick_to_trade, but bytes go in on clk_line, the core
# runs on clk_core and decisions/CSR come out on clk_host -- so a pass proves
# the CDC blocks work in situ, not just in their own unit tests.
.PHONY: mc-test
mc-test:
	@echo "==== tick_to_trade_mc_top (line 156.25 / core 250 / host 125 MHz) ===="
	@$(MAKE) -s sim SIM=verilator TOPLEVEL=tick_to_trade_mc_top \
	   MODULE=tb_tick_to_trade_mc SIM_BUILD=sim_build_mc \
	   EXTRA_ARGS="--trace --trace-fst -Wno-PINMISSING -Wno-WIDTHEXPAND \
	               -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
	@echo "==== multi-clock top PASSED ===="

RTL_DIR        := $(abspath ../rtl)

VERILOG_SOURCES  = $(RTL_DIR)/itch_parser.sv
VERILOG_SOURCES += $(RTL_DIR)/order_book_top.sv
VERILOG_SOURCES += $(RTL_DIR)/order_book_m2.sv
VERILOG_SOURCES += $(RTL_DIR)/symbol_kvs.sv
VERILOG_SOURCES += $(RTL_DIR)/symbol_kvs_csr.sv
VERILOG_SOURCES += $(RTL_DIR)/ouch_encoder.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_rx.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_ab_arbiter.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_ab_grant.sv
VERILOG_SOURCES += $(RTL_DIR)/feed_front64.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_rx64.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_feed64.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_hdr_capture.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_feed.sv
VERILOG_SOURCES += $(RTL_DIR)/tcp_frame_tx.sv
VERILOG_SOURCES += $(RTL_DIR)/tcp_frame_tx64.sv
VERILOG_SOURCES += $(RTL_DIR)/tcp_frame_rx.sv
VERILOG_SOURCES += $(RTL_DIR)/tcp_engine.sv
VERILOG_SOURCES += $(RTL_DIR)/soup_client.sv
VERILOG_SOURCES += $(RTL_DIR)/order_session.sv
VERILOG_SOURCES += $(RTL_DIR)/xgmii_mac_tx.sv
VERILOG_SOURCES += $(RTL_DIR)/xgmii_mac_rx.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/packet_async_fifo.sv
VERILOG_SOURCES += $(RTL_DIR)/eth_mac_10g.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/axis_packet_fifo.sv
VERILOG_SOURCES += $(RTL_DIR)/axis_pack_8to64.sv
VERILOG_SOURCES += $(RTL_DIR)/axis_unpack_64to8.sv
VERILOG_SOURCES += $(RTL_DIR)/xgmii_mac_10g.sv
VERILOG_SOURCES += $(RTL_DIR)/udp_rx.sv
VERILOG_SOURCES += $(RTL_DIR)/order_tracker.sv
VERILOG_SOURCES += $(RTL_DIR)/eth_rx_filter.sv
VERILOG_SOURCES += $(RTL_DIR)/arp_responder.sv
VERILOG_SOURCES += $(RTL_DIR)/mold_rereq_tx.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/axil_cdc.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/counter_mirror.sv
VERILOG_SOURCES += $(RTL_DIR)/hft_core.sv
VERILOG_SOURCES += $(RTL_DIR)/hft_system_top.sv
VERILOG_SOURCES += $(RTL_DIR)/hft_system_1port.sv
VERILOG_SOURCES += $(RTL_DIR)/tcp_over_10g.sv
VERILOG_SOURCES += $(RTL_DIR)/order_store.sv
VERILOG_SOURCES += $(RTL_DIR)/price_ladder.sv
VERILOG_SOURCES += $(RTL_DIR)/order_book_v3.sv
VERILOG_SOURCES += $(RTL_DIR)/multi_symbol_book.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_imbalance.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_ofi.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_select.sv
VERILOG_SOURCES += $(RTL_DIR)/pipe_divu.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_market_maker.sv
VERILOG_SOURCES += $(RTL_DIR)/maker_gates.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_ofi_maker.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_avellaneda.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_depth_maker.sv
VERILOG_SOURCES += $(RTL_DIR)/strategy_engine.sv
VERILOG_SOURCES += $(RTL_DIR)/market_maker_top.sv
VERILOG_SOURCES += $(RTL_DIR)/risk_check.sv
VERILOG_SOURCES += $(RTL_DIR)/heartbeat_watchdog.sv
VERILOG_SOURCES += $(RTL_DIR)/strat_sel_guard.sv
VERILOG_SOURCES += $(RTL_DIR)/absolute_order_guard.sv
VERILOG_SOURCES += $(RTL_DIR)/volatility_breaker.sv
VERILOG_SOURCES += $(RTL_DIR)/decision_output_fifo.sv
VERILOG_SOURCES += $(RTL_DIR)/latency_counter.sv
VERILOG_SOURCES += $(RTL_DIR)/tick_to_trade_top.sv
VERILOG_SOURCES += $(RTL_DIR)/multi_symbol_top.sv
VERILOG_SOURCES += $(RTL_DIR)/market_state.sv
VERILOG_SOURCES += $(RTL_DIR)/order_ts_log.sv
VERILOG_SOURCES += $(RTL_DIR)/pnl_guard.sv
# CDC primitives + the 3-clock-domain wrapper (Phase 2). Harmless for the
# single-clock testbenches -- unused modules are simply not elaborated.
VERILOG_SOURCES += $(RTL_DIR)/cdc/sync_2ff.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/reset_sync.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/pulse_sync.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/async_fifo.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/handshake_mcp.sv
VERILOG_SOURCES += $(RTL_DIR)/cdc/axis_async_fifo.sv
VERILOG_SOURCES += $(RTL_DIR)/tick_to_trade_mc_top.sv
VERILOG_SOURCES += $(abspath ../f1/cl_tick_to_trade_core.sv)

# SystemVerilog Assertions, bound to the DUTs. Questa only — the Verilator
# smoke path and Vivado synthesis never see this file.
ifeq ($(SIM),questa)
    VERILOG_SOURCES += $(abspath pipeline_sva.sv)
endif

# Questa: point to your installation
QUESTA_DIR     ?= /home/abhishek/questasim2021

# Global timescale — avoids per-file `timescale directives which break
# under Questa 2021.2 -mfcu multi-file compilation
COMPILE_ARGS += -timescale 1ns/1ps

# Extra compile flags
ifeq ($(SIM),questa)
    SIM_ARGS += -suppress 3009    # 'module not used' warnings during M1
    # 12036: bind targets a module not instantiated under this toplevel
    # (the SVA file binds to all DUTs; single-module tests only have one) — benign.
    SIM_ARGS += -suppress 12036
endif

ifeq ($(SIM),verilator)
    EXTRA_ARGS += --trace --trace-fst
endif

# CDC block tests compile ONLY the cdc/ sources (self-contained crossing IPs).
# Usage: make CDC=1 SIM=verilator TOPLEVEL=async_fifo MODULE=tb_async_fifo
ifdef CDC
VERILOG_SOURCES = $(RTL_DIR)/cdc/sync_2ff.sv \
                  $(RTL_DIR)/cdc/reset_sync.sv \
                  $(RTL_DIR)/cdc/pulse_sync.sv \
                  $(RTL_DIR)/cdc/async_fifo.sv \
                  $(RTL_DIR)/cdc/handshake_mcp.sv \
                  $(RTL_DIR)/cdc/axis_async_fifo.sv
endif

COCOTB_RESOLVE_X = ZEROS

include $(shell cocotb-config --makefiles)/Makefile.sim
