#!/bin/bash
# The history is in the Dock. Does the command bring it back? Without and with the last fix. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
has_window() { $ui windows Beacon | awk '$2 < 20 { found = 1 } END { exit !found }'; }
wait_window() { local i; for i in 1 2 3 4 5 6 7 8; do has_window && return 0; sleep 0.4; done; return 1; }
state() { echo "$1: in front: $($ui front) | $($ui apps | grep -i beacon) | windows: $($ui windows Beacon | awk '{ printf "%s layer %s %s; ", $1, $2, $3 }')"; }
echo "on Example_Network 02:00:00:00:00:01 -52 -92 1200 149 3 2 6" > /tmp/wifi.txt
for which in old new; do
  say "$which"; sw_vers | tr '\n' ' '; uname -m
  rm -f /tmp/err.txt; open --stderr /tmp/err.txt /tmp/$which/Beacon.app; sleep 5
  for i in 1 2 3; do $ui press "Allow" "OK"; sleep 1.2; done
  good=0; bad=0
  for round in 1 2 3 4 5 6; do
    menu_opens 1 >/dev/null; choose "History…" 0.6 >/dev/null; wait_window || state "round $round: did not open"
    sleep 1; $ui minimize Beacon; sleep 2; state "round $round, in the Dock"
    menu_opens 1 >/dev/null; choose "History…" 0.6 >/dev/null; sleep 1.2
    if has_window; then good=$((good + 1)); else bad=$((bad + 1)); state "round $round, MISS"; [ $bad = 1 ] && screen "miss-$which"; fi
    $ui close Beacon >/dev/null; sleep 1
    menu_opens 1 >/dev/null; escape
  done
  echo "RESULT $which: came back $good, missed $bad"
  grep TRY /tmp/err.txt | cut -c12-200 | tail -n 40
  pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
done
exit 0
