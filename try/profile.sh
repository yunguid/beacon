#!/bin/bash
# Shows where the running app and the slow tests spend the time of the processor. Temporary.
sw_vers; sysctl -n machdep.cpu.brand_string hw.ncpu
if [ "$1" = app ]; then
  open Beacon.app; sleep 330; pid=$(pgrep -x Beacon)
  ps -o cputime=,etime= -p "$pid" | sed 's/^/PS before /'
  sample "$pid" 150 1 -mayDie -file /tmp/app.txt > /dev/null
  ps -o cputime=,etime= -p "$pid" | sed 's/^/PS after /'
  echo "=== the app, 150 s from second 330"; python3 try/heavy.py /tmp/app.txt 1
  grep heartbeat "$HOME/Library/Logs/Beacon/Beacon.log" | tail -n 3
  pkill -TERM -x Beacon
else
  for suite in ProbeRhythmTests ConnectionWatchTests; do
    swift test --skip-build --no-parallel --filter "$suite" > "/tmp/$suite.log" 2>&1 & job=$!
    sleep 25; pid=$(pgrep -f 'swiftpm-testing-helper|xctest' | tail -n 1); ps -o pid=,command= -p "$pid" | cut -c1-200
    sample "$pid" 25 1 -mayDie -file "/tmp/$suite.txt" > /dev/null
    echo "=== $suite"; python3 try/heavy.py "/tmp/$suite.txt" 2
    wait $job; tail -n 2 "/tmp/$suite.log"
  done
fi
exit 0
