#!/bin/bash
# Starts the built app on a Mac of GitHub, clicks through it and shows what happens. Temporary.
out=/tmp/out; mkdir -p $out
log="$HOME/Library/Logs/Beacon/Beacon.log"
data="$HOME/Library/Application Support/Beacon"
ui=/tmp/ui
seen=0

say() { echo; echo "=== $(date -u +%T) $*"; }
news() { # the new lines of the log
  local n; n=$(wc -l < "$log" 2>/dev/null || echo 0)
  sed -n "$((seen + 1)),${n}p" "$log" 2>/dev/null | cut -c1-330 | grep -v -E "recalled|\[probe\] (target|router|website |portal|websites .*true)" | tail -n "${1:-90}" | sed 's/^/LOG /'
  seen=$n
}
send() { # a picture, as text in the log of this job
  sips -s format jpeg -s formatOptions "${3:-75}" "$1" --out "$out/$2.jpg" >/dev/null 2>&1 || return
  sips -g pixelWidth -g pixelHeight "$out/$2.jpg" | tail -n 2 | tr '\n' ' '; echo "IMAGE $2 $(stat -f %z "$out/$2.jpg")"
  base64 -i "$out/$2.jpg" | fold -w 6000 | sed "s/^/IMG:$2:/"; echo
}
screen() { screencapture -x "$out/$1.png"; sips -Z 1500 "$out/$1.png" >/dev/null 2>&1; send "$out/$1.png" "$1" 60; }
area() { screencapture -x "-R$2" "$out/$1.png"; send "$out/$1.png" "$1" 80; }
window() { # the largest window of Beacon outside the menu bar
  local id; id=$($ui windows Beacon | awk '$2 < 20 { split($3, f, ","); print f[3] * f[4], $1 }' | sort -rn | head -n 1 | awk '{ print $2 }')
  echo "window ${id:-none}"
  [ -n "$id" ] && screencapture -x -o -l "$id" "$out/$1.png" && send "$out/$1.png" "$1" 80
}
menu_opens() { local at; at=$($ui item Beacon); echo "menu bar item at ${at:-?}"; [ -n "$at" ] && $ui click $at; sleep "${1:-1}"; }
menu_picture() { # the open menus, with everything around them
  local r; r=$($ui windows Beacon | awk '$2 > 90 { split($3, f, ","); if (!n || f[1] < x) x = f[1]; if (!n || f[2] < y) y = f[2]; if (f[1] + f[3] > r) r = f[1] + f[3]; if (f[2] + f[4] > b) b = f[2] + f[4]; n++ } END { if (n) print (x > 12 ? x - 12 : 0) "," 0 "," r - x + 24 "," b + 14 }')
  echo "menu ${r:-not open}"
  if [ -n "$r" ]; then area "$1" "$r"; else screen "$1"; fi
}
choose() { # one row of the open menu
  local at; at=$($ui center Beacon "$1"); echo "$1 at ${at:-?}"
  [ -n "$at" ] && $ui click $at; sleep "${2:-1}"
}
escape() { $ui key 53; sleep 0.4; $ui key 53; sleep "${1:-0.6}"; }

say "this Mac"
sw_vers; sysctl -n machdep.cpu.brand_string hw.ncpu; system_profiler SPDisplaysDataType | grep -E "Resolution|Main" ; csrutil status
networksetup -listallhardwareports | grep -A1 "Hardware Port"; netstat -rn -f inet | grep default
ping -c 3 -t 5 1.1.1.1 | tail -n 3
for name in www.fastly.com www.google.com google.com captive.apple.com speed.cloudflare.com; do echo "$name $(dig +short $name | tr '\n' ' ')"; done
$ui trusted

say "one round on the command line"
./Beacon.app/Contents/MacOS/Beacon --sample | cut -c1-600
./Beacon.app/Contents/MacOS/Beacon --local-probe | head -n 12

say "a week of invented history"
mkdir -p "$data"; python3 try/history.py "$data"; ls -l "$data"

say "start"
open Beacon.app; sleep 7
screen start
$ui windows | grep -v -E "Dock|Wallpaper|Window Server" | head -n 30
news
for i in 1 2 3; do $ui press "Allow While Using App" "Allow Once" "Allow" "OK"; sleep 3; done
sleep 12
screen permissions
news
say "why notifications are allowed or not"
codesign -dvv Beacon.app 2>&1 | grep -E "Identifier|Signature|Authority|TeamIdentifier"
log show --last 90s --style compact --predicate '(process == "usernoted" OR process == "NotificationCenter" OR process == "UserNotificationCenter" OR process == "Beacon") AND (eventMessage CONTAINS[c] "beacon" OR eventMessage CONTAINS[c] "authoriz")' 2>/dev/null | cut -c1-300 | head -n 60

