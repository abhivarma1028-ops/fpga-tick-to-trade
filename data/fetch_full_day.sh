#!/usr/bin/env bash
# Fetch a COMPLETE trading day's ITCH file (not the ~20k-message excerpt
# fetch_real_itch_sample.sh pulls) and carve out every AAPL message from the
# whole session.
#
# Why this exists: the archive throttles per-connection, not per-link --
# measured 2026-09-07: a single connection got ~0.73MB/s, three concurrent
# byte-range connections on the SAME file got ~2.5MB/s aggregate (~3.4x).
# A full compressed day is ~3.5GB (confirmed via Content-Length), so plain
# single-connection download is ~80min/date; range-parallel gets that to
# ~20-25min/date. `accept-ranges: bytes` is present on these files (verified).
#
# Usage: ./fetch_full_day.sh DATE [CONNECTIONS]
#   DATE is MMDDYYYY, e.g. 12302019. CONNECTIONS defaults to 4.
set -euo pipefail
cd "$(dirname "$0")"

DATE="${1:?usage: fetch_full_day.sh MMDDYYYY [connections]}"
CONNS="${2:-4}"
SYMBOL="AAPL"

case "$DATE" in
    10182019) SRC_NAME="S101819-v50.txt.gz" ;;
    07132021) SRC_NAME="S071321-v50.txt.gz" ;;
    11282025) SRC_NAME="S112825-v50.txt.gz" ;;
    12082025) SRC_NAME="S120825-v50.txt.gz" ;;
    12092025) SRC_NAME="S120925-v50.txt.gz" ;;
    12102025) SRC_NAME="S121025-v50.txt.gz" ;;
    12112025) SRC_NAME="S121125-v50.txt.gz" ;;
    12122025) SRC_NAME="S121225-v50.txt.gz" ;;
    06122026) SRC_NAME="S061226-v50.txt.gz" ;;
    08132021) SRC_NAME="S081321-v50.txt.gz" ;;
    05152026) SRC_NAME="itch50_05_15.gz" ;;        # posted 2026-06-09; day assumed 2026-05-15
    05182026) SRC_NAME="itch50_05_18.gz" ;;        # posted 2026-06-09; day assumed 2026-05-18
    *)        SRC_NAME="${DATE}.NASDAQ_ITCH50.gz" ;;
esac
SRC_URL="https://emi.nasdaq.com/ITCH/Nasdaq%20ITCH/${SRC_NAME}"
# Resolve once and pin it: the VM's NAT DNS drops lookups intermittently, and a
# failed lookup (curl exit 6) used to burn a retry instantly (2026-09-26).
SRV_IP=$(getent hosts emi.nasdaq.com | awk '{print $1; exit}')
RESOLVE=${SRV_IP:+--resolve emi.nasdaq.com:443:$SRV_IP}

echo "[$DATE] HEAD ${SRC_URL}"
SIZE=$(curl -sI --retry 5 --max-time 30 "$SRC_URL" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-length"{print $2}')
if [ -z "${SIZE:-}" ]; then
    echo "[$DATE] FAILED: no content-length (server didn't respond as expected)"
    exit 1
fi
echo "[$DATE] full file size: ${SIZE} bytes ($(( SIZE / 1000000 )) MB compressed)"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

CHUNK=$(( (SIZE + CONNS - 1) / CONNS ))
PIDS=()
for i in $(seq 0 $((CONNS - 1))); do
    START=$(( i * CHUNK ))
    END=$(( START + CHUNK - 1 ))
    if [ "$END" -ge "$SIZE" ]; then END=$(( SIZE - 1 )); fi
    if [ "$START" -ge "$SIZE" ]; then continue; fi
    (
        # RESUME on retry: request only the bytes not yet received and append
        # (restarting a 1 GB chunk from zero on every stall wasted most of a
        # two-stream run on 2026-09-26). A stalled connection (< 100 KB/s for
        # 60 s) is dropped and resumed rather than left idle for 30 minutes.
        : > "$WORKDIR/part_$i"
        for attempt in $(seq 1 40); do
            HAVE=$(stat -c%s "$WORKDIR/part_$i")
            if [ "$((START + HAVE))" -gt "$END" ]; then exit 0; fi
            if curl -sf $RESOLVE --max-time 1800 --speed-limit 100000 --speed-time 60 \
                   -r "$((START + HAVE))-${END}" "$SRC_URL" >> "$WORKDIR/part_$i"; then
                exit 0
            fi
            echo "[$DATE] chunk $i attempt $attempt failed, retrying..." >&2
            sleep 20
        done
        echo "[$DATE] chunk $i FAILED after 40 attempts" >&2
        exit 1
    ) &
    PIDS+=($!)
done

FAILED=0
for pid in "${PIDS[@]}"; do
    wait "$pid" || FAILED=1
done
if [ "$FAILED" -ne 0 ]; then
    echo "[$DATE] FAILED: one or more chunks did not download"
    exit 1
fi

mkdir -p raw
# RAW_DIR: where the archive lands (default ./raw; the external SSD's
# NASDAQ_DATA/raw holds the full-day archives since 2026-09-28)
mkdir -p "${RAW_DIR:-raw}"
GZ_OUT="${RAW_DIR:-raw}/${SRC_NAME}"          # kept: re-carving must not need another 4 GB download
: > "$GZ_OUT"
for i in $(seq 0 $((CONNS - 1))); do
    if [ -f "$WORKDIR/part_$i" ]; then
        cat "$WORKDIR/part_$i" >> "$GZ_OUT"
    fi
done

GOT=$(stat -c%s "$GZ_OUT")
if [ "$GOT" -ne "$SIZE" ]; then
    echo "[$DATE] FAILED: reassembled size $GOT != expected $SIZE"
    exit 1
fi
# CARVE=0: stop here and keep the archive (carve_itch_multi.py carves many
# symbols from it in one pass)
if [ "${CARVE:-1}" = "0" ]; then echo "[$DATE] reassembled ${GOT} bytes OK -> $GZ_OUT (CARVE=0)"; exit 0; fi
echo "[$DATE] reassembled ${GOT} bytes OK, carving full-day ${SYMBOL} slice..."

# carve_itch_book.py, not carve_itch_slice.py: the latter drops F/U/C and so
# does not reproduce the symbol's real book (see carve_itch_book.py's header)
OUT="${SYMBOL,,}_book_full_${DATE}.bin"
python3 carve_itch_book.py --input "$GZ_OUT" --symbol "$SYMBOL" --output "$OUT" \
    --stats "rate_stats_${DATE}.json"
# KEEP_RAW=0: delete the 4-6 GB archive once carved (the carve + stats are kept)
if [ "${KEEP_RAW:-1}" = "0" ]; then rm -f "$GZ_OUT"; echo "[$DATE] raw archive deleted (KEEP_RAW=0)"; fi

echo "[$DATE] DONE -> $(pwd)/$OUT ($(stat -c%s "$OUT") bytes)"
