#!/bin/bash
# Uploads with several settings of the speed test and writes down what the interface really sent. For the trial only.
# upload.sh APP FOLDER ROUNDS PREFIX. It changes nothing on the Mac. Each round sends about 200 MB.
set -u
program=$1/Contents/MacOS/Beacon out=$2 rounds=$3 prefix=${4:-line}
[ -x "$program" ] || { echo "no app"; exit 1; }
mkdir -p "$out"
one() { # name, settings
  local name=$1; shift
  sleep 1; env BEACON_TRACE="$out/$prefix.$name.$round.txt" "$@" "$program" --speedtest > /dev/null 2>&1
}
for round in $(seq 1 "$rounds"); do
  one now BEACON_UP=12000000
  one more BEACON_UP=24000000
  one fast BEACON_UP=24000000 BEACON_GROWTH=4
  one eight BEACON_UP=24000000 BEACON_STREAMS=8
  one fast8 BEACON_UP=24000000 BEACON_GROWTH=4 BEACON_STREAMS=8
  one long BEACON_UP=${LONG:-100000000} BEACON_PATIENT=1
done
