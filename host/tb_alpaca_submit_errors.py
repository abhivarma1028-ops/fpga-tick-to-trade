"""
Checks alpaca_bridge.py's handling of submit errors (deep review 2026-09-26,
finding 6): every order carries a unique client_order_id; only a definite
venue rejection (HTTP 4xx) rolls the tracked position back; an ambiguous
failure (timeout, dropped connection, 5xx) is resolved by looking the order up
by its client_order_id -- live -> position kept, 404 -> rolled back, lookup
also failing -> position kept and recorded as unconfirmed, later resolved by
reconcile_unconfirmed(). Fake trading client only: nothing is sent anywhere
and no credentials are read.

Standalone script (host/tb_*.py convention): python tb_alpaca_submit_errors.py
"""

import asyncio
import json
import types

import alpaca_bridge as ab
from alpaca.common.exceptions import APIError


def check(name, cond):
    print(f"[{'PASS' if cond else 'FAIL'}] {name}")
    if not cond:
        raise SystemExit(1)


def api_error(status):
    """A real alpaca-py APIError carrying an HTTP status, as the SDK raises it."""
    http = types.SimpleNamespace(response=types.SimpleNamespace(status_code=status), request=None)
    return APIError(json.dumps({"code": status, "message": f"http {status}"}), http)


class FakeClient:
    """submit_outcome: 'ok' | an exception to raise. The venue 'has' an order
    iff it was accepted -- set venue_has to model a submit that reached the
    venue but whose response was lost."""

    def __init__(self, submit_outcome="ok", venue_has=False, lookup_error=None):
        self.submit_outcome, self.venue_has, self.lookup_error = submit_outcome, venue_has, lookup_error
        self.reqs, self.lookups = [], []

    def submit_order(self, req):
        self.reqs.append(req)
        if self.submit_outcome != "ok":
            raise self.submit_outcome
        return types.SimpleNamespace(id=f"venue-{len(self.reqs)}", status="accepted")

    def get_order_by_client_id(self, coid):
        self.lookups.append(coid)
        if self.lookup_error is not None:
            raise self.lookup_error
        if self.venue_has:
            return types.SimpleNamespace(id="venue-late", status="filled", client_order_id=coid)
        raise api_error(404)


def bridge(client):
    b = ab.AlpacaBridge(paper=True, dry_run=True)
    b.dry_run = False
    b.client = client
    return b


def dec(action=0):
    return ab.Decision(action=action, price_ticks=int(60_000 * ab.TICKS_PER_USD), size=100)


QTY = ab.CryptoRiskConfig().qty_per_lot


def test_client_order_ids():
    b = bridge(FakeClient())
    b.cfg.max_orders_per_sec = 100
    for i in range(3):
        b.send_decision_sync(dec(i % 2), rate_key="k")
    asyncio.run(b.send_decision(dec(0)))
    ids = [r.client_order_id for r in b.client.reqs]
    check("every order carries a client_order_id, all unique (sync + async)",
          len(ids) == 4 and len(set(ids)) == 4 and all(i.startswith(f"hft-{b._session}-") for i in ids))
    other = ab.AlpacaBridge(paper=True, dry_run=True)
    check("a second bridge instance uses a different session tag", other._session != b._session)


def test_definite_reject_rolls_back():
    b = bridge(FakeClient(submit_outcome=api_error(422)))
    ok, why = b.send_decision_sync(dec(0), rate_key="k")
    check("HTTP 422 (venue refused) -> not accepted, position rolled back, no lookup",
          not ok and "rejected" in why and b._position_qty == 0 and b._sent == 0 and not b.client.lookups)


def test_timeout_but_order_live_keeps_position():
    b = bridge(FakeClient(submit_outcome=TimeoutError("read timed out"), venue_has=True))
    ok, why = b.send_decision_sync(dec(0), rate_key="k")
    check("timeout after the venue accepted -> looked up by client_order_id, found, position KEPT",
          ok and "recovered" in why and abs(b._position_qty - QTY) < 1e-12 and b._sent == 1
          and b.client.lookups == [b.client.reqs[0].client_order_id] and b.stats()["recovered"] == 1)


def test_5xx_order_absent_rolls_back():
    b = bridge(FakeClient(submit_outcome=api_error(503), venue_has=False))
    ok, why = b.send_decision_sync(dec(1), rate_key="k")
    check("HTTP 503, lookup says 404 (never arrived) -> rolled back",
          not ok and "not sent" in why and b._position_qty == 0 and b._sent == 0)


def test_lookup_fails_unconfirmed_then_reconcile():
    c = FakeClient(submit_outcome=ConnectionError("reset by peer"), venue_has=True,
                   lookup_error=ConnectionError("still down"))
    b = bridge(c)
    ok, why = b.send_decision_sync(dec(0), rate_key="k")
    check("connection error AND lookup fails -> position kept (conservative), recorded unconfirmed",
          ok and "unconfirmed" in why and abs(b._position_qty - QTY) < 1e-12 and b.stats()["unconfirmed"] == 1)
    r = b.reconcile_unconfirmed()
    check("reconcile while the API is still down -> stays unconfirmed",
          r == {"confirmed": 0, "rolled_back": 0, "still_unknown": 1} and b.stats()["unconfirmed"] == 1)
    c.lookup_error = None                         # API back; order was live
    r = b.reconcile_unconfirmed()
    check("reconcile, order found -> confirmed, position stays",
          r["confirmed"] == 1 and b.stats()["unconfirmed"] == 0 and abs(b._position_qty - QTY) < 1e-12)
    # a second one that turns out never to have arrived
    c.submit_outcome, c.lookup_error, c.venue_has = TimeoutError("t/o"), ConnectionError("down"), False
    b._order_times.clear()
    b.send_decision_sync(dec(0), rate_key="k")
    check("second ambiguous order also kept while unknown", abs(b._position_qty - 2 * QTY) < 1e-12)
    c.lookup_error = None
    r = b.reconcile_unconfirmed()
    check("reconcile, lookup 404 -> that order rolled back, the confirmed one stays",
          r["rolled_back"] == 1 and abs(b._position_qty - QTY) < 1e-12 and b.stats()["unconfirmed"] == 0)


def test_auto_reconcile_on_next_send():
    c = FakeClient(submit_outcome=TimeoutError("t/o"), venue_has=False, lookup_error=ConnectionError("down"))
    b = bridge(c)
    b.cfg.max_orders_per_sec = 100
    b.send_decision_sync(dec(0), rate_key="k")                     # unconfirmed, kept
    c.submit_outcome, c.lookup_error = "ok", None                  # API healthy; that order never arrived
    b._last_reconcile = 0.0
    b.send_decision_sync(dec(0), rate_key="k")                     # next send reconciles first
    check("the next send reconciles on its own thread: phantom order rolled back, new one kept",
          b.stats()["unconfirmed"] == 0 and abs(b._position_qty - QTY) < 1e-12)


def test_async_path_ambiguous():
    b = bridge(FakeClient(submit_outcome=TimeoutError("t/o"), venue_has=True))
    ok = asyncio.run(b.send_decision(dec(0)))
    check("async path: timeout + order live -> accepted, position kept",
          ok and abs(b._position_qty - QTY) < 1e-12)


if __name__ == "__main__":
    test_client_order_ids()
    test_definite_reject_rolls_back()
    test_timeout_but_order_live_keeps_position()
    test_5xx_order_absent_rolls_back()
    test_lookup_fails_unconfirmed_then_reconcile()
    test_auto_reconcile_on_next_send()
    test_async_path_ambiguous()
    print("ALL PASS")
