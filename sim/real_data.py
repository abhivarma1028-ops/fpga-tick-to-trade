"""Real NASDAQ AAPL test data, in one place.

  complete slices  data/aapl_book_<MMDDYYYY>.bin       first 20k AAPL messages of a day,
                                                       ALL message types (A F E C X D U P ...)
  complete days    data/aapl_book_full_<MMDDYYYY>.bin  the whole trading day
  legacy slices    data/aapl_real_slice_<date>.bin     A/D/E/X ONLY (carve_itch_slice.py
                                                       dropped F/U/C): not the real book --
                                                       kept only for tests that pin m2-era
                                                       behaviour to them

Accuracy tests use the complete ones (data/carve_itch_book.py, fetch_full_day.sh,
slice_book.py). New days are picked up automatically.
"""
import glob
import os
import re

DATA = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data")


def book_slices():
    """Complete-type 20k slices, sorted by date string."""
    return sorted(f for f in glob.glob(os.path.join(DATA, "aapl_book_*.bin"))
                  if re.search(r"aapl_book_\d{8}\.bin$", f) and os.path.getsize(f) > 0)


def book_slice(date):
    return os.path.join(DATA, f"aapl_book_{date}.bin")


def full_days():
    return sorted(glob.glob(os.path.join(DATA, "aapl_book_full_*.bin")))
