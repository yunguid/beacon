#!/bin/bash
# Opens Beacon.app like a user does, waits until it has measured the connection, and quits it.
# No test starts the real app, so only this finds a crash at launch.
set -eu
log="$HOME/Library/Logs/Beacon/Beacon.log"

if pgrep -xq Beacon; then echo "error: Beacon is running. Quit it first." >&2; exit 1; fi
mkdir -p "${log%/*}" && touch "$log"
old=$(wc -l < "$log")

# Waits until the log of this launch has a line with these words.
# Pass "exiting" as $3 when Beacon is expected to quit.
await() {
    local timeout=$1 pattern=$2 mode=${3:-running}
    for ((second = 0; second < timeout; second++)); do
        if [ -f "$log" ]; then
            if [ "$(wc -l < "$log")" -lt "$old" ]; then old=0; fi
            if tail -n "+$((old + 1))" "$log" | grep -E -m 1 "$pattern"; then return 0; fi
        fi
        if [ "$mode" = "running" ] && [ "$second" -ge 1 ] && ! pgrep -xq Beacon; then
            echo "error: Beacon exited before the log had: $pattern" >&2
            if [ -f "$log" ]; then tail -n "+$((old + 1))" "$log" >&2 || true; fi
            exit 1
        fi
        sleep 1
    done
    echo "error: after $timeout seconds the log has no line with: $pattern" >&2
    if [ -f "$log" ]; then tail -n "+$((old + 1))" "$log" >&2 || true; fi
    pkill -x Beacon || true
    exit 1
}

open Beacon.app
await 20 "launch Beacon"
await 60 "\[health\]"
pkill -TERM -x Beacon
await 10 "quit after" exiting
