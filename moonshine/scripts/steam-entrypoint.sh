#!/bin/bash
# Run Steam on its own session bus; on SIGTERM ask Steam to shut down cleanly
# so it saves state. Runs in a stream (launch-steam, in moonshine's sandbox,
# which sends SIGTERM to every process) and between streams (steam-idle,
# podman forwards SIGTERM).
set -euo pipefail

# One Steam per home: a stream's Steam waits here until Steam from between
# streams (which the Steam app's pre_command stops) has exited. Every process
# of Steam inherits fd 9, so the lock is held until the last of them exits.
exec 9> "$HOME/.moonshine-steam.lock"
if ! flock -w 60 9; then
    echo "Another Steam still runs on this home after 60 s: giving up" >&2
    exit 1
fi

# Steam fails on a fresh home without it
# (https://github.com/ValveSoftware/steam-for-linux/issues/6492)
mkdir -p "$HOME/.steam/ubuntu12_32/steam-runtime"

dbus-run-session -- steam "$@" &
STEAM_PID=$!
trap 'steam -shutdown || true' TERM INT
# wait returns early when the trap fires; keep waiting for Steam to exit
while kill -0 "$STEAM_PID" 2>/dev/null; do
    wait "$STEAM_PID" || true
done
