#!/bin/bash
# Beacon with a pretended Wi-Fi radio, the speed test row, the About panel and which app is in front. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
front() { echo "in front, $1: $($ui front)"; }
wifi() { echo "$*" > /tmp/wifi.txt; echo "radio $(date -u +%T): $*"; }
say "rows"; sw_vers | tr '\n' ' '; swiftc -O try/rows.swift -o /tmp/rows && /tmp/rows

say "start with a strong signal"
wifi on Example_Network 02:00:00:00:00:01 -48 -93 866 44 3 2 6
open Beacon.app; sleep 6
for i in 1 2; do $ui press "Allow" "OK"; sleep 1.5; done
sleep 12; menu_opens 3; menu_picture wifi-strong; escape
say "a weak signal"
wifi on Example_Network 02:00:00:00:00:01 -83 -92 26 44 3 2 6
sleep 25; menu_opens 3; menu_picture wifi-weak; escape
say "a roam"
wifi on Example_Network 02:00:00:00:00:02 -58 -93 1200 149 3 2 6
sleep 14; menu_opens 2; menu_picture wifi-roamed; escape
say "names are hidden"
wifi on - - -58 -93 1200 149 3 2 6; sleep 8; menu_opens 2; menu_picture wifi-no-names; escape
say "off, not joined, back"
wifi off; sleep 8; menu_opens 2; menu_picture wifi-off; escape
wifi on - - 0 0 0 0 0 0 0; sleep 8; menu_opens 2; menu_picture wifi-not-joined; escape
wifi on Example_Network 02:00:00:00:00:02 -61 -93 1200 149 3 2 6; sleep 20

say "the history window"
osascript -e 'tell application "Finder" to activate'; sleep 1; front "before"
menu_opens 1; choose "History…" 4; front "window open"; window wifi-history
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 2; front "after the script for the dark look"
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 1
menu_opens 2; front "menu open"; escape; front "menu closed"
at=$($ui windows Beacon | awk '$2 < 20 { split($3, f, ","); print f[1] + 380, f[2] + 16; exit }'); $ui click $at; sleep 1; front "after a click in the window"
$ui key 13 cmd; sleep 1.5; front "after Command-W"; $ui windows Beacon

say "the About panel"
menu_opens 1; choose Options 1.5; choose "About Beacon" 2.5; front "panel open"; $ui windows Beacon; window about; screen about-screen
$ui close Beacon; sleep 1; front "panel closed"

say "the speed test"
menu_opens 1; choose "Run speed test" 3; menu_picture speedtest-running; sleep 14; menu_picture speedtest-done; escape
menu_opens 1.5; menu_picture speedtest-again; escape
news 100
tail -n 12 "$data/history-events.jsonl"; ls -l "$data"
$ui windows | grep -v -E "Dock|Wallpaper|Window Server|Control Cent|Spotlight" | head -n 10
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
exit 0
