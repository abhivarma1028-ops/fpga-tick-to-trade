# Hypothesis registry

Every research idea in this project as a versioned record: a falsifiable thesis,
the conditions it was tested under, the result that would retire it (written
before the test), its status, and an append-only log of every change with the
evidence and the file it came from. The book's **Research ledger** page
(`docs/portfolio/build.py` → `ledger.html`) is generated from these files, and
the build refuses a registry with a fault.

    hypotheses/H-NNN.json   active, conditional, under_review
    archive/H-NNN.json      retired (kept, never deleted)
    registry.py             validator + update/briefing CLI
    test_registry.py        schema / version-integrity / store tests (in run_full_regression.sh)
    seed.py                 the first fill (2026-10-09); never rerun to change a record

Statuses: `active` (supported so far), `under_review` (a test is running or
pending), `conditional` (holds only within named limits), `retired`.
Allowed moves: new → active | under_review; active → under_review;
under_review → active | conditional | retired; conditional → active | retired.
A same-status entry records new evidence. Retirement always passes a review.

Change a record only through the CLI, so the transition is checked and the log
appended:

    python3 research/registry/registry.py update H-021 retired \
        "VPIN gate adds nothing on VALID" "v_w45h55 +x / -y vs base +29.0k / +4.2k" \
        "NASDAQ_DATA/pnl/tune/v_w45h55"
    python3 research/registry/registry.py briefing     # what is open, newest first
    python3 research/registry/registry.py validate

New hypothesis: write the record (status and log v1 consistent) and call
`registry.create(rec)`. After any change, rebuild and republish the book
(docs/portfolio/README.md).
