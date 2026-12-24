#!/bin/bash
# Pictures for the README: the menu, the menu in an outage, and the history window with sample data. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
type menu_picture > /dev/null || exit 1
sendpng() { echo "IMAGE $2 $(stat -f %z "$1")"; base64 -i "$1" | fold -w 6000 | sed "s/^/IMG:$2:/"; echo; }
shoot() { # the open menu with a little of the screen around it, and the menu alone
  local r id
  r=$($ui windows Beacon | awk '$2 > 90 { split($3, f, ","); print (f[1] > 14 ? f[1] - 14 : 0) "," 0 "," f[3] + 28 "," f[2] + f[4] + 16; exit }')
  id=$($ui windows Beacon | awk '$2 > 90 { print $1; exit }')
  echo "menu ${r:-not open} window ${id:-none}"
  [ -n "$r" ] && screencapture -x "-R$r" "$out/$1.png" && sendpng "$out/$1.png" "$1"
  [ -n "$id" ] && screencapture -x -o -l "$id" "$out/$1-alone.png" && sendpng "$out/$1-alone.png" "$1-alone"
}

say "the screen"; sw_vers
swiftc try/screen.swift -o /tmp/screen && /tmp/screen; sleep 3
mkdir -p "$data"; python3 try/calm.py "$data"; wc -l "$data"/*

say "start"
echo "on Example_Network 02:00:00:00:00:01 -53 -92 1200 149 3 2 6" > /tmp/wifi.txt
open Beacon.app; sleep 4
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1.5; done
menu_opens 1; choose "History…" 3; choose "Last day" 3
id=$($ui windows Beacon | awk '$2 < 20 { split($3, f, ","); print f[3] * f[4], $1 }' | sort -rn | head -n 1 | awk '{ print $2 }')
[ -n "$id" ] && screencapture -x -o -l "$id" "$out/history.png" && sendpng "$out/history.png" history
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 3
[ -n "$id" ] && screencapture -x -o -l "$id" "$out/history-night.png" && sendpng "$out/history-night.png" history-night
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 2
$ui key 13 cmd; sleep 12
menu_opens 5; shoot menu; screen everything; escape
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 2
menu_opens 5; shoot menu-night; escape
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 1
echo "on Example_Network 02:00:00:00:00:01 -52 -60 1200 149 3 2 6" > /tmp/wifi.txt; sleep 14
menu_opens 3; shoot menu-noisy; escape
echo "on Example_Network 02:00:00:00:00:01 -53 -92 1200 149 3 2 6" > /tmp/wifi.txt

say "the internet goes away behind the router"
eval "$(grep '^echo "block drop' try/look.sh)"
sudo pfctl -f /tmp/pf.conf 2>&1 | tail -n 1; sudo pfctl -e 2>&1 | tail -n 1
sleep 55
menu_opens 5; shoot menu-outage; escape
sudo pfctl -d 2>&1 | tail -n 1
news 60
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
exit 0
