"""
tb_quote_encoder.py -- ouch_encoder's resting-quote management (cfg_rest_en).

A random stream of decisions -- maker quotes and taker orders, two symbol slots,
both sides, prices and sizes that often repeat, sells that flip between long
and short -- with resting orders randomly filled in between, and cancel_all
strobes. The bench plays order_tracker's part (q_seq -> q_open: is this token
still open?) and a Python model of the rules says exactly which packet each
decision must produce:
  quote, nothing open on that side      -> Enter Order (TIF = cfg_tif_rest)
  quote, open, same price and size      -> nothing
  quote, open, short-sale marking flips -> Cancel the resting order, nothing else
  quote, open, otherwise                -> Replace (existing token -> new token)
  taker order (or cfg_rest_en = 0)      -> Enter Order (TIF = cfg_tif), as before
  cancel_all                            -> Cancel every open resting quote
Every packet is compared byte for byte (host/ouch.py builds the expected ones),
and so is what order_tracker is told: trk_hs once per decision with its fields,
next_seq advancing only for a new token, cancel_pkt on Cancels, dec_nopkt when a
decision sends nothing of its own, m_dec on the packets that carry a decision.
Run: cd sim && make quote-test
"""
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import ouch  # noqa: E402

PFX = "HFTORD"
TICKERS = ["AAPL", "MSFT"]
TIF, TIF_REST = 0, 99998
FIRM = "ABCD"


def pkt_of(payload):
    return ouch.soup_unsequenced(payload)


class Model:
    def __init__(self):
        self.seq = 0
        self.lq = {}                      # idx -> [seq, px, sz, short]
        self.open = set()                 # tokens the exchange still has open

    def tok(self, s):
        return ouch.order_token(PFX, s)

    def decide(self, sym, action, short, px, sz, quote, rest_en):
        """-> (packets, new_token_used, cancel, nopkt)"""
        ok = sym < 2 and 0 < sz < 1_000_000 and 0 < px <= 0x7735939C
        short = short and action
        side = "B" if not action else ("T" if short else "S")
        if not (quote and rest_en):
            if not ok:
                return [], False, False, True
            p = pkt_of(ouch.enter_order(self.tok(self.seq), side, sz, TICKERS[sym], px, tif=TIF, firm=FIRM))
            self.open.add(self.seq); self.seq += 1
            return [p], True, False, False
        if not ok:
            return [], False, False, True
        idx = sym * 2 + action
        e = self.lq.get(idx)
        live = e is not None and e[0] in self.open
        if not live:
            p = pkt_of(ouch.enter_order(self.tok(self.seq), side, sz, TICKERS[sym], px, tif=TIF_REST, firm=FIRM))
            self.lq[idx] = [self.seq, px, sz, short]
            self.open.add(self.seq); self.seq += 1
            return [p], True, False, False
        if e[3] != short:
            p = pkt_of(ouch.cancel_order(self.tok(e[0])))
            self.open.discard(e[0]); del self.lq[idx]
            return [p], False, True, True
        if e[1] == px and e[2] == sz:
            return [], False, False, True
        p = pkt_of(ouch.replace_order(self.tok(e[0]), self.tok(self.seq), sz, px, tif=TIF_REST))
        self.open.discard(e[0]); self.open.add(self.seq)
        self.lq[idx] = [self.seq, px, sz, short]; self.seq += 1
        return [p], True, False, False

    def cancel_all(self):
        out = []
        for idx in range(4):
            e = self.lq.pop(idx, None)
            if e is not None and e[0] in self.open:
                out.append(pkt_of(ouch.cancel_order(self.tok(e[0]))))
                self.open.discard(e[0])
        return out


