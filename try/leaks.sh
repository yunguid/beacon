#!/bin/bash
# Finds out where leaked memory on macOS 26 comes from. Temporary.
ui=/tmp/ui
count() { echo "LEAKS $(date -u +%T) $1: $(leaks "$pid" 2>&1 | grep -E "leaks for" | sed 's/.*: //')"; }
sw_vers
open --env MallocStackLogging=1 Beacon.app; sleep 15
pid=$(pgrep -x Beacon); echo "pid $pid"
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1; done
count "15 s after the start"
for i in 1 2 3; do sleep 60; count "menu closed, minute $i"; done
for i in 1 2 3 4 5 6; do
  at=$($ui item Beacon); [ -n "$at" ] && $ui click $at; sleep 2; $ui key 53; sleep 1
done
count "after six openings of the menu"
sleep 60; count "one more minute with a closed menu"
leaks "$pid" > /tmp/leaks.txt 2>&1
echo "=== the stacks"; grep -n -E "^STACK OF|^Process|leaks for|^    [0-9]+ \(|ROOT LEAK" /tmp/leaks.txt | cut -c1-260 | head -n 60
echo "=== the whole report, first 500 lines"; head -n 500 /tmp/leaks.txt | cut -c1-260
pkill -TERM -x Beacon; sleep 3
exit 0
