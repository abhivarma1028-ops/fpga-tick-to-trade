"""
Full-chain testbench for multi_symbol_top built with ORDER_TCP=1,
OUCH_DATA_BYTES=1 (build-order step 4d):

  ITCH in -> book -> strategy -> risk -> OUCH encoder -> SoupBinTCP ->
  FPGA TCP client -> Ethernet frames -> (lossy link) -> Python TCP peer with a
  SoupBinTCP/OUCH exchange server -> replies back to m_axis_resp_*

Everything is configured the way a host would: over the s_axil_sym_ AXI-Lite
slave (symbol table, tickers, order entry, TCP addressing/timers, login body).

Run: cd sim && make tcp-top-test
"""

import os
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import ouch  # noqa: E402
import soupbintcp as soup  # noqa: E402
import tcpip as t  # noqa: E402
from axil_helper import AxiLiteMaster  # noqa: E402
from synth_itch import SynthITCH  # noqa: E402
from symbol_table import order_entry_writes, plan_table, table_writes  # noqa: E402
from tb_multi_symbol_top import CLK, REAL_SLICE, _m2_book_decisions, _real_messages, drive_framed, ouch_sides, reset  # noqa: E402
from tb_order_session import PASS, SESSION, USER, SoupServer  # noqa: E402
from tb_tcp_engine import DUT_IP, DUT_MAC, DUT_PORT, GW_MAC, PEER_IP, PEER_PORT, Net  # noqa: E402

OS_CTRL, OS_STATUS, LOGIN0 = 0x160, 0x164, 0x1A0
NEXT_SEQ_LO, ORDERS_SENT, ORDERS_DROPPED, TCP_RETX = 0x1D0, 0x1D8, 0x1DC, 0x1E0
R_HALT = 4
# (action, price, shares) of the orders 1500 real AAPL messages produce (golden chain, per-symbol limit;
# a fixed list of the first 4 until the 4-symbol build's per-symbol limit, 2026-10-08)
REAL_AAPL = _m2_book_decisions(1500) if os.path.exists(REAL_SLICE) else []     # this build: m2 book (BOOK_V3 = 0)


def session_writes(rto=4000):
    ip = lambda s: int.from_bytes(t.ip(s), "big")
    mac = lambda s: int.from_bytes(t.mac(s), "big")
    body = soup.login_request_payload(USER, PASS, "", 1).ljust(48, b"\0")
    w = [(0x168, mac(DUT_MAC) >> 32), (0x16C, mac(DUT_MAC) & 0xFFFF_FFFF),
         (0x170, mac(GW_MAC) >> 32), (0x174, mac(GW_MAC) & 0xFFFF_FFFF),
         (0x178, ip(DUT_IP)), (0x17C, ip(PEER_IP)), (0x180, (DUT_PORT << 16) | PEER_PORT),
         (0x184, 0x5000_0000), (0x188, rto), (0x18C, 8 * rto), (0x190, 10), (0x194, 300),
         (0x198, 6000), (0x19C, 30000)]
    w += [(LOGIN0 + 4 * i, int.from_bytes(body[4 * i:4 * i + 4], "big")) for i in range(12)]
    return w


async def start(dut, loss=0.0, dup=0.0, reorder=0.0, seed=21):
    cocotb.start_soon(Clock(dut.clk, CLK, unit="ns").start())
    axil = AxiLiteMaster(dut, "s_axil_sym_")
    axil.idle()
    dut.s_axil_sym_awaddr.value = 0; dut.s_axil_sym_wdata.value = 0
    dut.s_axil_sym_wstrb.value = 0;  dut.s_axil_sym_araddr.value = 0
    dut.eth_rx_tvalid.value = dut.eth_rx_tlast.value = dut.eth_rx_tdata.value = 0
    dut.eth_tx_tready.value = 1
    dut.m_axis_resp_tready.value = 1
    await reset(dut)
    net = Net(dut, seed, loss, dup, reorder, tx="eth_tx_", rx="eth_rx_")
    net.sample_app = False
    net.peer = SoupServer(net)
    cocotb.start_soon(net.run())
    resp, rejects = [], []

    async def collect():
        cur = bytearray()
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_axis_resp_tvalid.value) and int(dut.m_axis_resp_tready.value):
                cur.append(int(dut.m_axis_resp_tdata.value))
                if int(dut.m_axis_resp_tlast.value):
                    resp.append(bytes(cur))
                    cur = bytearray()
            if int(dut.risk_reject.value):
                rejects.append(int(dut.risk_reason.value))

    cocotb.start_soon(collect())
    await RisingEdge(dut.clk)
    return axil, net, resp, rejects


