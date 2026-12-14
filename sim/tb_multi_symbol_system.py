"""
tb_multi_symbol_system.py -- FOUR symbols live on the KR260 system.

hft_system_1port at the KR260 settings with NSYMBOLS = 4, all four slots
programmed. The feed is real ITCH for four symbols (four AAPL days relabelled
by multi_stream.py: own stock_locate, own ticker, refs renumbered, merged by
timestamp), over XGMII in MoldUDP64. The exchange must receive EXACTLY the
golden OUCH orders, each with its own symbol's ticker: per-symbol true books,
one shared strategy on the symbol that changed, firm-wide and per-symbol risk
limits, per-symbol short-sale marking.
Run: cd sim && make multi-symbol-system-test
"""
import os
import random
import sys

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge
from cocotbext.eth import XgmiiFrame

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
import multi_stream as ms  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, FEED_B_IP, FEED_B_PORT, SESSION, feed_frame, host_wait  # noqa: E402
from tb_hft_system_1port import TIMERS, bring_up  # noqa: E402
from tb_multi_symbol_top import ouch_sides  # noqa: E402
from tb_order_session import PASS, USER  # noqa: E402
from tb_tcp_engine import DUT_IP, DUT_MAC, DUT_PORT, GW_MAC, PEER_IP, PEER_PORT  # noqa: E402

N_PER = int(os.environ.get("MS_PER", "1500"))


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_four_symbols_end_to_end(dut):
    nsym = len(dut.u_sys.u_core.u_core.mkt_sym_halted)          # NSYMBOLS of this build
    assert nsym == 4, f"build has NSYMBOLS={nsym}; this test needs 4"
    port, link, sym, net = await bring_up(dut, 83)
    stream, directory = ms.build(N_PER, nsym)
    exp = ms.golden(stream, nsym, side=True)                 # FILL_TRACK + ORDER_TCP: one-sided gate (H-030)
    cfg = {"symbols": ms.TICKERS[:nsym], "locates": directory,
           "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
           "session": {"my_mac": DUT_MAC, "gw_mac": GW_MAC, "my_ip": DUT_IP, "peer_ip": PEER_IP,
                       "my_port": DUT_PORT, "peer_port": PEER_PORT, "username": USER},
           "feeds": {"a_ip": FEED_A_IP, "a_port": FEED_A_PORT, "b_ip": FEED_B_IP, "b_port": FEED_B_PORT,
                     "a_enable": True, "b_enable": False}}
    for a, d in ctl.configure_plan(cfg, PASS, timers=TIMERS, iss=0x5000_0000):
        assert await sym.write(a, d) == 0, f"CSR write 0x{a:03x}"
    await RisingEdge(dut.host_clk)
    dut.halt.value = 0
    assert await sym.write(ctl.OS_CTRL, ctl.OS_CONNECT) == 0
    await host_wait(dut, lambda: int(dut.order_ready.value) == 1, 200_000, "order_ready")
    await RisingEdge(dut.host_clk)

    core = dut.u_sys.u_core.u_core
    dbg = {"dec": 0, "ok": 0, "rej": {}, "upd": 0}

    async def mon():
        from cocotb.triggers import ReadOnly
        while True:
            await RisingEdge(dut.core_clk)
            await ReadOnly()
            if int(core.dec_valid.value):
                dbg["dec"] += 1
            if int(core.risk_valid.value):
                dbg["ok"] += 1
            if int(core.risk_reject.value):
                r = int(core.risk_reason.value); dbg["rej"][r] = dbg["rej"].get(r, 0) + 1
            if int(core.book_update.value):
                dbg["upd"] += 1
            v = int(core.vol_trip_s.value)
            if v and "trip" not in dbg:
                dbg["trip"] = (v, int(core.parser_unsupported_count.value), cocotb.utils.get_sim_time("ns"),
                               [(int(core.bid_price_all.value) >> (32 * k)) & 0xFFFFFFFF for k in range(4)],
                               [(int(core.ask_price_all.value) >> (32 * k)) & 0xFFFFFFFF for k in range(4)])
    cocotb.start_soon(mon())
    pk = mold.packetize(stream, SESSION, 1, max_per_packet=4, rng=random.Random(3))
    for _, _, d in pk:
        while port.count() >= 2:
            await RisingEdge(dut.xgmii_clk)
        await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        await ClockCycles(dut.xgmii_clk, 200)
    await port.wait()
    srv = link.peer
    sides = ouch_sides([(s, a, p, n) for _, s, a, p, n in exp])
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, ms.TICKERS[s], p, firm="ABCD")
            for i, ((_, s, a, p, n), sd) in enumerate(zip(exp, sides))]
    try:
        await host_wait(dut, lambda: len(srv.orders) >= len(exp), 400_000, f"{len(exp)} orders at the exchange")
    except AssertionError:
        await RisingEdge(dut.host_clk)
        st = ctl.decode_status({a_: (await sym.read(a_))[0] for a_ in ctl.STATUS_REGS})
        core = dut.u_sys.u_core.u_core
        dec = lambda o: (o[15:16].decode(), int.from_bytes(o[16:20], "big"), o[20:28].decode().strip(),
                         int.from_bytes(o[28:32], "big"))
        dut._log.warning(f"got {len(srv.orders)} of {len(want)}: "
                         f"{[dec(o) for o in srv.orders]} vs golden {[dec(o) for o in want]}")
        dut._log.warning(f"feed fwd {st['feed']['forwarded']} gaps {st['feed']['gap_events']} unmapped "
                         f"{st['unmapped_symbol_drops']} book_fault {int(dut.book_fault.value)} "
                         f"strategy decisions {dbg['dec']}, risk-approved {dbg['ok']}, rejects {dbg['rej']}, "
                         f"book updates {dbg['upd']}")
        names = ["halt", "watchdog_tripped", "book_crossed", "invalid_strat_sel", "volatility_tripped",
                 "feed_halt", "feed_recovering", "order_ready", "book_fault", "effective_halt"]
        dut._log.warning(f"first trip: {dbg.get('trip')}")
        dut._log.warning("halt sources: " + ", ".join(f"{n}={int(getattr(core, n).value)}" for n in names
                                                         if hasattr(core, n)))
        raise
    await ClockCycles(dut.core_clk, 5000)
    if srv.orders != want:
        i = next((k for k, (g, w) in enumerate(zip(srv.orders, want)) if g != w), min(len(srv.orders), len(want)))
        dut._log.warning(f"first difference at order {i}: got {srv.orders[i][:40] if i < len(srv.orders) else None}"
                         f" want {want[i][:40] if i < len(want) else None}")
    assert srv.orders == want, f"exchange got {len(srv.orders)} orders, golden {len(want)}"
    per = {}
    for _, s, *_ in exp:
        per[ms.TICKERS[s]] = per.get(ms.TICKERS[s], 0) + 1
    dut._log.info(f"PASS four symbols live: {len(stream)} real messages in {len(pk)} datagrams; the exchange got "
                  f"exactly the {len(want)} golden orders, each with its own ticker {per}")
