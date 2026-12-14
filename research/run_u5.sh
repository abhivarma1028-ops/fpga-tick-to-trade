#!/bin/bash
# pre-registration 5: wait for the VPIN TRAIN/VALID grid, then the candidate once on the 8 OOS days
while systemctl --user is-active -q hft-vpin; do sleep 60; done
/media/abhishek/4CD3-9B32/NASDAQ_DATA/scripts/tune_run_p.sh 3 fwd "12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026" U_vpin_w45h55 > ~/hft_research/u5.log 2>&1