async def program(axil, writes):
    for a, d in writes:
        assert await axil.write(a, d) == 0, f"write 0x{a:03x}"


async def until(dut, cond, limit, what):
    for _ in range(limit):
        if cond():
            return
        await RisingEdge(dut.clk)
    raise AssertionError(f"timed out: {what}")


@cocotb.test(timeout_time=40, timeout_unit="ms")
async def test_no_trading_before_login(dut):
    """Everything configured but NOT connected: a strong imbalance produces
    no order on the wire -- risk_check rejects with R_HALT because
    order_ready is low -- and the login body reads back as zeros."""
    axil, net, resp, rejects = await start(dut)
    await program(axil, table_writes(plan_table({"TEST": 1}, ["TEST"], nslots=4)))
    await program(axil, order_entry_writes(firm="ABCD"))
    await program(axil, session_writes())
    for i in range(12):                              # write-only: password never readable
        v, _ = await axil.read(LOGIN0 + 4 * i)
        assert v == 0, f"LOGIN_BODY word {i} read back 0x{v:08x}"
    s = SynthITCH(stock_locate=1)
    await drive_framed(dut, s.add(ref=1, side="S", shares=100, price=1_500_100))
    await drive_framed(dut, s.add(ref=2, side="B", shares=300, price=1_499_900))
    await ClockCycles(dut.clk, 400)
    st, _ = await axil.read(OS_STATUS)
    assert st & 0x10 == 0, "order_ready must be low before connect"
    assert rejects and set(rejects) == {R_HALT}, f"risk rejects {set(rejects)}, expected only R_HALT"
    assert not [r for _, r in net.dut_frames], "no frame may leave before connect"
    dut._log.info(f"PASS  not logged in: {len(rejects)} decisions rejected with R_HALT, "
                  f"0 frames on the wire, login body reads back as 0")


@cocotb.test(timeout_time=80, timeout_unit="ms")
async def test_real_aapl_orders_over_tcp_to_exchange(dut):
    """Connect + log in through the CSR, then 1500 real AAPL ITCH messages:
    the exchange receives exactly the golden orders (byte-exact OUCH Enter
    Orders, m2-book chain with the per-symbol limit: 9) over TCP on a lossy link,
    answers each, and the FPGA delivers exactly those replies on m_axis_resp_*."""
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    axil, net, resp, rejects = await start(dut, loss=0.05, dup=0.02, reorder=0.02)
    framed, directory = _real_messages(1500)
    await program(axil, table_writes(plan_table(directory, ["AAPL"], nslots=4)))
    await program(axil, order_entry_writes(firm="ABCD"))
    await program(axil, session_writes())
    assert await axil.write(OS_CTRL, 0x1) == 0                       # connect
    await until(dut, lambda: int(dut.order_ready.value) == 1, 400000, "order_ready")
    srv = net.peer
    assert srv.logins == [{"username": USER, "password": PASS, "session": "", "seq": 1}]
    for f in framed:
        await drive_framed(dut, f)
    n = len(REAL_AAPL)
    await until(dut, lambda: len(srv.orders) == n and len(resp) == n, 2_000_000,
                f"{n} orders at the exchange + {n} replies back")
    await ClockCycles(dut.clk, 2000)
    sides = ouch_sides([(0, a, p, n) for a, p, n in REAL_AAPL])       # 'T' for short sells
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, "AAPL", p,
                             firm="ABCD") for i, ((a, p, n), sd) in enumerate(zip(REAL_AAPL, sides))]
    assert srv.orders == want, "exchange received different OUCH orders"
    assert resp == srv.replies and len(srv.orders) == n, "replies differ / extra orders"
    sent, _ = await axil.read(ORDERS_SENT)
    dropped, _ = await axil.read(ORDERS_DROPPED)
    nseq, _ = await axil.read(NEXT_SEQ_LO)
    retx, _ = await axil.read(TCP_RETX)
    assert (sent, dropped, nseq) == (n, 0, n + 1), f"sent {sent} dropped {dropped} next_seq {nseq}"
    dec = [ouch.decode_packet(soup.unsequenced(o)) for o in srv.orders]
    dut._log.info("PASS  real AAPL ITCH -> FPGA -> OUCH over TCP (5% loss link, "
                  f"{retx} retransmits) -> exchange got exactly: "
                  + ", ".join(f"{d['side']} {d['shares']} {d['stock']} @ {d['price'] / 1e4:.2f} ({d['token']})"
                              for d in dec) + f"; {n} replies delivered; SOUP next_seq {nseq}")
