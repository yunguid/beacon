#!/bin/bash
# What does a person see who opens Beacon, also when the menu bar is full? Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
near() { local x=$($ui item Beacon | awk '{print int($1)}'); area $1 "$((x - 150)),0,300,30"; }
bar() { grep -o 'menu_bar=\[[^]]*\]' "$log" | tail -n 1; }
say "start"; sw_vers -productVersion
mkdir -p "$data"; python3 try/calm.py "$data"
open Beacon.app; sleep 6
echo "in front: $($ui front)"; $ui windows Beacon
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1.5; done
sleep 8; window opened; screen desktop; bar
say "close the window, and open Beacon again"
$ui key 13 cmd; sleep 2; echo "in front: $($ui front)"; $ui windows Beacon
open Beacon.app; sleep 3; echo "in front: $($ui front)"; $ui windows Beacon; window again
say "the menu from the window"
$ui center Beacon "Menu"; choose "Menu" 2; $ui windows Beacon; screen menu-from-window; escape 1
say "the choices"
menu_opens 1; choose Options 1.5; menu_picture options
choose "Latency and health" 2; near numbers
menu_opens 1; choose Options 1.5; choose "Icon only" 2; near icon
say "without the Dock"
menu_opens 1; choose Options 1.5; choose "Show Beacon in the Dock" 2
$ui key 13 cmd; sleep 2; screen no-dock; echo "in front: $($ui front)"
open Beacon.app; sleep 3; screen dock-with-window; $ui windows Beacon
news 40
pkill -TERM -x Beacon; sleep 2; pgrep -l Beacon || echo "Beacon has ended"
defaults read io.github.yunguid.beacon; defaults delete io.github.yunguid.beacon showInDock
say "a full menu bar"
swiftc -O try/crowd.swift -o /tmp/crowd
(/tmp/crowd 60 > /tmp/crowd.txt 2>&1 &); sleep 5; cat /tmp/crowd.txt
open Beacon.app; sleep 20; screen crowd; bar; echo "item at $($ui item Beacon)"; $ui windows Beacon
window crowd-window
news 20
pkill -x crowd; sleep 12; window room-again; echo "item at $($ui item Beacon)"
pkill -TERM -x Beacon; sleep 1; pgrep -l Beacon || echo "Beacon has ended"
exit 0
