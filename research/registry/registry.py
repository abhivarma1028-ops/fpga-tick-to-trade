#!/usr/bin/env python3
"""
registry.py -- the project's hypothesis registry: every idea we test, with its
status, the conditions it was formed under, what would retire it, and an
append-only log of every change and the evidence behind it.

After "How to Build a Research Library ... That Updates Every Hypothesis the Way
Hedge Funds Do" (Ruuj, 2026-10-04): a hypothesis is a versioned record, its
status moves only when the EVIDENCE changes, every transition is checked by
code against a fixed table, and nothing is ever overwritten or deleted.
Differences from that design, on purpose:
  * no nightly LLM review: our hypotheses change when a test finishes, so a
    person (or Claude, in a session) proposes the update and this code checks it;
  * a new, untested idea may start UNDER_REVIEW (the paper starts every record
    ACTIVE); ACTIVE means "supported by the evidence so far";
  * every log entry carries the evidence (numbers) and its source file.

Record (one JSON file per hypothesis; retired ones live in archive/):
  id          "H-001" ...
  title       short name
  thesis      one falsifiable sentence, <= 200 characters
  category    strategy | signal | fill-model | risk | market-structure | hardware | method
  conditions  the data / setting under which the thesis was formed and tested
  retire_if   the result that would retire it, written before the test
  status      active | under_review | conditional | retired  (== the last log entry)
  next        the next test, or ""
  log         [{v, date, status, trigger, evidence, source}], v = 1, 2, ...

Allowed transitions (status -> status), as the paper's Table II plus creation:
  (new)        -> active, under_review
  active       -> under_review
  under_review -> active, conditional, retired
  conditional  -> active, retired
Retirement always passes through a review first. A same-status entry is an
evidence update ("confirmed" / "conditions updated"), which is allowed.

    python3 research/registry/registry.py validate      # every record, exit 1 on a fault
    python3 research/registry/registry.py briefing      # what is open, newest first
    python3 research/registry/registry.py update H-021 retired "trigger" "evidence" "source" [YYYY-MM-DD]
"""
import json
import os
import sys
from datetime import date

HERE = os.path.dirname(os.path.abspath(__file__))
LIVE = os.path.join(HERE, "hypotheses")
ARCHIVE = os.path.join(HERE, "archive")

STATUSES = ("active", "under_review", "conditional", "retired")
CATEGORIES = ("strategy", "signal", "fill-model", "risk", "market-structure", "hardware", "method")
CREATE = {"active", "under_review"}
ALLOWED = {
    "active": {"under_review"},
    "under_review": {"active", "conditional", "retired"},
    "conditional": {"active", "retired"},
    "retired": set(),
}
FIELDS = ("id", "title", "thesis", "category", "conditions", "retire_if", "status", "next", "log")
LOG_FIELDS = ("v", "date", "status", "trigger", "evidence", "source")


class RegistryError(ValueError):
    pass


def transition_ok(old, new):
    """None = creation."""
    if new not in STATUSES:
        return False
    if old is None:
        return new in CREATE
    return new == old or new in ALLOWED[old]


def validate(rec):
    """Raise RegistryError on the first fault in one record."""
    def bad(msg):
        raise RegistryError(f"{rec.get('id', '?')}: {msg}")
    if not isinstance(rec, dict):
        raise RegistryError("record is not an object")
    for f in FIELDS:
        if f not in rec:
            bad(f"missing field {f!r}")
    extra = set(rec) - set(FIELDS)
    if extra:
        bad(f"unknown fields {sorted(extra)}")
    if not (isinstance(rec["id"], str) and rec["id"].startswith("H-") and rec["id"][2:].isdigit()):
        bad("id must be H-<number>")
    for f in ("title", "thesis", "conditions", "retire_if"):
        if not isinstance(rec[f], str) or not rec[f].strip():
            bad(f"{f} must be a non-empty string")
    if not isinstance(rec["next"], str):
        bad("next must be a string")
    if len(rec["thesis"]) > 200:
        bad(f"thesis is {len(rec['thesis'])} characters (max 200)")
    if rec["category"] not in CATEGORIES:
        bad(f"category {rec['category']!r} not in {CATEGORIES}")
    if rec["status"] not in STATUSES:
        bad(f"status {rec['status']!r} not in {STATUSES}")
    log = rec["log"]
    if not isinstance(log, list) or not log:
        bad("log must be a non-empty list")
    prev_status, prev_date = None, ""
    for k, e in enumerate(log):
        if not isinstance(e, dict) or set(e) != set(LOG_FIELDS):
            bad(f"log entry {k + 1} must have exactly {LOG_FIELDS}")
        if e["v"] != k + 1:
            bad(f"log entry {k + 1} has v={e['v']} (versions must be 1, 2, 3 ...)")
        try:
            date.fromisoformat(e["date"])
        except (TypeError, ValueError):
            bad(f"log v{e['v']}: date {e['date']!r} is not YYYY-MM-DD")
        if e["date"] < prev_date:
            bad(f"log v{e['v']}: date {e['date']} is before v{e['v'] - 1} ({prev_date})")
        for f in ("trigger", "evidence", "source"):
            if not isinstance(e[f], str) or not e[f].strip():
                bad(f"log v{e['v']}: {f} must be a non-empty string")
        if not transition_ok(prev_status, e["status"]):
            bad(f"log v{e['v']}: transition {prev_status or '(new)'} -> {e['status']} is not allowed")
        prev_status, prev_date = e["status"], e["date"]
    if rec["status"] != prev_status:
        bad(f"status {rec['status']!r} differs from the last log entry ({prev_status!r})")


