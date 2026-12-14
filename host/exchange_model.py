"""
exchange_model.py -- the exchange side of the order session, in plain Python.

The TCP peer (LISTEN -> SYN_RCVD -> ESTABLISHED, in-order receive, cumulative
ACKs, go-back-N send with its own retransmit timer) and the SoupBinTCP / OUCH
server on top of it (checks the login, answers every order, sends heartbeats,
closes on logout). Moved here unchanged from sim/tb_tcp_engine.py and
sim/tb_order_session.py (2026-10-07) so the simulation tests and the KR260 board
script (host/kr260_harness.py, through xgmii_harness) run the same code; the
tests import these names back.

The `net` object passed in supplies: peer_send(frame_bytes), cycle (a clock
count the timers use), link_idle() and rng (random.Random).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soupbintcp as soup  # noqa: E402
import tcpip as t  # noqa: E402

M32 = 0xFFFF_FFFF
# network identities of the two ends (the simulation tests' values)
DEFAULT_IDS = {"dut_mac": "02:00:00:00:00:01", "gw_mac": "02:00:00:00:00:fe",
               "dut_ip": "10.0.0.1", "peer_ip": "10.0.0.2", "dut_port": 40000, "peer_port": 9000}
USER, PASS = "TSTUSR", "s3cretpw"          # test-only credentials
SESSION = "NSDQ000001"
SRV_HB = 4000


def seq_lt(a, b):
    return ((a - b) & M32) >= 0x8000_0000


class Peer:
    """Minimal TCP server (the exchange side): LISTEN -> SYN_RCVD ->
    ESTABLISHED; in-order receive with cumulative ACKs; go-back-N send with
    its own retransmit timer; FIN / RST on request; can refuse a connect or
    go silent."""

    def __init__(self, net, iss=0x1000_0000, window=8192, rto=900, ids=None):
        self.net, self.iss, self.window, self.rto = net, iss, window, rto
        self.ids = dict(DEFAULT_IDS, **(ids or {}))   # MACs, IPs, ports of both ends
        self.state = "LISTEN"
        self.rcv_nxt = self.snd_una = self.snd_nxt = self.snd_max = 0
        self.data_in = bytearray()                # what the DUT sent us, in order
        self.out = bytearray()                    # what we send the DUT
        self.out_base = 0                         # seq of out[0]
        self.timer = None
        self.want_fin = self.fin_sent = self.fin_acked = False
        self.silent = self.refuse = False
        self.dut_window = 0                       # window the DUT advertises to us

    def _frame(self, flags, seq, payload=b"", ack=None):
        d = self.ids
        return t.frame(t.mac(d["dut_mac"]), t.mac(d["gw_mac"]), t.ip(d["peer_ip"]), t.ip(d["dut_ip"]),
                       d["peer_port"], d["dut_port"], seq, self.rcv_nxt if ack is None else ack,
                       flags, self.window, payload)

    def ack(self):
        self.net.peer_send(self._frame(t.ACK, self.snd_nxt))

    def on_frame(self, r):
        if self.silent or self.state == "CLOSED":
            return
        f, seq, pay = r["flags"], r["seq"], r["payload"]
        self.dut_window = r["window"]
        if f & t.RST:
            self.state = "CLOSED"
            return
        if f & t.SYN:
            if self.state == "LISTEN":
                if self.refuse:
                    self.net.peer_send(self._frame(t.RST | t.ACK, 0, ack=(seq + 1) & M32))
                    self.state = "CLOSED"
                    return
                self.rcv_nxt = (seq + 1) & M32
                self.snd_una, self.snd_nxt = self.iss, (self.iss + 1) & M32
                self.snd_max = self.snd_nxt
                self.out_base = self.snd_nxt
                self.state = "SYN_RCVD"
                self.timer = self.net.cycle + self.rto
            if self.state == "SYN_RCVD":                  # (re)send SYN-ACK
                self.net.peer_send(self._frame(t.SYN | t.ACK, self.iss))
            return
        if f & t.ACK:
            a = r["ack"]
            if self.state == "SYN_RCVD" and a == (self.iss + 1) & M32:
                self.state, self.timer = "ESTABLISHED", None
            # acceptable up to snd_max (highest ever sent), not snd_nxt: after a
            # go-back-N timeout snd_nxt is rewound, and an ACK for data sent
            # before the rewind is still legitimate (found by tb_tcp_over_10g)
            if seq_lt(self.snd_una, a) and not seq_lt(self.snd_max, a):
                self.snd_una = a
                if seq_lt(self.snd_nxt, a):
                    self.snd_nxt = a
                if self.fin_sent and a == self.snd_nxt:
                    self.fin_acked = True
                self.timer = None if a == self.snd_nxt else self.net.cycle + self.rto
        if pay or f & t.FIN:
            if seq == self.rcv_nxt:                       # in order: take it
                self.data_in += pay
                self.rcv_nxt = (self.rcv_nxt + len(pay) + (1 if f & t.FIN else 0)) & M32
            self.ack()                                    # (out of order: dup ACK)

    def queue(self, data: bytes):
        self.out += data

    def close(self):
        self.want_fin = True

    def reset(self):
        self.net.peer_send(self._frame(t.RST | t.ACK, self.snd_nxt))
        self.state = "CLOSED"

    def tick(self, cycle):
        if self.silent:
            return
        if self.timer is not None and cycle >= self.timer:
            if self.state == "SYN_RCVD":
                self.net.peer_send(self._frame(t.SYN | t.ACK, self.iss))
            else:                                         # go back to snd_una
                self.snd_nxt = self.snd_una
                if self.fin_sent and not self.fin_acked:
                    self.fin_sent = False
            self.timer = cycle + self.rto
        if self.state != "ESTABLISHED":
            return
        if not self.net.link_idle():                      # wire busy: wait
            return
        sent = (self.snd_nxt - self.out_base) & M32
        in_flight = (self.snd_nxt - self.snd_una) & M32
        room = self.dut_window - in_flight                # respect the DUT's window
        if sent < len(self.out) and room > 0:             # one segment, 1..120 B
            n = min(len(self.out) - sent, self.net.rng.randint(1, 120), room)
            self.net.peer_send(self._frame(t.ACK | t.PSH, self.snd_nxt, bytes(self.out[sent:sent + n])))
            self.snd_nxt = (self.snd_nxt + n) & M32
            if seq_lt(self.snd_max, self.snd_nxt):
                self.snd_max = self.snd_nxt
            if self.timer is None:
                self.timer = cycle + self.rto
        elif self.want_fin and not self.fin_sent:
            self.net.peer_send(self._frame(t.FIN | t.ACK, self.snd_nxt))
            self.snd_nxt = (self.snd_nxt + 1) & M32
            if seq_lt(self.snd_max, self.snd_nxt):
                self.snd_max = self.snd_nxt
            self.fin_sent = True
            if self.timer is None:
                self.timer = cycle + self.rto


class SoupServer(Peer):
    """Peer + SoupBinTCP/OUCH server behaviour on the TCP byte stream."""

    def __init__(self, net, password=PASS, user=USER, session=SESSION, hb_cycles=SRV_HB, **kw):
        super().__init__(net, **kw)
        self.password, self.parser, self.seen = password, soup.Parser(), 0
        self.user, self.session, self.hb_cycles = user, session, hb_cycles
        self.logins, self.orders, self.client_hbs, self.logouts = [], [], 0, 0
        self.replies, self.last_tx = [], 0
        # optional: reply_script(order_index, enter_order_body) -> list of OUCH
        # outbound messages to send back (host/ouch.py builders); None keeps the
        # short test acknowledgement below (every existing test uses that)
        self.reply_script = None
        # resting orders (time in force != 0) by token, and what a strict
        # exchange would complain about: Replace / Cancel of a token it does not
        # have, or two resting orders of ours on the same stock and side
        self.live, self.violations = {}, []
        self.counts = {"enter": 0, "replace": 0, "cancel": 0, "filled": 0, "races": 0}
        # optional: after each order received, fully fill a random resting order
        # with this probability (Executed reply). A Replace / Cancel that then
        # arrives for the filled order is a race, ignored and counted, not a
        # violation (it was in flight before our Executed reached the client).
        self.fill_prob, self.filled = 0.0, set()
        self.fill_side = None                            # b"B" / b"S": fill only that side (stress tests)
        self.exec_info = {}                              # token -> the order it was (side, stock, ...)
        self.events = []                                 # (what, token...) for debugging
        import random as _r
        self._rng = _r.Random(5)

    def reply(self, pkt):
        self.queue(pkt)
        self.last_tx = self.net.cycle

    def on_frame(self, r):
        super().on_frame(r)
        new = bytes(self.data_in[self.seen:])
        self.seen = len(self.data_in)
        for typ, body in self.parser.feed(new):
            if typ == "L":
                req = soup.parse_login_request(body)
                self.logins.append(req)
                if req["username"] == self.user and req["password"] == self.password:
                    self.reply(soup.login_accepted(self.session, 1))
                else:
                    self.reply(soup.login_rejected("A"))
                    self.close()
            elif typ == "U" and body[:1] in (b"U", b"X"):          # Replace / Cancel Order
                self.orders.append(body)
                self._replace_or_cancel(body)
                self._maybe_fill()
            elif typ == "U":
                self.orders.append(body)
                self.counts["enter"] += 1
                self.events.append(("ENTER", body[1:15].decode(), body[15:16].decode()))
                if int.from_bytes(body[32:36], "big") != 0:          # resting (time in force)
                    tok, side, stock = body[1:15], body[15:16], body[20:28]
                    if any(o["stock"] == stock and o["side"] == side for o in self.live.values()):
                        self.violations.append(f"second resting {side.decode()} order on {stock.decode().strip()}")
                    self.live[tok] = {"side": side, "stock": stock, "shares": int.from_bytes(body[16:20], "big"),
                                      "price": int.from_bytes(body[28:32], "big")}
                if self.reply_script is not None:
                    reps = self.reply_script(len(self.orders) - 1, body)
                else:
                    reps = [b"A" + body[1:15] + len(self.orders).to_bytes(4, "big")]   # accepted + token
                for rep in reps:
                    self.replies.append(rep)
                    self.reply(soup.sequenced(rep))
                self._maybe_fill()
            elif typ == "R":
                self.client_hbs += 1
            elif typ == "O":
                self.logouts += 1
                self.close()

    def _maybe_fill(self):
        import ouch
        pool = sorted(t for t, o in self.live.items() if self.fill_side in (None, o["side"]))
        if self.fill_prob and pool and self._rng.random() < self.fill_prob:
            tok = self._rng.choice(pool)
            o = self.live.pop(tok)
            self.filled.add(tok)
            self.exec_info[tok] = o
            self.counts["filled"] += 1
            self.events.append(("FILL", tok.decode()))
            rep = ouch.executed(tok.decode(), o["shares"], o["price"], match=self.counts["filled"])
            self.replies.append(rep)
            self.reply(soup.sequenced(rep))

    def _replace_or_cancel(self, body):
        import ouch
        if body[:1] == b"U":
            self.counts["replace"] += 1
            old, new = body[1:15], body[15:29]
            self.events.append(("REPLACE", old.decode(), new.decode()))
            shares, price = int.from_bytes(body[29:33], "big"), int.from_bytes(body[33:37], "big")
            o = self.live.pop(old, None)
            if o is None:
                if old in self.filled:
                    self.counts["races"] += 1                      # filled while the Replace was in flight
                    self.filled.add(new)                           # ... so its replacement never exists either
                else:
                    self.violations.append(f"Replace of unknown token {old.decode()}")
                return
            self.live[new] = dict(o, shares=shares, price=price)
            rep = ouch.replaced(new.decode(), o["side"].decode(), shares, o["stock"].decode(), price, old.decode())
        else:
            self.counts["cancel"] += 1
            tok = body[1:15]
            self.events.append(("CANCEL", tok.decode()))
            o = self.live.pop(tok, None)
            if o is None:
                if tok in self.filled:
                    self.counts["races"] += 1
                else:
                    self.violations.append(f"Cancel of unknown token {tok.decode()}")
                return
            rep = ouch.canceled(tok.decode(), o["shares"])
        self.replies.append(rep)
        self.reply(soup.sequenced(rep))

    def tick(self, cycle):
        if (self.state == "ESTABLISHED" and not self.silent and self.logins
                and cycle - self.last_tx > self.hb_cycles):
            self.reply(soup.server_heartbeat())
        super().tick(cycle)
