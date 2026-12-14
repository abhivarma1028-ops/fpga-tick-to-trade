#!/bin/bash
# kr260_deploy.sh APPDIR -- copy a PL app (made by build_kr260.tcl ... synth) to
# the KR260 and load it:  <app>.bit.bin + <app>.dtbo + shell.json ->
# /lib/firmware/xilinx/<app>/ , then xmutil unloadapp / loadapp <app>.
# Needs `ssh kr260` (key login) and passwordless sudo on the board.
set -e
D=${1:?usage: kr260_deploy.sh ~/IPs/projects/<proj>/app/<app>}
APP=$(basename "$D")
for f in "$APP.bit.bin" "$APP.dtbo" shell.json; do
  [ -f "$D/$f" ] || { echo "missing $D/$f"; exit 1; }
done
echo "[1/4] copying $APP to the board"
ssh kr260 "rm -rf /tmp/$APP && mkdir -p /tmp/$APP"
scp -q "$D/$APP.bit.bin" "$D/$APP.dtbo" "$D/shell.json" kr260:/tmp/$APP/
echo "[2/4] installing into /lib/firmware/xilinx/$APP"
ssh kr260 "sudo rm -rf /lib/firmware/xilinx/$APP && sudo mkdir -p /lib/firmware/xilinx/$APP && sudo cp /tmp/$APP/* /lib/firmware/xilinx/$APP/"
echo "[3/4] unloading the current app"
ssh kr260 "sudo xmutil unloadapp >/dev/null 2>&1 || true"
echo "[4/4] loading $APP"
ssh kr260 "sudo xmutil loadapp $APP && sudo xmutil listapps | grep -E 'Accelerator|$APP'"
