#!/bin/bash
# Steam between streams, installed as /etc/moonshine/steam-idle and run by
# moonshine-steam-idle.service (`just moonshine update-steam`).
#
# While the Steam client updates it draws nothing, so a stream would get no
# video and Moonlight would drop it. Between streams Steam runs here instead:
# in its own container on Xvfb's display (moonshine-xvfb.container), where it
# updates, logs in and works through its downloads. Arguments go to Steam.
#
# Runs on the host as the service user. A stream's Steam runs in moonshine's
# sandbox (launch-steam) on the same home: the Steam app's pre_command stops
# this unit, and steam-entrypoint's lock makes the stream's Steam wait until
# this one has exited.
set -euo pipefail

# The service user's runtime dir, for podman
XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR

systemctl --user start moonshine-xvfb.service
# Started means the container is up, not that Xvfb's socket is there yet
socket=$(podman volume inspect --format '{{.Mountpoint}}' moonshine-xvfb-vol)/X99
for _ in $(seq 50); do
    [ -S "$socket" ] && break
    sleep 0.2
done
[ -S "$socket" ] || { echo "Xvfb's socket didn't appear: systemctl --user status moonshine-xvfb" >&2; exit 1; }
# No window to show: started minimized, not in Big Picture (the image's default)
[ $# -gt 0 ] || set -- -silent

ARGS=(--rm --replace --name moonshine-steam-idle)
# retro (1000) = the service user, who owns Steam's home
ARGS+=("--userns=keep-id:uid=1000,gid=1000" --group-add=keep-groups)
# pressure-vessel needs bwrap: no caps, but the SELinux type and unmasked
# /proc. gow_sandbox (selinux/apps/gow_sandbox.cil) is the GPU container type
# plus bwrap's mounts (selinux/apps/bwrap.cil).
ARGS+=(--cap-drop=ALL --security-opt=no-new-privileges
    --security-opt=label=type:gow_sandbox.process --security-opt=unmask=/proc/*)
# A network namespace of its own, without host.containers.internal: as Steam
# in a stream, which shares moonshine's (moonshine.container)
ARGS+=("--network=pasta:--no-map-gw,--map-guest-addr,none")
# steamwebhelper (Chromium) keeps its shared memory in /dev/shm; podman's 64m
# default leaves it under Chromium's 64MB minimum
ARGS+=(--shm-size=1g)
ARGS+=(--device=/dev/dri --device=/dev/nvidia0 --device=/dev/nvidiactl
    --device=/dev/nvidia-modeset --device=/dev/nvidia-uvm)
# Steam's home: a host directory labeled moonshine_steam_home_t (moonshine.fc),
# which gow_sandbox and moonshine_app may write and moonshine only read.
# No :z: rootless podman can't relabel it, and must not.
ARGS+=(-v nvidia-driver-vol:/usr/nvidia:ro
    -v /var/lib/moonshine/steam-home:/home/retro
    -v moonshine-xvfb-vol:/tmp/.X11-unix -e DISPLAY=:99)
# The games disks, each mounted at /var/mnt/games/<name> (podman binds
# recursively). An unmounted disk shows as its empty, root-owned mountpoint:
# Steam marks that library unavailable rather than installing into /var.
ARGS+=(-v /var/mnt/games:/mnt/games)

# podman forwards SIGTERM from the unit's stop to Steam (steam-entrypoint)
exec podman run "${ARGS[@]}" localhost/moonshine/steam:latest "$@"
