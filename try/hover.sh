#!/bin/bash
# Moves the pointer over the charts of the history window and takes a picture at each place. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
say "start"; sw_vers -productVersion; $ui trusted
mkdir -p "$data"; python3 try/calm.py "$data"
open Beacon.app; sleep 5
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 1.5; done
menu_opens 1; choose "History…" 3; choose "Last day" 3
frame=$($ui windows Beacon | awk '$2 < 20 { split($3, f, ","); print f[3] * f[4], $3 }' | sort -rn | head -n 1 | awk '{ print $2 }')
echo "window at ${frame:-nowhere}"
IFS=, read -r x y w h <<< "$frame"
at() { # percent of the width, percent of the height, name of the picture
  $ui move $((x + w * $1 / 100)) $((y + h * $2 / 100)); sleep 0.6
  $ui move $((x + w * $1 / 100 + 2)) $((y + h * $2 / 100 + 1)); sleep 1
  say "pointer at $1% of the width and $2% of the height"; window "$3"
}
at 40 45 hover-left
at 70 75 hover-right
at 40 3 hover-none
news 30
pkill -TERM -x Beacon; sleep 2; pgrep -l Beacon || echo "Beacon has ended"
exit 0