def path_of(rid):
    for d in (LIVE, ARCHIVE):
        p = os.path.join(d, f"{rid}.json")
        if os.path.exists(p):
            return p
    return None


def load_all():
    recs = []
    for d in (LIVE, ARCHIVE):
        if not os.path.isdir(d):
            continue
        for f in sorted(os.listdir(d)):
            if f.endswith(".json"):
                r = json.load(open(os.path.join(d, f)))
                r["_dir"] = os.path.basename(d)
                recs.append(r)
    return recs


def check_all(recs=None):
    """Validate every record plus the store-level rules; return the list of faults."""
    recs = load_all() if recs is None else recs
    faults, seen = [], set()
    for r in recs:
        rr = {k: v for k, v in r.items() if not k.startswith("_")}
        try:
            validate(rr)
        except RegistryError as e:
            faults.append(str(e))
            continue
        if rr["id"] in seen:
            faults.append(f"{rr['id']}: duplicate id")
        seen.add(rr["id"])
        want = "archive" if rr["status"] == "retired" else "hypotheses"
        if r.get("_dir") and r["_dir"] != want:
            faults.append(f"{rr['id']}: status {rr['status']} must live in {want}/")
    return faults


def _write(rec):
    """Atomic write; the record moves to archive/ when it retires."""
    validate(rec)
    d = ARCHIVE if rec["status"] == "retired" else LIVE
    os.makedirs(d, exist_ok=True)
    dst = os.path.join(d, f"{rec['id']}.json")
    tmp = dst + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(rec, fh, indent=1, ensure_ascii=False)
        fh.write("\n")
    os.replace(tmp, dst)
    for other in (LIVE, ARCHIVE):
        p = os.path.join(other, f"{rec['id']}.json")
        if other != d and os.path.exists(p):
            os.remove(p)
    return dst


def apply_update(rec, status, trigger, evidence, source, day=None):
    """Return a NEW record with one log entry appended; the input is not changed.
    Raises RegistryError if the transition or the entry is not allowed."""
    day = day or date.today().isoformat()
    new = json.loads(json.dumps({k: v for k, v in rec.items() if not k.startswith("_")}))
    new["log"].append({"v": len(new["log"]) + 1, "date": day, "status": status,
                       "trigger": trigger, "evidence": evidence, "source": source})
    new["status"] = status
    validate(new)
    return new


def create(rec):
    if path_of(rec["id"]):
        raise RegistryError(f"{rec['id']} already exists")
    return _write(rec)


def update(rid, status, trigger, evidence, source, day=None):
    p = path_of(rid)
    if p is None:
        raise RegistryError(f"{rid} not found")
    return _write(apply_update(json.load(open(p)), status, trigger, evidence, source, day))


ORDER = {"under_review": 0, "conditional": 1, "active": 2, "retired": 3}


def briefing(recs=None):
    recs = load_all() if recs is None else recs
    open_ = sorted((r for r in recs if r["status"] != "retired"),
                   key=lambda r: (ORDER[r["status"]], r["log"][-1]["date"]), reverse=False)
    open_.sort(key=lambda r: (ORDER[r["status"]], [-ord(c) for c in r["log"][-1]["date"]]))
    out = [f"Hypothesis registry: {len(recs)} records, "
           + ", ".join(f"{sum(r['status'] == s for r in recs)} {s}" for s in STATUSES)]
    for r in open_:
        e = r["log"][-1]
        out.append(f"\n[{r['status'].upper()}] {r['id']} {r['title']}  (v{e['v']}, {e['date']})\n"
                   f"  thesis:   {r['thesis']}\n  latest:   {e['trigger']}\n  evidence: {e['evidence']}"
                   + (f"\n  next:     {r['next']}" if r["next"] else ""))
    return "\n".join(out)


def main(argv):
    if not argv or argv[0] == "validate":
        recs = load_all()
        faults = check_all(recs)
        for f in faults:
            print("FAULT", f)
        print(f"{len(recs)} records, {len(faults)} faults")
        return 1 if faults else 0
    if argv[0] == "briefing":
        print(briefing())
        return 0
    if argv[0] == "update" and len(argv) in (6, 7):
        print(update(*argv[1:]))
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
