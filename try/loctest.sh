#!/bin/bash
# When does macOS show its question about Location? Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
sed -n '/^daemon=/,/^sudo -u _locationd/p' try/location.sh > /tmp/services.sh; source /tmp/services.sh
swiftc -O try/loctest.swift -o /tmp/loctest || exit 1
touch /tmp/loctest.log
say "wait until macOS gives out icons, because its question has one"
swiftc -O try/about.swift -o /tmp/about && mkdir -p /tmp/warm.app/Contents/MacOS && cp /tmp/about /tmp/warm.app/Contents/MacOS/about
printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>io.github.yunguid.warm</string><key>CFBundleExecutable</key><string>about</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>' > /tmp/warm.app/Contents/Info.plist
codesign --force --sign - /tmp/warm.app 2>/dev/null
/tmp/warm.app/Contents/MacOS/about & warm=$!
for i in $(seq 1 180); do kill -0 $warm 2>/dev/null || break; sleep 1; done; echo "waited $i s"
started=$(date "+%Y-%m-%d %H:%M:%S")

one() { # mode, options of codesign
  local app="/tmp/t/$1.app" n shown
  mkdir -p "$app/Contents/MacOS"; cp /tmp/loctest "$app/Contents/MacOS/loctest"
  local agent=false; case "$1" in agent*) agent=true ;; esac
  cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.yunguid.loctest.$1</string><key>CFBundleName</key><string>$1</string>
<key>CFBundleExecutable</key><string>loctest</string><key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string><key>LSUIElement</key><$agent/><key>Mode</key><string>$1</string>
<key>NSLocationUsageDescription</key><string>A test.</string></dict></plist>
P
  codesign --force $2 --sign - "$app" 2>/dev/null
  open "$app"; sleep 6
  shown=$($ui windows | grep -v -E "Dock|Wallpaper|Window Server|Control Cent|Spotlight|Finder" | head -n 4)
  echo "RESULT $1 $2: ${shown:-no question}"
  if [ -n "$shown" ]; then screen "loc-$1"; $ui press "Allow" "Allow While Using App" "Allow Once" "OK"; sleep 1.5; fi
  pkill -x loctest; sleep 0.7
}
sudo killall usernoted 2>/dev/null
say "the part of macOS that asks"
domain="gui/$(id -u)"; label=com.apple.CoreLocationAgent
plutil -p /System/Library/LaunchAgents/$label.plist 2>&1 | head -n 30
launchctl print "$domain/$label" 2>&1 | grep -E "state|pid|runs|exit|path|reason|not find" | head -n 12; pgrep -lf CoreLocationAgent || echo "it does not run"
launchctl kickstart -k -p "$domain/$label" 2>&1; sleep 3; pgrep -lf CoreLocationAgent || echo "it still does not run"
launchctl print "$domain/$label" 2>&1 | grep -E "state|pid|runs|exit|reason|not find" | head -n 12
one regular-request
one agent-request
one agent-activate-request
one agent-activate-request-later
one agent-update
one agent-request-update
one agent-always
one regular-request-hardened "--options runtime"
one regular-request-hardened-entitled "--options runtime --entitlements Resources/Beacon.entitlements"
cat /tmp/loctest.log

say "Beacon, and then a click on its menu"
rm -f "$log"; open Beacon.app; sleep 7
$ui press "Allow" "OK"; sleep 2; $ui press "Allow" "OK"; sleep 1
$ui windows | grep -v -E "Dock|Wallpaper|Window Server|Control Cent|Spotlight|Finder" | head -n 5
menu_opens 3; $ui windows | grep -v -E "Dock|Wallpaper|Window Server|Control Cent|Spotlight|Finder" | head -n 5; screen beacon-menu; escape
$ui press "Allow" "OK"; sleep 1
grep -E "location access|permission" "$log" | sed 's/^/LOG /'
say "what locationd says"
log show --start "$started" --style compact --predicate 'process == "CoreLocationAgent" OR (process == "locationd" AND eventMessage CONTAINS[c] "agent")' 2>/dev/null | cut -c1-330 | awk '!seen[substr($0, 40, 160)]++' | head -n 50
sudo plutil -p /var/db/locationd/clients.plist | grep -E "loctest|beacon|Authori|Prompt|Hardened|Entitle" | cut -c1-200 | head -n 70
log show --start "$started" --style compact --predicate '(process == "locationd" OR process == "CoreLocationAgent") AND (eventMessage CONTAINS[c] "loctest" OR eventMessage CONTAINS[c] "yunguid" OR eventMessage CONTAINS[c] "prompt")' 2>/dev/null | cut -c1-520 | grep -i -E "prompt|entitl|authoriz|dialog|refus|not in use|hardened" | awk '!seen[substr($0, 40, 200)]++' | head -n 60
pkill -TERM -x Beacon
exit 0