@cocotb.test()
async def test_resting_quotes(dut):
    rng = random.Random(41)
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    for n in ("s_valid", "s_sym", "s_action", "s_short", "s_price", "s_size", "s_quote", "seq_load",
              "seq_load_val", "cancel_all", "q_open"):
        getattr(dut, n).value = 0
    dut.cfg_ticker.value = sum(int.from_bytes(t.ljust(8).encode(), "big") << (64 * i) for i, t in enumerate(TICKERS))
    dut.cfg_token_pfx.value = int.from_bytes(PFX.encode(), "big")
    dut.cfg_firm.value = int.from_bytes(FIRM.encode(), "big")
    dut.cfg_tif.value = TIF
    dut.cfg_tif_rest.value = TIF_REST
    dut.cfg_display.value = ord("Y"); dut.cfg_capacity.value = ord("P"); dut.cfg_customer_type.value = ord(" ")
    dut.cfg_rest_en.value = 1
    dut.m_tready.value = 1
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    m = Model()

    got, cur = [], bytearray()
    ev = {"trk": [], "cancel": 0, "nopkt": 0, "mdec": []}
    # what the tracker answers: the exchange state BEFORE the current step
    # (the model updates its own state when it computes the expectation)
    ans = {"open": set()}

    # Timing: inputs change 1 ps after a rising edge; the sampler reads at the
    # falling edge (mid-cycle, everything settled); a handshake seen there is
    # taken at the next rising edge.
    async def sampler():
        nonlocal cur
        while True:
            await FallingEdge(dut.clk)
            if int(dut.m_tvalid.value) and int(dut.m_tready.value):
                if not cur:
                    ev["mdec"].append(int(dut.m_dec.value))
                k = int(dut.m_tkeep.value)
                cur += int(dut.m_tdata.value).to_bytes(8, "little")[:bin(k).count("1")]
                if int(dut.m_tlast.value):
                    got.append(bytes(cur)); cur = bytearray()
            if int(dut.trk_hs.value):
                ev["trk"].append((int(dut.trk_action.value), int(dut.trk_sym.value), int(dut.trk_size.value),
                                  int(dut.next_seq.value)))
            if int(dut.cancel_pkt.value):
                ev["cancel"] += 1
            if int(dut.dec_nopkt.value):
                ev["nopkt"] += 1
            # the tracker's answer for whatever q_seq the encoder asks about
            dut.q_open.value = int(int(dut.q_seq.value) in ans["open"])
            if os.environ.get("QDBG"):
                dut._log.info(f"t={cocotb.utils.get_sim_time('ns')} est={int(dut.est.value)} q_seq={int(dut.q_seq.value)} "
                              f"q_open->{int(int(dut.q_seq.value) in ans['open'])} open={sorted(ans['open'])} "
                              f"lq_v={[int(dut.lq_v[i].value) for i in range(4)]} lq_seq={[int(dut.lq_seq[i].value) for i in range(4)]}")

    cocotb.start_soon(sampler())

    async def idle():
        for _ in range(4):
            await RisingEdge(dut.clk)
        while int(dut.m_tvalid.value) or not int(dut.s_ready.value):
            await RisingEdge(dut.clk)
        await ClockCycles(dut.clk, 2)

    stats = {"enter": 0, "replace": 0, "cancel": 0, "unchanged": 0, "taker": 0, "fills": 0, "sweeps": 0}
    px = {(s, a): 1_000_000 + rng.randrange(20) * 100 for s in range(2) for a in range(2)}
    n_dec = 0
    for step in range(600):
        await FallingEdge(dut.clk)
        r = rng.random()
        if r < 0.06 and m.open:                                   # a resting order fills / is cancelled away
            m.open.discard(rng.choice(sorted(m.open))); stats["fills"] += 1
            ans["open"] = set(m.open)
            continue
        if r < 0.09:                                              # cancel everything
            ans["open"] = set(m.open)
            exp = m.cancel_all()
            before = len(got); c0 = ev["cancel"]
            await RisingEdge(dut.clk); await Timer(1, unit="ps")
            dut.cancel_all.value = 1
            await RisingEdge(dut.clk); await Timer(1, unit="ps")
            dut.cancel_all.value = 0
            await idle()
            assert got[before:] == exp, f"step {step}: cancel_all sent {len(got) - before} packets, expected {len(exp)}"
            assert ev["cancel"] - c0 == len(exp)
            ans["open"] = set(m.open)
            stats["sweeps"] += 1
            continue
        sym = rng.randrange(2) if rng.random() > 0.03 else 3     # an unknown slot now and then (rejected)
        act = rng.randrange(2)
        quote = int(rng.random() < 0.8)
        if rng.random() < 0.5:
            px[(sym % 2, act)] += rng.choice([-100, 0, 100])
        p = px[(sym % 2, act)]
        sz = rng.choice([100, 100, 100, 200])
        short = int(rng.random() < 0.15)
        ans["open"] = set(m.open)
        exp, newtok, canc, nopkt = m.decide(sym, act, short, p, sz, quote, 1)
        before, t0, c0, n0, s0 = len(got), len(ev["trk"]), ev["cancel"], ev["nopkt"], m.seq - int(newtok)
        await RisingEdge(dut.clk); await Timer(1, unit="ps")
        dut.s_valid.value = 1; dut.s_sym.value = sym; dut.s_action.value = act; dut.s_short.value = short
        dut.s_price.value = p; dut.s_size.value = sz; dut.s_quote.value = quote
        while True:
            await FallingEdge(dut.clk)
            if int(dut.s_ready.value):
                break
        await RisingEdge(dut.clk); await Timer(1, unit="ps")      # taken at this edge
        dut.s_valid.value = 0
        await idle()
        ans["open"] = set(m.open)
        n_dec += 1
        assert got[before:] == exp, (f"step {step}: decision sym {sym} act {act} short {short} px {p} sz {sz} "
                                     f"quote {quote}: got {[g[3:4] for g in got[before:]]} expected {[e[3:4] for e in exp]}")
        assert len(ev["trk"]) - t0 == 1, f"step {step}: trk_hs pulsed {len(ev['trk']) - t0} times"
        a, s_, z, nseq = ev["trk"][-1]
        assert (a, s_, z) == (act, sym, sz) and nseq == s0, f"step {step}: tracker view {ev['trk'][-1]}"
        assert int(dut.next_seq.value) == m.seq, f"step {step}: next_seq {int(dut.next_seq.value)} vs {m.seq}"
        assert ev["cancel"] - c0 == int(canc) and ev["nopkt"] - n0 == int(nopkt), f"step {step}: cancel/nopkt"
        if exp:
            assert ev["mdec"][-1] == int(not canc), f"step {step}: m_dec"
            kind = chr(exp[0][3])
            stats["taker" if not quote else {"O": "enter", "U": "replace", "X": "cancel"}[kind]] += 1
        elif quote and nopkt and sym < 2:
            stats["unchanged"] += 1
    assert int(dut.quote_replaces.value) == stats["replace"] and int(dut.quote_unchanged.value) == stats["unchanged"]
    dut._log.info(f"PASS resting quotes: {n_dec} decisions, {len(got)} packets byte-exact; {stats}")


