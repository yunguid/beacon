#!/bin/bash
# upload.sh on lines of known speed. For the trial only.
set -u
out=/tmp/uploads; mkdir -p "$out"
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
IFS=, read -ra lines <<< "${LINES_TO_TRY:-280 0 0,280 5 0,100 5 0,20 5 0,none 0 0}"
for line in "${lines[@]}"; do
  set -- $line
  if [ "$1" = none ]; then free; else shape "$1" "$2" "$3"; fi
  sleep 1
  LONG=$([ "$1" = 20 ] && echo 30000000 || echo 100000000) bash try/upload.sh "$PWD/Beacon.app" "$out" 3 "$1-$2"
done
free
python3 try/uploads.py "$out" 280-0.now.1 280-0.fast.1 280-0.long.1
tar czf /tmp/uploads.tgz -C /tmp uploads; ls -l /tmp/uploads.tgz
base64 -i /tmp/uploads.tgz | fold -w 6000 | sed "s/^/IMG:uploads:/"; echo
