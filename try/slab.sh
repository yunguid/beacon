#!/bin/bash
# What stays in memory after speed tests, in the version before (../old) and in this one? Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
mb() { footprint "$1" 2>/dev/null | grep -m1 -oE "Footprint: [0-9.]+ [KMG]B" | awk '{ v = $2; if ($3 ~ /KB/) v /= 1024; if ($3 ~ /GB/) v *= 1024; printf "%.1f", v }'; }
sw_vers -productVersion
mkdir -p "$data"; python3 try/calm.py "$data"
for round in 1 2; do for which in old new; do
  app=$([ $which = old ] && echo ../old/Beacon.app || echo Beacon.app)
  open "$app" --args --no-window; sleep 5
  for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1; done
  sleep 10; pid=$(pgrep -x Beacon); echo "SLAB $which round $round: start $(mb "$pid") MB"
  for test in 1 2; do
    menu_opens 1.5 > /dev/null; at=$($ui center Beacon "Run speed test"); [ -n "$at" ] && $ui click $at; sleep 8; escape 0.5
    a=$(mb "$pid"); sleep 25; b=$(mb "$pid"); sleep 32; c=$(mb "$pid")
    echo "SLAB $which round $round: test $test, 8 s later $a MB, 33 s later $b MB, 65 s later $c MB"
  done
  grep -h "speedtest\] ok" "$log" | tail -n 2 | cut -c1-140
  pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon
done; done
exit 0