@cocotb.test()
async def test_rest_disabled_is_unchanged(dut):
    """cfg_rest_en = 0: quotes are plain Enter Orders with cfg_tif, as before."""
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    for n in ("s_valid", "s_sym", "s_action", "s_short", "s_price", "s_size", "s_quote", "seq_load",
              "seq_load_val", "cancel_all", "q_open", "cfg_rest_en"):
        getattr(dut, n).value = 0
    dut.cfg_ticker.value = sum(int.from_bytes(t.ljust(8).encode(), "big") << (64 * i) for i, t in enumerate(TICKERS))
    dut.cfg_token_pfx.value = int.from_bytes(PFX.encode(), "big")
    dut.cfg_firm.value = int.from_bytes(FIRM.encode(), "big")
    dut.cfg_tif.value = TIF; dut.cfg_tif_rest.value = TIF_REST
    dut.cfg_display.value = ord("Y"); dut.cfg_capacity.value = ord("P"); dut.cfg_customer_type.value = ord(" ")
    dut.m_tready.value = 1
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    got, cur = [], bytearray()
    for k in range(6):
        await RisingEdge(dut.clk); await Timer(1, unit="ps")
        dut.s_valid.value = 1; dut.s_sym.value = 0; dut.s_action.value = 0; dut.s_quote.value = 1
        dut.s_price.value = 1_000_000; dut.s_size.value = 100
        while True:
            await FallingEdge(dut.clk)
            if int(dut.s_ready.value):
                break
        await RisingEdge(dut.clk); await Timer(1, unit="ps")
        dut.s_valid.value = 0
        while True:
            await FallingEdge(dut.clk)
            if int(dut.m_tvalid.value):
                cur += int(dut.m_tdata.value).to_bytes(8, "little")[:bin(int(dut.m_tkeep.value)).count("1")]
                if int(dut.m_tlast.value):
                    got.append(bytes(cur)); cur = bytearray(); break
    exp = [pkt_of(ouch.enter_order(ouch.order_token(PFX, k), "B", 100, "AAPL", 1_000_000, tif=TIF, firm=FIRM))
           for k in range(6)]
    assert got == exp
    dut._log.info("PASS cfg_rest_en = 0: six identical quotes -> six plain Enter Orders, byte-exact")
