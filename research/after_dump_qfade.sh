#!/bin/bash
while systemctl --user is-active -q hft-dumpfade2; do sleep 60; done
/home/abhishek/Projects/HFT/research/run_qfade.sh
