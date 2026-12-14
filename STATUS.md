# Project status — reference-architecture build order

Last updated 2026-09-26 (steps 1–5 done in simulation; step 5's physical link needs a 10G board). Tracks the build order from the *Tick-to-Trade
Reference Architecture* brief (redrawn from Algo-Logic's published T2T / PTRC
block diagrams and mapped onto `rtl/` and `host/`).

| Step | Block | Status |
|---|---|---|
| 1 | KVS: `stock_locate` → book slot lookup | **Done**, verified |
| 2 | Order-entry encoder: OUCH 4.2 Enter Order in SoupBinTCP | **Done**, verified |
| 3 | MoldUDP64 feed handler in RTL (A/B arbitration, dedup, gap → halt) | **Done**, verified |
| 4 | TCP order-session endpoint (TCP client + SoupBinTCP, integrated) | **Done**, verified |
| 5 | Custom low-latency 10G MAC (64-bit XGMII) | **Done in simulation**, verified (TX, RX, CDC bridge, TCP end to end). The physical SFP+/PCS link needs the board |

All of this lives in `multi_symbol_top`. The timing-signed-off build
(`tick_to_trade_top` / `tick_to_trade_mc_top`, WNS -0.031 ns) is untouched.

## Step 1 — symbol KVS

**Bug fixed:** `multi_symbol_book` used to route by `stock_locate[1:0]`. Real
NASDAQ codes run into the thousands, so unrelated stocks shared a book.
AAPL's code also changes day to day (13, 14, 21, 23 in `data/`), so the table
is reprogrammed from each day's feed.

- `rtl/symbol_kvs.sv`
  - Associative table, 0 added cycles.
  - Identity map at reset.
  - Unmapped symbols are dropped and counted.
- `rtl/symbol_kvs_csr.sv`: AXI-Lite slave `s_axil_sym_*` (register map in the file header).
- `host/symbol_table.py`: ticker → locate from 'R' (or Add) messages; produces the register writes for PYNQ `MMIO`.

## Step 2 — OUCH order-entry encoder

- `rtl/ouch_encoder.sv`: decision → 52-byte SoupBinTCP 'U' + OUCH 4.2 'O' packet.
  - 8 bytes/beat (7 beats) or 1 byte/beat.
  - First beat is out 1 cycle after the decision.
  - Exchange-invalid orders are dropped and counted.
  - No checksum field: OUCH/Soup define none; TCP (step 4) provides integrity.
- Output: `m_axis_ouch_*` on `multi_symbol_top`, fed by its own decision FIFO.
- Config registers at 0x80–0xE0 of the same CSR: tickers, token prefix, firm, TIF, flags, sequence number and counters.
- `host/ouch.py` is the golden model. `host/tb_ouch.py` checks it against the spec's offset table.

**Real data:** the 2019-10-30 AAPL slice produces 4 byte-exact orders. Tick-to-order is 60 ns at 250 MHz in simulation.

## Step 3 — MoldUDP64 feed handler

`multi_symbol_top` built with `FEED_MOLD=1` takes raw MoldUDP64 UDP payloads on
NASDAQ-style A and B lines (`s_axis_mold_a_*`, `s_axis_mold_b_*`). The default,
`FEED_MOLD=0`, keeps the original per-message ITCH input.

- `rtl/mold_hdr_capture.sv`: one per line. Reads the 20-byte header, then holds the line until it is granted.
- `rtl/mold_ab_arbiter.sv`: **sequence-aware** A/B arbitration.
  - Grants the line that is next in sequence.
  - A line that has run ahead (it lost a packet) waits up to `WAIT_CYCLES` for the other line to fill in the missing packet.
  - Before sync, it syncs on the earliest packet either line has. The A/B test found a bug where it didn't; now fixed.
- `rtl/mold_rx.sv`
  - Syncs to the session and sequence number, and drops duplicates.
  - A gap (from a message or a heartbeat) raises `feed_halt`, which is ORed into `effective_halt`, so there is **no trading until the host clears it**.
  - Keeps the gap's start and length for a re-request.
  - Counts other-session and malformed packets.
  - Cut-through: message bytes leave the cycle they arrive.
- `rtl/mold_feed.sv`: arbiter + receiver.
- CSR `0x100`–`0x150`:
  - `FEED_CTRL` (resync, clear halt, gap-halt enable), `FEED_STATUS`;
  - expected seq, last gap, counters, session;
  - per-line packet counts, `WAIT_CYCLES` (reset 1250 = 5 µs), wait counters.
  - The CSR address width grew to 9 bits.
- `host/moldudp64.py`: packet builder, re-request packet, and a `MoldReceiver` golden model.

**Cost:** 22 framing bytes plus **1 arbitration cycle per packet**. Message bytes are cut-through.

**Results:**
- 1,500 real AAPL messages over A/B lines losing ~10% of packets each (56 / 51 lost): 0 gaps, and every message delivered once.
- 1,203 duplicates dropped exactly.
- The **same 4 decisions and 4 OUCH orders as plain ITCH**.
- Fuzz: 1,200 datagrams (duplicates, loss, reorder, truncation, other sessions) match the model exactly.
- With `WAIT_CYCLES=0`, the same lossy lines give 69 false gaps and 219 lost messages. This is why the arbiter waits.

**Limits:**
- 1 byte/cycle (2 Gb/s at 250 MHz). A 10G line needs the 64-bit datapath (steps 4–5).
- A duplicate packet still occupies the pipe while it is skipped.
- `WAIT_CYCLES` must exceed the real A-to-B skew.

## Step 4 — TCP order session (DONE 2026-09-26)

Plan:
- 4a: framing + checksums.
- 4b: TCP engine.
- 4c: SoupBinTCP client (login, heartbeats).
- 4d: `multi_symbol_top` + CSR integration.

**4a — DONE, verified** (`make tcp-test` runs its first two legs):
- `rtl/tcp_frame_tx.sv`: Ethernet/IPv4/TCP frame builder, both checksums computed in hardware, padding to 60 bytes.
  - 400 random frames byte-exact vs `host/tcpip.py`; scapy confirms the checksums.
  - First byte out 1 cycle after the request.
- `rtl/tcp_frame_rx.sv`: parser + verifier (MAC, IPv4, not a fragment, IP/port pair, both checksums; options and padding accepted).
  - The payload is released only after the checksum is verified.
  - 600 frames: exactly the right ones accepted, and every drop under the right reason.
  - A mutation check proves the odd-length checksum fix is exercised.
- `host/tcpip.py` (golden model) + `host/tb_tcpip.py` (cross-check vs scapy, 600 frames both ways). Run with `~/cocotb-env/bin/python`, since scapy lives in that venv.

**4b — DONE, verified** (`make tcp-test`, engine leg 5/5):
- `rtl/tcp_engine.sv`: TCP client with the following:
  - connect/SYN_SENT/ESTABLISHED;
  - active and passive close (FIN_WAIT_1/2, CLOSING, TIME_WAIT, CLOSE_WAIT, LAST_ACK);
  - RST handling;
  - message-per-segment send buffer with a precomputed checksum;
  - peer window respected;
  - RTO with doubling backoff capped at `rto_max`, go-back-N, fast retransmit on 3 dup ACKs;
  - abort + RST after `max_retries`;
  - in-order receive into an rx FIFO whose free space is the advertised window;
  - `snd_max` for ACK acceptance after a rewind.
- `sim/tb_tcp_engine.py`: Python TCP peer (the exchange side) over a serial link with loss/dup/reorder.
  - Clean link: 47,287 B out as exactly 300 segments + 20,000 B in, byte-exact, 0 retransmits, full close.
  - Lossy link (15% loss, 5% dup, 10% reorder, both ways, seq wrapping 2^32): 29 KB out + 15 KB in exactly once, in order. 180 retransmits, 29 RTOs, 27 fast retransmits.
  - 300-byte peer window: at most 104 B in flight.
  - Silent peer: retransmits at [600, 1200, 2400, 2400] cycles, then RST + `err_timeout`.
  - Passive close, peer RST and a refused connect.
- **Found and fixed:**
  - **Real RTL bug:** `tcp_frame_rx` paused reception during payload hand-over, so it received at half line rate. A line-rate peer's ACKs then queued until the TCP timers expired and the connection aborted. Fixed with ping-pong (double) buffers.
  - **Testbench bugs, not RTL:** the first "hang" was the test peer flooding (a segment every cycle, ignoring the window). The peer is now window-aware over a serial link. The expected backoff list was also shifted by one doubling.
- **Mutation note:** reverting the `snd_max` fix still passes the lossy test, but with 236 retransmits / 41 RTOs instead of 180 / 29. It is an efficiency fix, not a correctness one here.
- **Host rule:** set RTO above the loaded round-trip time. The engine has no RTT estimator (documented).

**4c — DONE, verified** (`make tcp-test` legs 4–5):
- `rtl/soup_client.sv`: SoupBinTCP 3.00 client.
  - Sends the Login Request once TCP is up. The 46-byte body (username, password, session, requested seq) comes from host registers; there are **no credentials in the design**.
  - OUCH 'U' packets pass through only while logged in. Otherwise they are dropped and counted, never sent.
  - Sends a client heartbeat when idle, and Logout on request.
  - Stream parser, robust to TCP chunking: Login Accepted (session + ASCII seq converted to binary), Rejected, Sequenced Data forwarded (so `next_seq` is ready for a re-login), heartbeats, debug, End of Session.
  - Receive silence past the timeout raises `session_lost` + an abort request.
- `rtl/order_session.sv`: `tcp_engine` + `soup_client`.
  - `order_ready` = established AND logged in, the signal trading should gate on.
  - `session_lost` aborts the TCP connection.
- `host/soupbintcp.py` (golden model, layouts checked against the spec) + `host/tb_soupbintcp.py`.
- Results:
  - `tb_soup_client` 5/5 (random TCP chunking, back-pressure, heartbeat timing, reject / EOS / timeout / logout / reconnect).
  - `tb_order_session` 3/3 against the Python TCP peer + Soup/OUCH server:
    - 10% loss link: login, then **60 OUCH orders out and 60 sequenced replies in, exact and in order** (73 TCP retransmits), `next_seq` 61, logout closes.
    - Wrong password rejected, with nothing sent.
    - Silent server → `session_lost` → TCP RST → CLOSED.
  - All failures along the way were testbench read races (counters read on the same edge they update); values were confirmed before fixing.

**4d — DONE, verified** (`make tcp-top-test` 2/2):
- `multi_symbol_top` has a `ORDER_TCP` parameter (default 0 = OUCH out on `m_axis_ouch_*` as before). With `ORDER_TCP=1` (and `OUCH_DATA_BYTES=1`, enforced with `$error`):
  - orders go `ouch_encoder` → `order_session` → Ethernet frames on `eth_tx_*` / `eth_rx_*`;
  - exchange replies come out on `m_axis_resp_*`;
  - `order_ready` is an output;
  - **`!order_ready` is ORed into `effective_halt`, so there is no trading unless connected and logged in.**
- CSR `0x160`–`0x1EC`:
  - `OS_CTRL` (connect, close, abort, logout) and `OS_STATUS`;
  - MACs, IPs, ports, ISS;
  - RTO / RTO max / retries / TIME_WAIT / heartbeat / rx timeout (reset to the SoupBinTCP spec values at 250 MHz);
  - **`LOGIN_BODY` is write-only (reads return 0), so the password never leaves the chip**;
  - `next_seq`, order counters, TCP retransmits, session.
- Results:
  - Not logged in: 45 decisions rejected with `R_HALT`, **0 frames on the wire**, and the login body reads back as 0.
  - Full chain on a 5% loss link: real AAPL ITCH → book → strategy → risk → OUCH → SoupBinTCP → TCP → exchange. The exchange received **exactly the 4 orders, byte-exact** (B 100 @243.14 ×2, S 250 @243.40, S 200 @243.49, tokens HFTORD00000000..03), and 4 replies came back on `m_axis_resp`. Soup `next_seq` = 5.
- Full regression green: kvs 4/7/7, ouch 5/5, mold 10/2, tcp 2/2/5/5/3, tcp-top 2, top 6, engine 5, fifo 1, tick_to_trade 6, mc 4, Python 11/11.

## Step 5 — 10G MAC over XGMII (DONE in simulation, 2026-09-26)

Scope: the MAC logic, all simulation-verified. The SFP+/GTH/10GBASE-R PCS bring-up needs the KR260.
Reference models: `cocotbext-eth` 0.1.28's XgmiiSource/XgmiiSink, an independent XGMII implementation (installed in ~/cocotb-env).

- **5a, `rtl/xgmii_mac_tx.sv`:** 64-bit AXIS → XGMII.
  - /S/ + preamble + SFD on lane 0; zero-pad to 60.
  - On-the-fly CRC-32 FCS, /T/, IPG ≥ 12; underrun → /E/.
  - Results: 300 frames with valid FCS, payload exact, IPG ≥ 12. Back-to-back runs at 99.8% of line rate.
- **5b, `rtl/xgmii_mac_rx.sv`:** XGMII → 64-bit AXIS.
  - Accepts /S/ on lane 0 **or lane 4** (deficit idle count) and re-aligns.
  - Checks preamble/SFD; runs CRC over the FCS against residue 0xDEBB20E3; strips the FCS.
  - `m_tuser` flags bad frames: FCS error, runt, bad preamble, control error.
  - Results: 400 mixed frames (197 lane-4 starts), 200 forced lane-4, and 200 with DIC off, all correct. A mutation test (aligner removed) → 0 frames out.
- **5c, core bridge + end to end:**
  - `rtl/cdc/packet_async_fifo.sv`: dual-clock, whole-frame FIFO.
    - The committed Gray pointer advances one step per cycle, so it is CDC-safe.
    - TX is store-and-forward with back-pressure.
    - RX drops bad frames, and drops whole frames on full.
  - `rtl/eth_mac_10g.sv`: 8-bit 250 MHz core ↔ 64-bit 156.25 MHz MAC.
  - `rtl/tcp_over_10g.sv`: `tcp_engine` + `eth_mac_10g`.
  - `sim/tb_tcp_over_10g.py`, against the Python TCP peer over real XGMII:
    - clean link: 30,624 B out + 8,000 B in, byte-exact; 0 FCS errors, drops, underruns or retransmits;
    - 10% loss each way: exactly-once delivery, with 122 TCP retransmits;
    - 400-frame line-rate burst (10% bad FCS): 197 delivered intact, 180 dropped whole on FIFO full, 0 partial frames reached TCP.
  - QuestaSim `vlog` on all step-5 RTL: 0 errors, 0 warnings.
- **Test-model bug found and fixed:** in `sim/tb_tcp_engine.py`'s `Peer`, after a go-back-N timeout the peer rejected the DUT's valid ACKs for data sent before the rewind, because it checked against `snd_nxt` instead of `snd_max`, so the connection stalled forever. The old byte-wide link never exposed it: its RTT stayed under the peer's RTO. `tcp-test` and `tcp-top-test` re-run green.
- **Known limit (by design, documented in `eth_mac_10g.sv`):** the core side is 8 bits at 250 MHz = 2 Gb/s. A sustained 10G burst toward the core overflows the 4 KB RX FIFO and whole frames are dropped (counted in `rx_dropped_full`). Order-entry traffic from an exchange is far below this. A 64-bit core datapath removes the limit and is the natural follow-up once hardware exists.
- Run: `cd sim && make mac-test` (also in `run_full_regression.sh`).

## Order-book redesign (docs/30) — 2026-09-26

This fixes the review's critical finding: m2's 256-slot table got the book wrong on 36–89 % of real messages.

- B1–B5 are done in simulation. `rtl/order_store.sv`, `rtl/price_ladder.sv` and `rtl/order_book_v3.sv` equal the **true order-by-order book after every message of all 9 real AAPL days**, and after every message of a 4-symbol interleave. Faults are never silent.
- **Selectable with `BOOK_V3=1`** on `tick_to_trade_top` and `multi_symbol_top`. The default is still m2 until Vivado timing is run on v3.
- End to end on real AAPL, v3's decisions equal the true-book golden chain exactly.
- Latency: tick-to-trade is 70 ns (65 ns with `BOOK_FAST_DIV=1`, if it meets timing) against m2's 55 ns.
- The Vivado source lists (`ip/stage_ip_sources.sh`, `ip/ooc_lint.sh`) include the new files; `ooc_lint` also checks `BOOK_V3=1`.
- Also fixed later on 2026-09-26: review item 6 (Alpaca `client_order_id` + ambiguous-error lookup; `host/tb_alpaca_submit_errors.py`) and item 7 (`risk_check` same-cycle correction; the QuestaSim `risk_correct.do` case had been passing vacuously). Item 8 is superseded by v3.
- Tests: `make store-test ladder-test v3-test`, plus `sim/tb_order_book_true.py` and `sim/book_accuracy.py --check`.

## 10G system integration (docs/31) — 2026-09-26

- All IPs are connected through the CDC as one system: 3 × `xgmii_mac_10g` (feeds A/B, orders) ↔ `axis_packet_fifo` ↔ width converters ↔ **`hft_core`** (MoldUDP64 over Ethernet via the new `udp_rx`, the exact v3 book, TCP order entry) ↔ host (AXI-Lite ×2, control, status, decisions, replies).
- Flat reference `rtl/hft_system_top.sv`. `make system-test`: real AAPL over XGMII on both feed lines (15 % loss on B) → exactly the 8 golden OUCH orders over TCP over XGMII at a Python exchange; the host sees the same decisions and every reply.
- Vivado side, **scripted, not run** (you run Vivado):
  - `ip/stage_ip_sources.sh` and `ip/package_all_ips.tcl` now cover 13 IPs, with `rtl_brain` defaulting to `BOOK_V3=1`.
  - `ip/build_hft_system_bd.tcl` builds the block design; `ip/check_bd_script.py` pre-flights it against the RTL.
  - The run-book is in docs/31.
- Fixed in the old `build_mc_bd.tcl`: `rtl_brain`'s heartbeat was unconnected, so IP Integrator tied it to 0 and the watchdog would halt trading about 40 ms after reset.
- A complete real trading day (AAPL 10-18-2019, 1.67M messages, all types) replays through `order_book_v3` in RTL exactly against the true book. Book capacity was raised to 64k orders and 8k levels per side after the full day showed that 32k / 4k overflow.

## Follow-ups 6–10 (docs/31) — 2026-09-26

- **Complete data:**
  - the old real slices lacked F, U and C messages;
  - new complete full days (10-18, 07-30, 10-30-2019, more downloading) and 20k slices;
  - v3 is exact over whole days;
  - the 64k / 8k capacity was necessary (07-30 peaks at 32,854 live orders).
- **Feed bursts, measured:** the whole market never exceeds about 1 Gb/s over 100 µs, but 10-µs bursts reach 12.8 KB. So the feed FIFOs are 32 KB, not a 64-bit rebuild. A 20 KB line-rate burst gives 0 drops (the 4 KB negative control drops).
- **New network pieces:**
  - host-visible XGMII statistics (`counter_mirror`, 14th IP, port `s_axil_net`);
  - an ARP responder on the order port.
- **Bring-up tool:** `host/hft_system_ctl.py`. The password is prompt-only and write-only.

## How to verify

```
cd sim && make kvs-test && make ouch-test && make mold-test && make tcp-test && make tcp-top-test
cd sim && make sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_top \
    EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
./run_all_tests.sh          # includes tb_symbol_table.py, tb_ouch.py, tb_moldudp64.py, tb_tcpip.py
./run_full_regression.sh    # includes kvs-test, ouch-test, mold-test, tcp-test and tcp-top-test
```

## Open items

- ~~Imbalance taker re-firing / double order~~: **resolved in A** (see "Safety fixes (A)" below).
  - `FIRE_ONCE_PER_STATE` now allows one decision per book state.
  - The real-AAPL `B 100 @ 243.14` ×2 turned out to be two distinct book states, so it is correct.
- ~~`MAX_ORDER_SIZE_SHARES` 1,000,000 vs OUCH < 1,000,000~~: **resolved in A** (default 999_999).
- `data/aapl_real_slice_05302019.bin` is 0 bytes: its download failed. Re-run `data/fetch_multi_regime_samples.sh`.
- `multi_symbol_top` leaves `itch_parser.s_axis_tkeep` unconnected, which causes a harmless "tkeep mismatch" `$warning`.
- **Telegram bot not working reliably:** the `plugin:telegram` MCP server keeps disconnecting mid-session, and replies can't be sent while it's down. Needs a restart via `~/claude-telegram.sh` and investigation.
- Board not chosen yet:
  - Kria KR260 recommended (10G SFP+).
  - KV260 if 10G isn't needed.
  - PYNQ-Z2 as the budget option (no 10G).

## Health check — 2026-09-26 (user asked "check the entire project")

Ran every test in the project: full regression, every cocotb bench not in it, and all 30 QuestaSim benches.

**Result: everything passes. The one exception is 5 QuestaSim benches that run clean but have no pass/fail self-check.**

- `run_full_regression.sh`: 17/17 PASS (EXIT 0).
- Unregressed cocotb benches: all pass. Examples: parser 18, imbalance 21, risk 7, guards 5+4+3, latency 4+1, multi-regime replay.
- QuestaSim: 25 PASS, 0 FAIL, 5 run without a verdict (`book`, `parser`, `strategy`, `latency`, `risk`). Before the fixes, 14 of 30 could not run.

**Found and fixed:**
1. `tb_strategy_ofi_maker`: its latency search window assumed DIV_W=64 (66 cycles), but since commit 2edc2c5 the latency is 42. The RTL was fine (500 quotes, 0 mismatches). The bench was never in the regression.
2. `tb_phase3_pipeline`, `tb_shadow_quotes`, `tb_replay_regression`, `tb_cl_csr`: they drive 1 byte/beat into a DUT that defaults to 8. They pass when built with `BYTES_PER_BEAT=1`. The new `make legacy-test` target (added to the full regression) covers all five benches in 1 and 2.
3. **Latent bug, retired F1:** `f1/cl_tick_to_trade_core.sv` defaults to `BYTES_PER_BEAT=8` but always pushes one byte per beat, so its default build could never work. Reported only; not changed.
4. **My bug, step 4d:** `symbol_kvs_csr.sv` used `aw_addr_lat` before declaring it. Verilator accepts this; QuestaSim `vlog-2730` rejects it. Fixed.
5. `market_maker_top.sv`: `lc_arvalid` was used before its declaration (vlog-2388), the only strict-SV failure in the tree. Fixed; the cocotb test still passes.
6. QuestaSim `.do` compile lists: 10 were missing modules (6 pre-existing, 4 broken by steps 1–2). Now synced to the Makefile list.
7. QuestaSim wave scripts named 4 renamed signals, so they aborted before `run`. Fixed.
8. `tb_tick_to_trade_top.sv` and `tb_itch_parser.sv` drove 8 bits into a 64-bit port. Now built with `BYTES_PER_BEAT=1`. `tt_top` passes (42 cycles = 210 ns); the README said 39 and is updated.
9. **`ip/ooc_lint.sh` could never fail:** it had no `exit $fail`, so the regression showed PASS while the `tick_to_trade_top` list was missing 5 safety modules. Fixed the list and the exit code, and proved it now fails on an incomplete list. The packaging scripts already had the modules, so the packaged IP is fine.

**Git:** branch `risk-register-hardening`, last commit 3 weeks ago, 79 changed/untracked paths. That is steps 1–5 plus older uncommitted work. **Nothing is committed.** `sim_build*` directories (60) are gitignored.

## Safety fixes (A) — 2026-09-26, from docs/29 deep review

Fixed and verified:
- **Finding 2:** the imbalance taker fires once per book state.
- **Finding 3:** the hardware order-rate limit is on (1000 per 1 s).
- **Finding 4:** short sales are marked `T`.
- **Finding 5:** Alpaca takers are IOC.
- **Finding 9:** the size limit is 999,999.

Verification:
- Full regression 18/18.
- Extra cocotb benches all pass.
- QuestaSim 25 PASS / 0 FAIL (4 stress benches select the legacy re-fire stimulus).
- Python equivalence 0 mismatches.

**Timing:** `tick_to_trade_top` changed (strategy latch compare, rate-limit counter, `out_short`). Re-run Vivado timing on it.

Still open (need your decision): 1 (order-book redesign, critical), 6, 7, 8.
