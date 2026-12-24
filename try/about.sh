#!/bin/bash
# The About panel on an Intel Mac, and the question about Location with its agent. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
wifi() { echo "$*" > /tmp/wifi.txt; echo "radio $(date -u +%T): $*"; }
say "small apps with an About panel"; sw_vers | tr '\n' ' '; uname -m
swiftc -O try/about.swift -o /tmp/about || exit 1
make_app() { # name, icon
  local app="/tmp/a/$1.app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"; cp /tmp/about "$app/Contents/MacOS/about"
  [ -n "$2" ] && cp "$2" "$app/Contents/Resources/AppIcon.icns"
  cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>io.github.yunguid.about.$1</string>
<key>CFBundleName</key><string>$1</string><key>CFBundleExecutable</key><string>about</string><key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/><key>Mode</key><string>$1</string>${2:+<key>CFBundleIconFile</key><string>AppIcon</string>}</dict></plist>
P
  codesign --force --sign - "$app" 2>/dev/null
  "$app/Contents/MacOS/about" & local pid=$!
  for i in $(seq 1 40); do kill -0 $pid 2>/dev/null || return; sleep 1; done
  echo "$1 still runs after 40 s"; sample $pid 1 -file /tmp/s-$1.txt >/dev/null 2>&1; awk '/com.apple.main-thread/{p=1} p' /tmp/s-$1.txt | cut -c1-170 | head -n 45
  kill -9 $pid
}
make_app bare; make_app icon Resources/AppIcon.icns; make_app credits

say "Beacon"
wifi on Example_Network 02:00:00:00:00:01 -83 -92 26 44 3 2 6
open Beacon.app; sleep 6
for i in 1 2 3; do $ui press "Allow" "OK"; sleep 1.5; done
sleep 10; menu_opens 2.5; menu_picture weak; escape
$ui press "Allow" "OK"; sleep 1
menu_opens 1; choose Options 1.5; choose "About Beacon" 2
begin=$(date +%s)
for i in $(seq 1 24); do
  if $ui windows Beacon | awk '$2 < 20 { found = 1 } END { exit !found }'; then echo "the panel is there $(( $(date +%s) - begin + 2 )) s after the click"; break; fi
  if [ "$i" = 1 ] || [ "$i" = 12 ]; then
    sample Beacon 1 -file /tmp/s$i.txt >/dev/null 2>&1; awk '/com.apple.main-thread/{p=1} p' /tmp/s$i.txt | cut -c1-190 | head -n 60
  fi
  sleep 4
done
$ui windows Beacon; window about; screen about-screen
$ui close Beacon; sleep 1
wifi on Example_Network 02:00:00:00:00:01 -50 -58 26 44 3 2 6; sleep 12; menu_opens 2.5; menu_picture noisy; escape
wifi off; sleep 8; menu_opens 2; menu_picture off; escape
menu_opens 1; choose "Run speed test" 3; menu_picture speedtest-running; sleep 14; menu_picture speedtest-done; escape
news 60
pkill -TERM -x Beacon; sleep 3; pgrep -l Beacon || echo "Beacon has ended"
exit 0
