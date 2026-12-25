#!/bin/bash
# What does the open window cost, in memory and processor time, and does it all come back? Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh
seconds() { ps -o time= -p "$pid" | awk -F: '{ s = 0; for (i = 1; i <= NF; i++) s = s * 60 + $i; printf "%.2f", s }'; }
mb() { awk '{ v = $2; if ($3 ~ /KB/) v /= 1024; if ($3 ~ /GB/) v *= 1024; printf "%.1f", v }'; }
step() { # NAME SECONDS: waits, then the largest and the last footprint of that time, and the processor time
  local from to n=$(wc -l < /tmp/mem.txt) t0=$(date +%s); from=$(seconds); sleep "$2"; to=$(seconds)
  tail -n +"$((n + 1))" /tmp/mem.txt | awk -v name="$1" -v cpu="$(echo "$to - $from" | bc)" -v secs="$(( $(date +%s) - t0 ))" \
    '{ if ($1 > m) m = $1; l = $1 } END { printf "MEM %-44s largest %6.1f MB, last %6.1f MB, processor %5.2f s in %d s = %.2f%%\n", name, m, l, cpu, secs, 100 * cpu / secs }'
}
parts() { echo "PARTS $1"; footprint "$pid" 2>/dev/null | sed -n 1,30p | cut -c1-120 | sed 's/^/PARTS   /'; }
sw_vers -productVersion
mkdir -p "$data"; python3 try/history.py "$data"
swiftc -O try/cover.swift -o /tmp/cover
open Beacon.app; sleep 5
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1; done
pid=$(pgrep -x Beacon)
: > /tmp/mem.txt
(while kill -0 "$pid" 2>/dev/null; do footprint "$pid" 2>/dev/null | grep -m1 -oE "Footprint: [0-9.]+ [KMG]B" | mb >> /tmp/mem.txt; echo >> /tmp/mem.txt; sleep 0.5; done &)
step "after the start" 20; window open; parts "window open"
step "window open and visible" 120
(/tmp/cover 100 &); step "another window comes in front" 10; step "covered" 80; step "uncovered again" 15
for i in 1 2 3 4 5; do menu_opens 1.5 > /dev/null; escape 0.5; done; step "after five openings of the menu" 5
for i in $(seq 1 30); do $ui resize Beacon 60 60 $((500 + i * 14)) $((430 + i * 9)); done; step "after thirty changes of size" 5; parts "after the changes of size"
$ui center Beacon "Last week"; choose "Last week" 1; step "last week" 30; window week
$ui minimize Beacon; step "in the Dock" 15; open Beacon.app; step "back from the Dock" 10
pmset displaysleepnow; step "display off" 25; caffeinate -u -t 3; step "display on" 20; parts "after the display came back"
choose "Run speed test" 1; step "speed test" 25
$ui close Beacon; step "window closed" 10; step "still closed" 120; parts "window closed"
for i in $(seq 1 10); do open Beacon.app; sleep 1.5; $ui close Beacon > /dev/null; sleep 0.7; done; step "after ten times open and close" 20
leaks "$pid" 2>&1 | grep -E "leaks for"
news 20
pkill -TERM -x Beacon; sleep 2; pgrep -l Beacon || echo "Beacon has ended"
exit 0
