#!/bin/bash
# What the newest commit on main changed for a person: command line, row highlight, menus, Cancel, Dock choice. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
beacon=Beacon.app/Contents/MacOS/Beacon
say "command line"; sw_vers -productVersion
$beacon --version; echo "code $?"; $beacon --help; echo "code $?"
$beacon --nonsense; echo "code $?"; $beacon --speedtest --nonsense; echo "code $?"
$beacon --sample | tail -n 4 | cut -c1-160; echo "code $?"
say "start"
mkdir -p "$data"; python3 try/calm.py "$data"
defaults delete io.github.yunguid.beacon 2>/dev/null
open Beacon.app; sleep 6
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1.5; done
echo "in front: $($ui front)"; $ui bar Beacon
ls -l "$HOME/Library/Logs/Beacon" "$data" | awk '{ print $1, $5, $9, $10 }'
say "the pointer on the row of the speed test"
menu_opens 2; at=$($ui center Beacon "Run speed test"); echo "row at $at"
$ui move $at; sleep 0.7; menu_picture row-pointer
$ui move 5 400; sleep 0.7; menu_picture row-left
say "the keyboard on the row of the speed test"
escape 1; menu_opens 1
for i in $(seq 1 12); do $ui key 125; sleep 0.25; done; menu_picture row-keys
escape 1
say "start and cancel a speed test, on a line of 20 Mbit/s"
port=$(route -n get default | awk '/interface:/{print $2}')
sudo dnctl -q flush; for i in 1 2; do sudo dnctl pipe $i config bw 20Mbit/s delay 10 queue 1000KBytes; done
printf 'dummynet out quick on %s all pipe 1\ndummynet in quick on %s all pipe 2\n' "$port" "$port" | sudo pfctl -q -f - 2>/dev/null; sudo pfctl -q -e 2>/dev/null
menu_opens 1; choose "Run speed test" 2.5; menu_picture speed-runs
at=$($ui center Beacon "Cancel speed test"); echo "cancel at $at"; [ -n "$at" ] && $ui click $at
for i in 1 2 3 4 5 6; do
  $ui tree Beacon 6 | grep -o -E "Cancelling…|Cancel speed test|Run speed test|Wait [0-9]+s before retesting|cancelled" | sort | uniq -c | tr '\n' ' '; echo; sleep 0.35
done
menu_picture speed-cancelled; escape 1
sudo pfctl -q -d 2>/dev/null; sudo pfctl -q -f /etc/pf.conf 2>/dev/null; sudo dnctl -q flush
news 40
say "a whole speed test"
sleep 62; menu_opens 1; choose "Run speed test" 22; menu_picture speed-done; escape 1; window speed-window
news 30
say "without the Dock, while the window is in the Dock"
$ui minimize Beacon; sleep 2
menu_opens 1; choose Options 1.5; choose "Show Beacon in the Dock" 2; $ui apps | grep Beacon; $ui windows Beacon
open Beacon.app; sleep 3; echo "in front: $($ui front)"; $ui windows Beacon; window back
$ui key 13 cmd; sleep 2; $ui apps | grep Beacon
news 30
pkill -TERM -x Beacon; sleep 2; pgrep -l Beacon || echo "Beacon has ended"
exit 0

# Second look: Cancel on a slow line.
