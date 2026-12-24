#!/bin/bash
# Opens the About panel three times and writes down what happens after each click. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
now() { perl -MTime::HiRes=time -MPOSIX=strftime -e '$t = time; printf "%s.%d\n", strftime("%H:%M:%S", gmtime $t), ($t - int $t) * 10'; }
state() { echo "$(now) in front: $($ui front) | windows: $($ui windows Beacon | awk '{ printf "%s layer %s %s; ", $1, $2, $3 }')"; }
say "start"; sw_vers | tr '\n' ' '; uname -m
echo "on Example_Network 02:00:00:00:00:01 -52 -92 1200 149 3 2 6" > /tmp/wifi.txt
open Beacon.app; sleep 5
for i in 1 2 3; do $ui press "Allow" "OK"; sleep 1.5; done
for round in 1 2 3; do
  say "round $round"
  [ $round = 2 ] && osascript -e 'tell application "Finder" to activate' && sleep 1
  menu_opens 1.2; choose Options 1.5; state
  [ $round = 1 ] && screen "submenu"
  at=$($ui center Beacon "About Beacon"); echo "$(now) click at ${at:-?}"; [ -n "$at" ] && $ui click $at
  (sleep 1; sample Beacon 1 -file /tmp/s$round.txt >/dev/null 2>&1) &
  for i in $(seq 1 12); do state; sleep 0.25; done
  wait
  if ! $ui windows Beacon | awk '$2 < 20 { found = 1 } END { exit !found }'; then
    echo "no panel"; screen "round$round"
    awk '/com.apple.main-thread/{p=1} p' /tmp/s$round.txt 2>/dev/null | cut -c1-200 | awk 'NR == 1 || !/^    [0-9]/ { print; n++ } NR > 1 && /^    [0-9]/ { exit } n > 70 { exit }'
    for i in $(seq 1 20); do sleep 2; $ui windows Beacon | awk '$2 < 20 { found = 1 } END { exit !found }' && { echo "$(now) now it is there"; break; }; done; state
  else window "round$round"; fi
  $ui close Beacon; sleep 1; state
done
say "what AppKit says"
log show --last 4m --style compact --predicate 'process == "Beacon" AND (messageType == error OR messageType == fault OR eventMessage CONTAINS[c] "exception" OR eventMessage CONTAINS[c] "about")' 2>/dev/null | cut -c1-300 | awk '!seen[substr($0, 40, 140)]++' | head -n 40
news 30
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
ls ~/Library/Logs/DiagnosticReports 2>/dev/null | head
exit 0
