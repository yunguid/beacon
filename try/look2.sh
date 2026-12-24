#!/bin/bash
# A short second look at the speed test row, and at the length of an outage in the notification. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
type menu_picture > /dev/null || exit 1
over() { local at; at=$($ui center Beacon "$1"); echo "$1 at ${at:-?}"; [ -n "$at" ] && $ui move $at; sleep 1.2; }

say "start"; sw_vers
open Beacon.app; sleep 5
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 2; done
sleep 14
menu_opens 3; menu_picture idle
over "Run speed test"; menu_picture hover
over "History…"; menu_picture standard
choose "Run speed test" 2.5; menu_picture running; sleep 12; menu_picture wait
$ui tree Beacon 9 | grep -i -E "speed|wait|last test"
sleep 52; menu_picture again; escape
news 20

say "the internet goes away behind the router"
eval "$(grep '^echo "block drop' try/look.sh)"
sudo pfctl -f /tmp/pf.conf 2>&1 | tail -n 1; sudo pfctl -e 2>&1 | tail -n 1
echo "away at $(date -u +%T)"; sleep 76
sudo pfctl -d 2>&1 | tail -n 1; echo "back at $(date -u +%T)"
sleep 40
news 60
tail -n 2 "$data/history-events.jsonl"
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
exit 0
