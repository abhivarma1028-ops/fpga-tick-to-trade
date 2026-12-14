"""
Checks alpaca_bridge.py's time-in-force choice (deep review 2026-09-26,
finding 5): takers go out IOC (fill now or cancel -- never rest and fill later
at a stale price), makers GTC, anything else refused. Uses a fake trading
client that only records the requests -- nothing is sent anywhere, and no
credentials are needed or read.

Standalone script (host/tb_*.py convention), run with: python tb_alpaca_tif.py
"""

import asyncio
import types

import alpaca_bridge as ab
from alpaca.trading.enums import TimeInForce


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


class FakeClient:
    def __init__(self):
        self.reqs = []

    def submit_order(self, req):
        self.reqs.append(req)
        return types.SimpleNamespace(id=f"fake-{len(self.reqs)}", status="accepted")


def bridge():
    b = ab.AlpacaBridge(paper=True, dry_run=True)   # constructs with no network/credentials
    b.dry_run = False                                # ...then route to the fake client
    b.client = FakeClient()
    return b


def dec(action=0):
    return ab.Decision(action=action, price_ticks=int(60_000 * ab.TICKS_PER_USD), size=100)


def test_sync_path():
    b = bridge()
    ok1, _ = b.send_decision_sync(dec(0), rate_key="taker")                 # default
    ok2, _ = b.send_decision_sync(dec(1), rate_key="maker", tif="gtc")
    ok3, why = b.send_decision_sync(dec(0), rate_key="x", tif="day")
    tifs = [r.time_in_force for r in b.client.reqs]
    check("default (taker) order is IOC", ok1 and tifs[0] == TimeInForce.IOC)
    check("maker order with tif='gtc' is GTC", ok2 and tifs[1] == TimeInForce.GTC)
    check("unsupported tif refused, nothing sent", not ok3 and "unsupported" in why and len(tifs) == 2)


def test_async_path():
    b = bridge()
    ok = asyncio.run(b.send_decision(dec(0)))
    check("async (taker) path is IOC", ok and b.client.reqs[0].time_in_force == TimeInForce.IOC)


if __name__ == "__main__":
    test_sync_path()
    test_async_path()
    print("ALL PASS")
