#!/bin/bash
# Opens the About panel and the history window many times, as fast as in the first trial. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
has_window() { $ui windows Beacon | awk '$2 < 20 { found = 1 } END { exit !found }'; }
wait_window() { local i; for i in 1 2 3 4 5 6 7 8; do has_window && return 0; sleep 0.4; done; return 1; }
miss() { echo "MISS $1 $(date -u +%T) in front: $($ui front) | $($ui apps | grep -i beacon) | windows: $($ui windows Beacon | awk '{ printf "%s layer %s %s; ", $1, $2, $3 }')"; tail -n 4 /tmp/err.txt; screen "miss-$1"; }
say "start"; sw_vers | tr '\n' ' '; uname -m
echo "on Example_Network 02:00:00:00:00:01 -83 -92 26 44 3 2 6" > /tmp/wifi.txt
open --stderr /tmp/err.txt Beacon.app; sleep 5
for i in 1 2 3; do $ui press "Allow" "OK"; sleep 1.5; done
good=0; bad=0
for round in $(seq 1 14); do
  menu_opens 1 >/dev/null; choose Options 1.5 >/dev/null; choose "About Beacon" 0.4 >/dev/null
  if wait_window; then good=$((good + 1)); else bad=$((bad + 1)); miss "about$round"; escape; fi
  $ui close Beacon >/dev/null; sleep 0.7
done
echo "About panel: opened $good, missed $bad"
good=0; bad=0
for round in $(seq 1 8); do
  menu_opens 1 >/dev/null; choose "History…" 0.4 >/dev/null
  if wait_window; then good=$((good + 1)); else bad=$((bad + 1)); miss "history$round"; escape; fi
  if [ $((round % 2)) = 0 ]; then $ui key 13 cmd; else $ui close Beacon >/dev/null; fi; sleep 0.8
  has_window && { echo "still open after round $round"; $ui close Beacon >/dev/null; sleep 0.5; }
done
echo "History window: opened $good, missed $bad"
say "what the app wrote"; grep TRY /tmp/err.txt | cut -c12-260 | head -n 120
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
exit 0
