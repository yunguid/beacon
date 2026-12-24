#!/bin/bash
# Does macOS ask for Location, and with which signature? Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh # bash 3.2 cannot source a pipe
type screen > /dev/null || exit 1
daemon=/System/Library/LaunchDaemons/com.apple.locationd.plist
prefs=/var/db/locationd/Library/Preferences/ByHost
cat > /tmp/services.swift <<'S'
import CoreLocation
print("Location Services on:", CLLocationManager.locationServicesEnabled())
S
swiftc /tmp/services.swift -o /tmp/services

say "Location Services"; sw_vers; csrutil status; /tmp/services
uuid=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/ { print $4 }')
sudo ls -l /var/db/locationd $prefs 2>&1 | head -n 30
off() { sudo launchctl bootout system/com.apple.locationd 2>&1; sleep 1; }
on() { sudo launchctl bootstrap system $daemon 2>&1; sleep 3; }
off
for name in "com.apple.locationd.$uuid" com.apple.locationd; do sudo defaults write "$prefs/$name" LocationServicesEnabled -int 1; done
sudo chown -R _locationd:_locationd /var/db/locationd
on; /tmp/services
sudo -u _locationd defaults -currentHost write com.apple.locationd LocationServicesEnabled -int 1; sudo killall locationd; sleep 3; /tmp/services

variant() { # name, options of codesign
  say "signature: $1"
  off; sudo rm -f /var/db/locationd/clients.plist; on
  rm -rf "/tmp/v/$1"; mkdir -p "/tmp/v/$1"; cp -R Beacon.app "/tmp/v/$1/"
  codesign --force $2 --sign - "/tmp/v/$1/Beacon.app" 2>&1
  codesign -dvv --entitlements - "/tmp/v/$1/Beacon.app" 2>&1 | grep -E "flags=|Key|location|Bool"
  rm -f "$log"
  open "/tmp/v/$1/Beacon.app"; sleep 9
  $ui windows | grep -v -E "Dock|Wallpaper|Window Server|Control Cent|Spotlight|Finder" | head -n 12
  screen "location-$1"
  for i in 1 2 3; do $ui press "Allow" "Allow While Using App" "Allow Once" "OK"; sleep 2; done
  grep "location access" "$log" | sed 's/^/LOG /'
  log show --last 25s --style compact --predicate 'process == "locationd" AND eventMessage CONTAINS[c] "beacon"' 2>/dev/null | grep -i -E "entitle|prompt|auth|denied|harden" | cut -c1-420 | head -n 14
  pkill -TERM -x Beacon; sleep 2
}
make app ARCHS=arm64 > /dev/null
variant as-built "--entitlements Resources/Beacon.entitlements"
variant hardened-without "--options runtime"
variant hardened-with "--options runtime --entitlements Resources/Beacon.entitlements"
variant plain ""
rm -f "$log"; rm -rf /tmp/v
exit 0
