#!/bin/bash
# try/place.swift with an empty menu bar and with a full one. Temporary.
sed '/^say "this Mac"/,$d' try/look.sh > /tmp/common.sh; source /tmp/common.sh
sw_vers -productVersion
app=/tmp/Place.app; mkdir -p $app/Contents/MacOS
swiftc -O try/place.swift -o $app/Contents/MacOS/Place
swiftc -O try/crowd.swift -o /tmp/crowd
cat > $app/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>io.github.yunguid.place</string><key>CFBundleExecutable</key><string>Place</string>
<key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/><key>LSMinimumSystemVersion</key><string>14.0</string></dict></plist>
P
codesign -s - --force $app
pictures() { for p in plain first again noname; do sips -c 60 100000 --cropOffset 0 0 /tmp/out/$1-$p.png > /dev/null 2>&1; send /tmp/out/$1-$p.png $1-$p 70; done; }
say "an empty menu bar"; $app/Contents/MacOS/Place empty; pictures empty
defaults delete io.github.yunguid.place
say "a full menu bar"
(/tmp/crowd 60 > /tmp/crowd.txt 2>&1 &); sleep 5; cat /tmp/crowd.txt
$app/Contents/MacOS/Place full; pictures full
pkill -x crowd
exit 0