say "the menu bar and the menu"
$ui item Beacon
menu_opens 6
pgrep -l nettop
menu_picture menu
$ui tree Beacon 9 | head -n 120
escape 1.5
echo "nettop after the menu closed: $(pgrep nettop | tr '\n' ' ')"
menu_opens 1; choose Options 1.5; menu_picture options; escape

say "the history window"
osascript -e 'tell application "Finder" to activate'; sleep 1; echo "in front: $($ui front)"
menu_opens 1; choose "History…" 4
echo "in front: $($ui front)"; $ui windows Beacon
window history-hour
$ui tree Beacon 12 | grep -v AXMenu | head -n 90
for range in "Last day" "Last week"; do choose "$range" 4; window "history-$(echo "$range" | tr 'A-Z ' 'a-z-')"; done
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 3
window history-dark
menu_opens 5; menu_picture menu-dark; escape
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 2
echo "in front before Command-W: $($ui front)"
at=$($ui center Beacon "Beacon History"); $ui windows Beacon
$ui key 13 cmd; sleep 2
echo "in front after Command-W: $($ui front)"; $ui windows Beacon

say "the About panel"
menu_opens 1; choose Options 1.5; choose "About Beacon" 3
echo "in front: $($ui front)"; $ui windows Beacon
window about
$ui close Beacon; sleep 2
echo "in front after the panel closed: $($ui front)"; $ui windows Beacon

news 40
say "the internet goes away behind the router"
echo "block drop out quick inet from any to { 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 208.67.222.222 104.16.0.0/12 172.64.0.0/13 162.158.0.0/15 151.101.0.0/16 199.232.0.0/16 146.75.0.0/16 142.250.0.0/15 172.217.0.0/16 216.58.192.0/19 192.178.0.0/15 74.125.0.0/16 64.233.160.0/19 108.177.0.0/17 173.194.0.0/16 209.85.128.0/17 17.0.0.0/8 $(for n in www.fastly.com www.google.com google.com captive.apple.com; do dig +short $n | grep -E '^[0-9.]+$'; done | sort -u | tr '\n' ' ') }" > /tmp/pf.conf
sudo pfctl -f /tmp/pf.conf 2>&1 | tail -n 2; sudo pfctl -e 2>&1 | tail -n 1
sleep 75
menu_opens 4; menu_picture outage; escape
screen outage-screen
news 60
sudo pfctl -d 2>&1 | tail -n 1; echo "back at $(date -u +%T)"
sleep 45
news 60
menu_opens 4; menu_picture after-outage; escape

say "a DNS server that stays silent"
service=$(networksetup -listnetworkserviceorder | grep -B1 "Device: $(route -n get default | awk '/interface:/ { print $2 }'))" | head -n 1 | sed 's/^([0-9]*) //')
before=$(networksetup -getdnsservers "$service"); echo "$service: $before"
sudo networksetup -setdnsservers "$service" 192.0.2.1; sudo killall -HUP mDNSResponder
sleep 70
menu_opens 4; menu_picture dns; escape
case "$before" in *[a-z]*) sudo networksetup -setdnsservers "$service" Empty ;; *) sudo networksetup -setdnsservers "$service" $before ;; esac
sudo killall -HUP mDNSResponder; echo "back at $(date -u +%T)"
sleep 40
news 60
tail -n 6 "$data/history-events.jsonl"

say "the speed test"
menu_opens 1; choose "Run speed test" 12; menu_picture speedtest; sleep 20; menu_picture speedtest-done; escape
news 20

say "the question about notifications"
log show --last 9m --style compact --predicate 'process == "usernoted" AND eventMessage CONTAINS[c] "askpermissions"' 2>/dev/null | cut -c1-300 | head -n 30
log show --last 9m --style compact --predicate 'process == "Beacon" AND subsystem == "com.apple.UserNotifications"' 2>/dev/null | cut -c1-240 | head -n 40

say "what it costs"
pid=$(pgrep -x Beacon)
top -l 2 -s 30 -stats pid,command,cpu,idlew,power,threads,mem -pid "$pid" | grep -E "^PID|Beacon"
ps -o pid,cputime,etime,rss,command -p "$pid" | cut -c1-120
echo "open files: $(lsof -p "$pid" | wc -l)"
leaks "$pid" 2>&1 | grep -E "leaks for|Physical footprint|not permitted|Process .*:" | head -n 5

say "quit"
menu_opens 1; choose "Quit Beacon" 3
pgrep -l Beacon || echo "Beacon has ended"
news 30
ls -l "$data"; ls ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports 2>/dev/null | grep -i beacon

say "start again"
open Beacon.app; sleep 20; news 30
menu_opens 1; choose "History…" 4; window history-restart
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
news 10
grep -c . "$log"; grep -E "WARN|ERROR" "$log" | cut -c1-260 | sort | uniq -c | sort -rn | head -n 30
exit 0
