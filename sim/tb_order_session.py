"""
End-to-end testbench for order_session.sv (build-order step 4c):
SoupBinTCP over the FPGA TCP client, against the Python TCP peer from
tb_tcp_engine.py with a SoupBinTCP/OUCH server layered on top (it checks the
credentials, accepts the login, answers every order with a Sequenced Data
reply, sends server heartbeats when idle, closes on logout).

Run: cd sim && make tcp-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import ouch  # noqa: E402
import soupbintcp as soup  # noqa: E402
import tcpip as t  # noqa: E402
from tb_tcp_engine import (CLOSED, DUT_IP, DUT_MAC, DUT_PORT, GW_MAC, PEER_IP,  # noqa: E402
                           PEER_PORT, Net, Peer)

from exchange_model import PASS, SESSION, SRV_HB, USER  # noqa: E402,F401


from exchange_model import SoupServer  # noqa: E402,F401  (moved to host/exchange_model.py)


async def start(dut, seed=1, loss=0.0, dup=0.0, reorder=0.0, rto=3000, password=PASS):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.my_mac.value = int.from_bytes(t.mac(DUT_MAC), "big")
    dut.gw_mac.value = int.from_bytes(t.mac(GW_MAC), "big")
    dut.my_ip.value = int.from_bytes(t.ip(DUT_IP), "big")
    dut.peer_ip.value = int.from_bytes(t.ip(PEER_IP), "big")
    dut.my_port.value, dut.peer_port.value = DUT_PORT, PEER_PORT
    dut.iss.value = 0x4000_0000
    dut.rto_cycles.value, dut.rto_max_cycles.value = rto, 8 * rto
    dut.max_retries.value, dut.time_wait_cycles.value = 10, 300
    dut.login_body.value = int.from_bytes(soup.login_request_payload(USER, PASS, "", 1), "big")
    dut.hb_tx_cycles.value, dut.rx_timeout_cycles.value = 6000, 30000
    for n in ("connect", "close", "abort_conn", "logout", "o_tvalid", "o_tdata", "o_tlast",
              "rx_tvalid", "rx_tdata", "rx_tlast"):
        getattr(dut, n).value = 0
    dut.d_tready.value = dut.tx_tready.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    net = Net(dut, seed, loss, dup, reorder)
    net.sample_app = False
    net.peer = SoupServer(net, password=password)
    cocotb.start_soon(net.run())
    d_msgs = []

    async def collect():
        cur = bytearray()
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.d_tvalid.value) and int(dut.d_tready.value):
                cur.append(int(dut.d_tdata.value))
                if int(dut.d_tlast.value):
                    d_msgs.append(bytes(cur))
                    cur = bytearray()

    cocotb.start_soon(collect())
    await RisingEdge(dut.clk)
    return net, d_msgs


async def strobe(dut, sig):
    sig.value = 1
    await RisingEdge(dut.clk)
    sig.value = 0


async def until(dut, cond, limit, what):
    for _ in range(limit):
        if cond():
            return
        await RisingEdge(dut.clk)
    raise AssertionError(f"timed out: {what}")


async def send_order(dut, pkt):
    for i, b in enumerate(pkt):
        dut.o_tvalid.value, dut.o_tdata.value, dut.o_tlast.value = 1, b, int(i == len(pkt) - 1)
        while True:
            await ReadOnly()
            ok = bool(dut.o_tready.value)
            await RisingEdge(dut.clk)
            if ok:
                break
    dut.o_tvalid.value = dut.o_tlast.value = 0


def order(i):
    side = "B" if i % 2 == 0 else "S"
    return ouch.soup_unsequenced(ouch.enter_order(ouch.order_token("HFTORD", i), side,
                                                  100 + i, "AAPL", 2_431_400 + i, firm="ABCD"))


@cocotb.test(timeout_time=60, timeout_unit="ms")
async def test_login_orders_and_replies_over_lossy_link(dut):
    """Connect -> Login Request -> Login Accepted -> 60 OUCH orders out, each
    answered with a Sequenced Data reply, over a link with 10% loss, 5%
    duplication and 5% reordering: the exchange receives exactly the 60
    orders in order, the FPGA delivers exactly the 60 replies in order,
    next_seq = 61; then logout -> the exchange closes."""
    net, d_msgs = await start(dut, seed=11, loss=0.10, dup=0.05, reorder=0.05)
    await strobe(dut, dut.connect)
    await until(dut, lambda: int(dut.order_ready.value) == 1, 200000, "order_ready")
    srv = net.peer
    assert srv.logins == [{"username": USER, "password": PASS, "session": "", "seq": 1}], srv.logins
    sid = int(dut.session_id.value).to_bytes(10, "big")
    assert sid == SESSION.encode(), f"session {sid}"
    orders = [order(i) for i in range(60)]
    for o in orders:
        await send_order(dut, o)
    await until(dut, lambda: len(srv.orders) == 60 and len(d_msgs) == 60, 3_000_000,
                "60 orders + 60 replies")
    assert [soup.unsequenced(b) for b in srv.orders] == orders, "exchange got different orders"
    assert d_msgs == srv.replies, "FPGA delivered different replies"
    for _ in range(5):                          # counters update on the last byte's edge
        await RisingEdge(dut.clk)
    ns, dropped = int(dut.next_seq.value), int(dut.orders_dropped.value)
    assert ns == 61 and dropped == 0, f"next_seq {ns}, orders_dropped {dropped}"
    rtx = int(dut.tcp_retransmits.value)
    await strobe(dut, dut.logout)
    await until(dut, lambda: srv.logouts == 1 and int(dut.order_ready.value) == 0, 400000, "logout")
    dut._log.info(f"PASS  login + 60 OUCH orders out / 60 Sequenced replies in, exact and in order "
                  f"over a 10%-loss link ({rtx} TCP retransmits); next_seq 61; logout closes the session")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_wrong_password_rejected(dut):
    """Server rejects the login ('J', reason 'A') and closes: never
    order_ready, login_rejected set, orders dropped not sent."""
    net, d_msgs = await start(dut, seed=12, password="different")
    await strobe(dut, dut.connect)
    await until(dut, lambda: int(dut.login_rejected.value) == 1, 200000, "login rejected")
    assert int(dut.reject_reason.value) == ord("A") and int(dut.order_ready.value) == 0
    await send_order(dut, order(0))
    for _ in range(2000):
        await RisingEdge(dut.clk)
    assert net.peer.orders == [] and int(dut.orders_dropped.value) == 1
    dut._log.info("PASS  wrong password: Login Rejected 'A', never order_ready, order dropped not sent")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_silent_server_aborts(dut):
    """Logged in, then the server goes silent: after rx_timeout the session is
    declared lost and the TCP connection is aborted (RST) -> CLOSED."""
    net, d_msgs = await start(dut, seed=13)
    await strobe(dut, dut.connect)
    await until(dut, lambda: int(dut.order_ready.value) == 1, 200000, "order_ready")
    net.peer.silent = True
    await until(dut, lambda: int(dut.session_lost.value) == 1, 200000, "session_lost")
    await until(dut, lambda: int(dut.tcp_state.value) == CLOSED, 20000, "TCP closed")
    await until(dut, lambda: any(r["flags"] & t.RST for _, r in net.dut_frames), 500,
                "the RST frame on the wire")          # ~60 cycles to serialize
    flags = [(c, hex(r["flags"]), len(r["payload"])) for c, r in net.dut_frames[-8:]]
    assert any(r["flags"] & t.RST for _, r in net.dut_frames), \
        f"abort must send a TCP RST; last DUT frames {flags}; err_timeout={int(dut.tcp_err_timeout.value)} " \
        f"err_reset={int(dut.tcp_err_reset.value)} session_lost at cycle {net.cycle}"
    dut._log.info("PASS  silent server: SoupBinTCP rx timeout -> session_lost -> TCP RST -> CLOSED")
