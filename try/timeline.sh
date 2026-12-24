#!/bin/bash
# Records every request of a speed test on lines of known speed, with NetMenu's calculation (old) and the corrected one (new).
set -u
new=$PWD/Beacon.app/Contents/MacOS/Beacon
old=$PWD/../old/Beacon.app/Contents/MacOS/Beacon
[ -x "$new" ] || { echo "no app"; exit 1; }
out=/tmp/timeline; mkdir -p "$out"
port=$(route -n get default | awk '/interface:/{print $2}')
sw_vers -productVersion; sysctl -n machdep.cpu.brand_string; echo "interface $port"
shape() { # Mbit/s, delay of each direction in ms, share of lost packets
  sudo dnctl -q flush
  sudo dnctl pipe 1 config bw "$1Mbit/s" delay "$2" queue 1000KBytes plr "$3"
  sudo dnctl pipe 2 config bw "$1Mbit/s" delay "$2" queue 1000KBytes plr "$3"
  printf 'dummynet out quick on %s all pipe 1\ndummynet in quick on %s all pipe 2\n' "$port" "$port" | sudo pfctl -q -f - 2>/dev/null
  sudo pfctl -q -e 2>/dev/null
}
free() { sudo pfctl -q -d 2>/dev/null; sudo pfctl -q -f /etc/pf.conf 2>/dev/null; sudo dnctl -q flush; }
trap free EXIT
one() { # name, program, options
  local name=$1 program=$2; shift 2
  sleep 1; BEACON_TRACE="$out/$name.txt" "$program" --speedtest "$@" 2>&1 | tr '\r' '\n' | awk -v n="$name" '/^Download:/{d=$2; match($0, /in [0-9]+s/); d=d" ("substr($0, RSTART+3, RLENGTH-3)")"} /^Upload:/{u=$2; match($0, /in [0-9]+s/); u=u" ("substr($0, RSTART+3, RLENGTH-3)")"} /^Idle/{i=$3} END{printf "LINE %-22s down %-11s up %-11s idle %s\n", n, d, u, i}'
}
# The lines with the most data come last, because the server refuses large requests after about 1.5 GB.
IFS=, read -ra lines <<< "${LINES_TO_TRY:-100 5 0,20 5 0,50 5 0,100 50 0,300 5 0,none 0 0}"
for line in "${lines[@]}"; do
  set -- $line
  if [ "$1" = none ]; then free; else shape "$1" "$2" "$3"; fi
  echo "LINE == $1 Mbit/s, $2 ms more in each direction, $3 of the packets lost"
  sleep 1
  for round in 1 2 3; do
    for kind in ${KINDS:-old new eight oldlow newlow eightlow}; do
      program=$new; [[ $kind == old* ]] && program=$old
      options=(); [[ $kind == *low ]] && options=(--low-data)
      if [[ $kind == eight* ]]; then BEACON_STREAMS=8 one "$1-$2-$3.$kind.$round" "$program" ${options[@]+"${options[@]}"}
      else one "$1-$2-$3.$kind.$round" "$program" ${options[@]+"${options[@]}"}; fi
    done
  done
done
echo "== downloads by size, and how many the server refused"
cat "$out"/*.txt | awk '$2 ~ /^P/ {down = $2 == "Pdownload"} down && $2 == "b" {size[$3] = $4; n[$4 < 1048577 ? "a up to 1 MB" : $4 < 2097152 ? "b between" : "c from 2 MB"]++} down && $2 == "f" {bad++} END {for (k in n) print k, n[k]; print "refused", bad + 0}' | sort
echo "== requests that failed"; cat ~/Library/Logs/Beacon/*.log 2>/dev/null | grep "request of" | sed 's/.*speedtest//' | sort | uniq -c | sort -rn | head -40
free
tar czf /tmp/timeline.tgz -C /tmp timeline; ls -l /tmp/timeline.tgz
base64 -i /tmp/timeline.tgz | fold -w 6000 | sed "s/^/IMG:timeline:/"; echo
