#!/bin/bash
# The speed test on lines of known speed: the version before a change (old) and the present one (new), in turns. Temporary.
set -u
new=Beacon.app/Contents/MacOS/Beacon
old=../old/Beacon.app/Contents/MacOS/Beacon
[ -x "$new" ] && [ -x "$old" ] || { echo "no app"; exit 1; }
port=$(route -n get default | awk '/interface:/{print $2}')
sw_vers -productVersion; sysctl -n machdep.cpu.brand_string; echo "interface $port"
shape() { # Mbit/s, delay of each direction in ms
  sudo dnctl -q flush
  sudo dnctl pipe 1 config bw "$1Mbit/s" delay "$2" queue 1000KBytes
  sudo dnctl pipe 2 config bw "$1Mbit/s" delay "$2" queue 1000KBytes
  printf 'dummynet out quick on %s all pipe 1\ndummynet in quick on %s all pipe 2\n' "$port" "$port" | sudo pfctl -q -f - 2>/dev/null
  sudo pfctl -q -e 2>/dev/null
}
free() { sudo pfctl -q -d 2>/dev/null; sudo pfctl -q -f /etc/pf.conf 2>/dev/null; sudo dnctl -q flush; }
trap free EXIT
one() { # name, program, options
  local name=$1 program=$2; shift 2
  "$program" --speedtest "$@" 2>&1 | tr '\r' '\n' | awk -v n="$name" '/^Download:/{d=$2; match($0, /in [0-9]+s/); d=d" ("substr($0, RSTART+3, RLENGTH-3)")"} /^Upload:/{u=$2; match($0, /in [0-9]+s/); u=u" ("substr($0, RSTART+3, RLENGTH-3)")"} /^Idle/{i=$3} END{printf "LINE %-9s down %-11s up %-11s idle %s\n", n, d, u, i}'
}
for line in "5 20" "20 5" "100 5" "280 5" "none 0"; do
  set -- $line
  if [ "$1" = none ]; then free; echo "LINE == the line of GitHub without a limit"; else shape "$1" "$2"; echo "LINE == $1 Mbit/s, $(( $2 * 2 )) ms longer. About $(( $1 * 96 / 100 )) Mbps are left for data"; fi
  sleep 1
  for round in 1 2 3 4 5; do one old "$old"; one new "$new"; done
done
