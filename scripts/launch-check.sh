#!/bin/bash
# Opens Beacon.app like a user does, waits until it has measured the connection, and quits it.
# No test starts the real app, so only this finds a crash at launch.
set -u
log="$HOME/Library/Logs/Beacon/Beacon.log"

if pgrep -xq Beacon; then echo "error: Beacon is running. Quit it first." >&2; exit 1; fi
mkdir -p "${log%/*}" && touch "$log" || exit 1
old=$(wc -l < "$log")

# Waits until the log of this launch has a line with these words.
await() {
    for ((second = 0; second < $1; second++)); do
        if tail -n "+$((old + 1))" "$log" | grep -E -m 1 "$2"; then return; fi
        sleep 1
    done
    echo "error: after $1 seconds the log has no line with: $2" >&2
    tail -n "+$((old + 1))" "$log" >&2
    pkill -x Beacon
    exit 1
}

open Beacon.app || exit 1
await 20 "launch Beacon"
await 60 "\[health\]"
pkill -TERM -x Beacon
await 10 "quit after"
