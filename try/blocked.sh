#!/bin/bash
# Shows the menu while macOS blocks notifications, and what a click on the row about it opens. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
say "the check mode"; ./Beacon.app/Contents/MacOS/Beacon --sample | grep '^probe:' | cut -c1-600
say "start"; sw_vers -productVersion
open Beacon.app; sleep 5
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1.5; done
menu_opens 1; menu_picture first; escape 1
menu_opens 1; menu_picture blocked
choose "Notifications are blocked in System Settings…" 8
$ui windows "System Settings"; $ui front
screen settings
news 30
pkill -TERM -x Beacon; sleep 2; pgrep -l Beacon || echo "Beacon has ended"
exit 0
