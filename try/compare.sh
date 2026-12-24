#!/bin/bash
# Lets NetMenu and Beacon run one after the other with the menu closed and prints what each needs. Temporary.
minutes=${MINUTES:-16}
measure() { # name, folder
  local log="$HOME/Library/Logs/$1/$1.log" pid
  echo; echo "=== $(date -u +%T) $1 for $minutes minutes"
  open "$2/$1.app"; sleep 330
  pid=$(pgrep -x "$1"); echo "pid $pid"
  # Wakes and energy, from a part in which the app only runs.
  sudo powermetrics -s tasks --show-process-energy -n 1 -i 120000 2>/dev/null | grep -E "^Name|^$1 |^nettop|^curl|^ping|^route|^netstat|^ipconfig|^ALL_TASKS|^DEAD_TASKS" | sed 's/^/POWER /'
  top -l 2 -s 60 -stats pid,command,cpu,idlew,power,threads,mem -pid "$pid" | grep -E "^PID|$1" | sed 's/^/TOP /'
  sleep $((minutes * 60 - 330 - 185))
  grep heartbeat "$log" | sed 's/^/HEARTBEAT /'
  grep summary "$log" | tail -n 2 | cut -c1-600
  pkill -TERM -x "$1"; sleep 6; pgrep -l "$1"
}
sw_vers; sysctl -n machdep.cpu.brand_string hw.ncpu
measure NetMenu ../netmenu
measure Beacon .
measure NetMenu ../netmenu
exit 0
