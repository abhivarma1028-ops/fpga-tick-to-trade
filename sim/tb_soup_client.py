"""
Testbench for soup_client.sv (build-order step 4c): SoupBinTCP 3.00 client
checked against host/soupbintcp.py. The TCP side is driven directly: server
packets arrive as a byte stream cut into random chunks with random gaps (as
TCP delivers them), with random back-pressure on the client's outputs.

Run: cd sim && make tcp-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import ouch  # noqa: E402
import soupbintcp as soup  # noqa: E402

USER, PASS = "TSTUSR", "s3cretpw"          # test-only credentials, never real ones
HB, RX_TIMEOUT = 400, 3000


class Harness:
    def __init__(self, dut, seed):
        self.dut, self.rng = dut, random.Random(seed)
        self.tx_pkts, self.cur = [], bytearray()
        self.d_msgs, self.dcur = [], bytearray()
        self.rx_queue = bytearray()
        self.cycle, self.aborts = 0, []

    async def start(self, ready_p=0.8):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 4, unit="ns").start())
        d.rst_n.value = 0
        body = soup.login_request_payload(USER, PASS, "", 1)
        d.login_body.value = int.from_bytes(body, "big")
        d.hb_tx_cycles.value, d.rx_timeout_cycles.value = HB, RX_TIMEOUT
        for n in ("logout", "tcp_up", "r_tvalid", "r_tdata", "o_tvalid", "o_tdata", "o_tlast"):
            getattr(d, n).value = 0
        d.t_tready.value = d.d_tready.value = 1
        for _ in range(3):
            await RisingEdge(d.clk)
        d.rst_n.value = 1
        cocotb.start_soon(self._monitor())
        cocotb.start_soon(self._backpressure(ready_p))
        cocotb.start_soon(self._drive_rx())
        await RisingEdge(d.clk)

    async def _backpressure(self, ready_p):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            d.t_tready.value = 1 if self.rng.random() < ready_p else 0
            d.d_tready.value = 1 if self.rng.random() < ready_p else 0

    async def _monitor(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            self.cycle += 1
            if int(d.t_tvalid.value) and int(d.t_tready.value):
                self.cur.append(int(d.t_tdata.value))
                if int(d.t_tlast.value):
                    self.tx_pkts.append((self.cycle, bytes(self.cur)))
                    self.cur = bytearray()
            if int(d.d_tvalid.value) and int(d.d_tready.value):
                self.dcur.append(int(d.d_tdata.value))
                if int(d.d_tlast.value):
                    self.d_msgs.append(bytes(self.dcur))
                    self.dcur = bytearray()
            if int(d.abort_req.value):
                self.aborts.append(self.cycle)

    async def _drive_rx(self):
        """Serve rx_queue bytes in random-size chunks with random gaps."""
        d = self.dut
        while True:
            if not self.rx_queue:
                d.r_tvalid.value = 0
                await RisingEdge(d.clk)
                continue
            n = self.rng.randint(1, 40)
            for _ in range(n):
                if not self.rx_queue:
                    break
                d.r_tvalid.value, d.r_tdata.value = 1, self.rx_queue[0]
                while True:
                    await ReadOnly()
                    ok = bool(d.r_tready.value)
                    await RisingEdge(d.clk)
                    if ok:
                        break
                del self.rx_queue[0]
            d.r_tvalid.value = 0
            for _ in range(self.rng.randint(0, 30)):
                await RisingEdge(d.clk)

    def server(self, data: bytes):
        self.rx_queue += data

    async def order(self, pkt: bytes):
        d = self.dut
        for i, b in enumerate(pkt):
            d.o_tvalid.value, d.o_tdata.value, d.o_tlast.value = 1, b, int(i == len(pkt) - 1)
            while True:
                await ReadOnly()
                ok = bool(d.o_tready.value)
                await RisingEdge(d.clk)
                if ok:
                    break
        d.o_tvalid.value = d.o_tlast.value = 0

    async def cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.dut.clk)

    async def until(self, cond, limit, what):
        for _ in range(limit):
            if cond():
                return
            await RisingEdge(self.dut.clk)
        raise AssertionError(f"timed out: {what}")


def order_pkt(i):
    return ouch.soup_unsequenced(ouch.enter_order(ouch.order_token("HFTORD", i), "B", 100 + i,
                                                  "AAPL", 2_431_400 + i))


def types(pkts):
    return [p[2:3].decode() for _, p in pkts]


async def login(h, session="SESS000001", seq=1):
    h.dut.tcp_up.value = 1
    await h.until(lambda: types(h.tx_pkts).count("L") >= 1, 400, "login request")
    h.server(soup.login_accepted(session, seq))
    await h.until(lambda: int(h.dut.logged_in.value) == 1, 2000, "logged in")


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_login_on_connect(dut):
    """Nothing before TCP is up; then exactly one Login Request, byte-exact."""
    h = Harness(dut, 1)
    await h.start()
    await h.cycles(200)
    assert h.tx_pkts == [], f"sent {h.tx_pkts} before the TCP connection was up"
    dut.tcp_up.value = 1
    await h.cycles(300)
    assert [p for _, p in h.tx_pkts] == [soup.login_request(USER, PASS, "", 1)], h.tx_pkts
    body = soup.parse_login_request(h.tx_pkts[0][1][3:])
    assert body == {"username": USER, "password": PASS, "session": "", "seq": 1}
    dut._log.info("PASS  one Login Request, byte-exact, only once TCP is up")


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_orders_gated_by_login(dut):
    """Orders before Login Accepted are dropped (counted, never sent); after
    it they pass through byte-exact, one TCP message each. Session and the
    ASCII sequence number are parsed from the (chunked) Login Accepted."""
    h = Harness(dut, 2)
    await h.start()
    dut.tcp_up.value = 1
    await h.until(lambda: len(h.tx_pkts) == 1, 400, "login")
    await h.order(order_pkt(0))
    await h.order(order_pkt(1))
    await h.cycles(3)                       # counter updates on the last byte's edge
    assert int(dut.orders_dropped.value) == 2, f"dropped {int(dut.orders_dropped.value)}"
    assert types(h.tx_pkts) == ["L"], f"sent {types(h.tx_pkts)}"
    h.server(soup.debug("hello") + soup.login_accepted("ABCDEFGH", 98765432109876))
    await h.until(lambda: int(dut.logged_in.value) == 1, 2000, "logged in")
    sid = int(dut.session_id.value).to_bytes(10, "big")
    assert sid == b"  ABCDEFGH", f"session {sid}"
    assert int(dut.next_seq.value) == 98765432109876, f"next_seq {int(dut.next_seq.value)}"
    for i in range(2, 7):
        await h.order(order_pkt(i))
    await h.until(lambda: len(h.tx_pkts) >= 6, 3000, "5 orders out")
    await h.cycles(3)
    assert [p for _, p in h.tx_pkts[1:6]] == [order_pkt(i) for i in range(2, 7)], \
        f"sent {types(h.tx_pkts)}"
    assert int(dut.orders_sent.value) == 5, f"orders_sent {int(dut.orders_sent.value)}"
    dut._log.info("PASS  2 orders before login dropped; 5 after it byte-exact; session + "
                  "14-digit ASCII sequence number parsed")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_sequenced_stream(dut):
    """300 random server packets (Sequenced Data incl. empty, heartbeats,
    debug) in random TCP chunking with back-pressure: every Sequenced Data
    body delivered exactly, next_seq advanced once per 'S'."""
    h = Harness(dut, 3)
    await h.start(ready_p=0.6)
    await login(h, seq=500)
    rng = random.Random(33)
    bodies, n_s, n_h, stream = [], 0, 0, b""
    for _ in range(300):
        k = rng.random()
        if k < 0.7:
            b = bytes(rng.randrange(256) for _ in range(rng.choice([0, 1, 40, 64, 200])))
            stream += soup.sequenced(b)
            n_s += 1
            if b:
                bodies.append(b)
        elif k < 0.9:
            stream += soup.server_heartbeat()
            n_h += 1
        else:
            stream += soup.debug("dbg%d" % rng.randrange(1000))
    h.server(stream)
    await h.until(lambda: not h.rx_queue, 200000, "stream consumed")
    await h.cycles(50)
    assert h.d_msgs == bodies, f"{len(h.d_msgs)} bodies delivered, expected {len(bodies)}"
    assert int(dut.next_seq.value) == 500 + n_s
    assert int(dut.seq_rcvd.value) == n_s and int(dut.hb_rcvd.value) == n_h
    dut._log.info(f"PASS  {n_s} Sequenced Data ({len(bodies)} non-empty) + {n_h} heartbeats + "
                  f"debug, random chunking: bodies exact, next_seq {500 + n_s}")


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_heartbeats(dut):
    """Idle: a Client Heartbeat every ~hb_tx_cycles. Busy: none."""
    h = Harness(dut, 4)
    await h.start(ready_p=1.0)
    await login(h)
    start = len(h.tx_pkts)
    await h.cycles(HB * 4 + 50)
    hbs = [c for c, p in h.tx_pkts[start:] if p == soup.client_heartbeat()]
    gaps = [b - a for a, b in zip(hbs, hbs[1:])]
    assert len(hbs) >= 3 and all(HB <= g <= HB + 10 for g in gaps), f"heartbeat gaps {gaps}"
    # keep sending orders more often than HB: no heartbeat in between
    mark = len(h.tx_pkts)
    for i in range(8):
        await h.order(order_pkt(i))
        await h.cycles(HB // 3)
    assert soup.client_heartbeat() not in [p for _, p in h.tx_pkts[mark:]], "heartbeat while busy"
    dut._log.info(f"PASS  idle heartbeats every {gaps} cycles; none while orders flow")


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_reject_eos_timeout_logout_reconnect(dut):
    """Login rejected; reconnect logs in again; End of Session logs out;
    silence past rx_timeout -> session_lost + one abort_req; logout sends 'O'."""
    h = Harness(dut, 5)
    await h.start()
    dut.tcp_up.value = 1
    await h.until(lambda: len(h.tx_pkts) == 1, 400, "login")
    h.server(soup.login_rejected("A"))
    await h.until(lambda: int(dut.login_rejected.value) == 1, 1000, "rejected")
    assert int(dut.reject_reason.value) == ord("A") and int(dut.logged_in.value) == 0
    # reconnect: new TCP connection -> a new Login Request
    dut.tcp_up.value = 0
    await h.cycles(5)
    await login(h)
    assert types(h.tx_pkts).count("L") == 2 and int(dut.login_rejected.value) == 0
    h.server(soup.end_of_session())
    await h.until(lambda: int(dut.end_of_session.value) == 1, 1000, "end of session")
    assert int(dut.logged_in.value) == 0
    # log in again (new connection), then go silent
    dut.tcp_up.value = 0
    await h.cycles(5)
    await login(h)
    await h.cycles(RX_TIMEOUT + 200)
    assert int(dut.session_lost.value) == 1 and int(dut.logged_in.value) == 0
    assert len(h.aborts) == 1, f"abort_req pulses: {h.aborts}"
    # new connection, logout
    dut.tcp_up.value = 0
    await h.cycles(5)
    await login(h)
    dut.logout.value = 1
    await RisingEdge(dut.clk)
    dut.logout.value = 0
    await h.until(lambda: soup.logout_request() in [p for _, p in h.tx_pkts], 500, "logout")
    dut._log.info("PASS  reject (reason A), re-login on reconnect, end of session, rx timeout "
                  "-> session_lost + 1 abort_req, logout 'O'")
