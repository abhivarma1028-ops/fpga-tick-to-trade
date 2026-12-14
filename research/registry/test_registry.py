#!/usr/bin/env python3
"""test_registry.py -- the three tests from the research-library paper, adapted:
  1. schema test: 50 valid and 50 deliberately invalid proposals; the validator
     must accept every valid one and reject every invalid one;
  2. version-integrity test: 50 update cycles over 10 temporary hypotheses; each
     log has exactly the accepted updates, in order, nothing lost or duplicated,
     and status == the last entry; a retired record moves to archive/;
  3. the real store validates with 0 faults.
(The paper's "direction test" checks an LLM's judgement; there is no LLM in the
loop here, so it does not apply.)
    python3 research/registry/test_registry.py
"""
import copy
import os
import random
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import registry as R  # noqa: E402


def base(i=1):
    return {"id": f"H-{900 + i}", "title": "t", "thesis": "A falsifiable claim.", "category": "strategy",
            "conditions": "c", "retire_if": "r", "status": "under_review", "next": "",
            "log": [{"v": 1, "date": "2026-10-01", "status": "under_review", "trigger": "formed",
                     "evidence": "e", "source": "s"}]}


def schema_test(rng):
    ok_paths = [("under_review", "active"), ("under_review", "conditional"), ("under_review", "retired"),
                ("under_review", "under_review"), ("active", "under_review")]
    valid = []
    for k in range(50):
        r = base(k)
        a, b = ok_paths[k % len(ok_paths)]
        if a == "active":
            r = R.apply_update(r, "active", "confirmed", "e", "s", "2026-10-02")
        valid.append(R.apply_update(r, b, "x", "e", "s", "2026-10-03"))
    breakers = [
        lambda r: r.pop("thesis"),
        lambda r: r.update(status="maybe"),
        lambda r: r.update(category="vibes"),
        lambda r: r.update(thesis="x" * 201),
        lambda r: r.update(extra=1),
        lambda r: r["log"][-1].update(trigger=""),
        lambda r: r["log"][-1].update(v=7),
        lambda r: r["log"][-1].update(date="2026-13-40"),
        lambda r: r["log"][-1].update(date="2026-09-01"),                 # earlier than v1
        lambda r: r.update(status="conditional" if r["status"] != "conditional" else "active"),  # differs from the log
        lambda r: r.update(id="X-1"),
        lambda r: r.update(log=[]),
    ]
    invalid = []
    for k in range(50):
        r = copy.deepcopy(valid[k])
        if k < 12:
            breakers[k](r)
        elif k < 31:                                                        # forbidden transitions
            r = base(k)
            bad = [("under_review", "retired", "active"), ("active", "retired", None),
                   ("active", "conditional", None)][k % 3]
            if bad[0] == "active":
                r = R.apply_update(r, "active", "ok", "e", "s", "2026-10-02")
            r["log"].append({"v": len(r["log"]) + 1, "date": "2026-10-05", "status": bad[1],
                             "trigger": "x", "evidence": "e", "source": "s"})
            r["status"] = bad[1]
            if bad[2]:
                r["log"].append({"v": len(r["log"]) + 1, "date": "2026-10-06", "status": bad[2],
                                 "trigger": "x", "evidence": "e", "source": "s"})
                r["status"] = bad[2]
        else:
            breakers[rng.randrange(len(breakers))](r)
        invalid.append(r)
    for r in valid:
        R.validate(r)
    rejected = 0
    for r in invalid:
        try:
            R.validate(r)
        except R.RegistryError:
            rejected += 1
    assert rejected == 50, f"validator accepted {50 - rejected} invalid records"
    # apply_update must refuse a forbidden transition and leave the input untouched
    r = base()
    before = copy.deepcopy(r)
    try:
        R.apply_update(r, "active", "x", "e", "s", "2026-10-02")
        R.apply_update(R.apply_update(r, "active", "x", "e", "s"), "retired", "x", "e", "s")
        raise AssertionError("active -> retired was accepted")
    except R.RegistryError:
        pass
    assert r == before, "apply_update changed its input"
    print("PASS schema test: 50/50 valid accepted, 50/50 invalid rejected")


def integrity_test(rng):
    tmp = tempfile.mkdtemp()
    old = R.LIVE, R.ARCHIVE
    R.LIVE, R.ARCHIVE = os.path.join(tmp, "hypotheses"), os.path.join(tmp, "archive")
    try:
        accepted = {f"H-{900 + i}": 1 for i in range(10)}
        for i in range(10):
            R.create(base(i))
        day = 2
        for _ in range(50):
            rid = f"H-{900 + rng.randrange(10)}"
            cur = R.load_all()
            rec = next(r for r in cur if r["id"] == rid)
            choices = sorted(R.ALLOWED[rec["status"]] | {rec["status"]}) if rec["status"] != "retired" else []
            if not choices:
                continue
            st = rng.choice(choices)
            R.update(rid, st, "cycle", "e", "s", f"2026-11-{min(day, 28):02d}")
            accepted[rid] += 1
            day += 1 if rng.random() < 0.5 else 0
        recs = {r["id"]: r for r in R.load_all()}
        for rid, n in accepted.items():
            r = recs[rid]
            assert len(r["log"]) == n, f"{rid}: {len(r['log'])} log entries vs {n} accepted"
            assert [e["v"] for e in r["log"]] == list(range(1, n + 1))
            assert r["status"] == r["log"][-1]["status"]
            assert r["_dir"] == ("archive" if r["status"] == "retired" else "hypotheses"), f"{rid} in {r['_dir']}"
        assert not R.check_all(), R.check_all()
        print(f"PASS version-integrity test: {sum(accepted.values()) - 10} updates over 10 hypotheses, logs exact")
    finally:
        R.LIVE, R.ARCHIVE = old
        shutil.rmtree(tmp)


def store_test():
    recs = R.load_all()
    faults = R.check_all(recs)
    assert not faults, faults
    print(f"PASS store test: {len(recs)} records, 0 faults")


if __name__ == "__main__":
    rng = random.Random(7)
    schema_test(rng)
    integrity_test(rng)
    store_test()
