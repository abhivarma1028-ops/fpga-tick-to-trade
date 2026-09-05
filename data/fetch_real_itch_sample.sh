#!/usr/bin/env bash
# Regenerate data/aapl_real_slice.bin (gitignored, never committed — see .gitignore)
# from AMD/NASDAQ's public ITCH 5.0 sample archive.
#
# The full day file is 3.5+ GB compressed / ~8 GB raw, but messages are stored
# chronologically and AAPL is one of the most active tickers, so we only need
# to stream-decompress the first slice of the file — not download it in full.
#
# Usage: ./fetch_real_itch_sample.sh [SYMBOL] [MAX_MSGS] [RAW_CAP_BYTES]
set -euo pipefail
cd "$(dirname "$0")"

SYMBOL="${1:-AAPL}"
MAX_MSGS="${2:-20000}"
RAW_CAP="${3:-500000000}"   # 500MB of decompressed stream is plenty for a liquid ticker
SRC_URL="https://emi.nasdaq.com/ITCH/Nasdaq%20ITCH/12302019.NASDAQ_ITCH50.gz"
TMP_RAW="$(mktemp)"

echo "Streaming ${SRC_URL} and capping decompressed output at ${RAW_CAP} bytes..."
curl -s --max-time 300 "$SRC_URL" | gunzip -c 2>/dev/null | head -c "$RAW_CAP" > "$TMP_RAW"

OUT="${SYMBOL,,}_real_slice.bin"
python3 carve_itch_slice.py --input "$TMP_RAW" --symbol "$SYMBOL" \
  --max-msgs "$MAX_MSGS" --output "$OUT"

rm -f "$TMP_RAW"
echo "Wrote $(pwd)/$OUT"
