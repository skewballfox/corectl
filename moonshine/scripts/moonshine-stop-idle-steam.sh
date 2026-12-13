#!/bin/sh
# The Steam app's pre_command, installed as /etc/moonshine/stop-idle-steam.
#
# Runs in the moonshine container, outside the sandbox (moonshine runs pre
# commands as itself), before a stream's Steam starts. Asks the service
# user's systemd, through moonshine-bus-proxy (which allows only this call),
# to stop Steam between streams (moonshine-steam-idle.service). It doesn't
# wait: steam-entrypoint's lock makes the stream's Steam wait until that one
# has exited. A unit that isn't running is not an error.
set -eu

reply=$(dbus-send --bus=unix:path=/run/moonshine-bus/bus --print-reply \
    --dest=org.freedesktop.systemd1 /org/freedesktop/systemd1 \
    org.freedesktop.systemd1.Manager.StopUnit \
    string:moonshine-steam-idle.service string:replace 2>&1) && exit 0
case $reply in
    *NoSuchUnit* | *"not loaded"*) exit 0 ;;
esac
echo "Can't stop Steam between streams: $reply" >&2
# The lock still keeps the two apart; the stream's Steam fails after 60 s
exit 0
