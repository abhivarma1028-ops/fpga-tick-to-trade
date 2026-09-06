#!/usr/bin/env bash
# Regenerate data/aapl_real_slice.bin (gitignored, never committed — see .gitignore)
# from AMD/NASDAQ's public ITCH 5.0 sample archive.
#
# The full day file is 3.5+ GB compressed / ~8 GB raw, but messages are stored
# chronologically and AAPL is one of the most active tickers, so we only need
# to stream-decompress the first slice of the file — not download it in full.
#
# Usage: ./fetch_real_itch_sample.sh [SYMBOL] [MAX_MSGS] [RAW_CAP_BYTES] [DATE]
#   DATE is MMDDYYYY matching NASDAQ's own filename convention, e.g. 12302019.
#   See fetch_multi_regime_samples.sh for fetching several dates at once (used
#   for multi-regime test coverage -- one hardcoded day can't validate
#   strategy behavior across different real market conditions).
set -euo pipefail
cd "$(dirname "$0")"

SYMBOL="${1:-AAPL}"
MAX_MSGS="${2:-20000}"
RAW_CAP="${3:-500000000}"   # 500MB of decompressed stream is plenty for a liquid ticker
DATE="${4:-12302019}"
SRC_URL="https://emi.nasdaq.com/ITCH/Nasdaq%20ITCH/${DATE}.NASDAQ_ITCH50.gz"
TMP_RAW="$(mktemp)"

echo "Streaming ${SRC_URL} and capping decompressed output at ${RAW_CAP} bytes..."
# `head -c` intentionally closes its input once it has enough bytes -- under
# `set -o pipefail` that SIGPIPEs curl/gunzip and fails the whole pipeline
# even though the truncation is exactly the desired behavior (it's how this
# script avoids downloading the full multi-GB file). `|| true` accepts that
# expected pipe closure instead of aborting the script.
curl -s --max-time 300 "$SRC_URL" | gunzip -c 2>/dev/null | head -c "$RAW_CAP" > "$TMP_RAW" || true

# Preserve the original, unsuffixed filename for the original default date
# (12302019) -- data/aapl_real_slice.bin already exists on disk and
# sim/tb_itch_parser.py's REAL_SLICE_PATH hardcodes exactly that name, so
# changing it here would silently break that existing test. Any OTHER date
# (multi-regime fetches) gets its own date-suffixed file instead.
if [ "$DATE" = "12302019" ]; then
    OUT="${SYMBOL,,}_real_slice.bin"
else
    OUT="${SYMBOL,,}_real_slice_${DATE}.bin"
fi
python3 carve_itch_slice.py --input "$TMP_RAW" --symbol "$SYMBOL" \
  --max-msgs "$MAX_MSGS" --output "$OUT"

rm -f "$TMP_RAW"
echo "Wrote $(pwd)/$OUT"
