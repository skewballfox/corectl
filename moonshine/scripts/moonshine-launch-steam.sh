#!/bin/bash
# Moonshine app launcher for Steam, installed as /etc/moonshine/launch-steam.
#
# Moonshine starts it in its bubblewrap sandbox, inside the moonshine
# container. Running this file moves the process from moonshine_container to
# moonshine_app (selinux/moonshine/moonshine.te: the file's own type is the
# entrypoint), which may not read moonshine's state or create devices.
# Arguments go to Steam.
#
# From here, Steam gets:
# - its own network namespace, from pasta, as the Steam container had;
# - its own image as the root (the moonshine container mounts it read-only
#   at /apps/steam, moonshine.container), with only what a stream needs
#   bound in from the sandbox.
set -euo pipefail

steam_root=/apps/steam
[ -d "$steam_root/usr" ] || { echo "Steam's image isn't mounted at $steam_root" >&2; exit 1; }

# pasta's DNS forward address (as podman sets it up): the container's own
# resolv.conf names the host's resolver, which isn't reachable from Steam's
# network namespace
dns=169.254.1.1
# Files, not --ro-bind-data fds: pasta closes the fds it doesn't know.
# The container's own /tmp, rewritten at each launch.
etc=/tmp/moonshine-steam-etc
mkdir -p "$etc"
printf 'nameserver %s\n' "$dns" > "$etc/resolv.conf"
printf '127.0.0.1 localhost\n::1 localhost\n' > "$etc/hosts"

inner=(--unshare-user --unshare-pid --die-with-parent
    --ro-bind "$steam_root" /
    # The sandbox's /dev: the stream's pads (added live by moonshine's device
    # helper, also in nested namespaces), the GPU and the uinput proxy
    --dev-bind /dev /dev
    --proc /proc
    --tmpfs /tmp --tmpfs /var/tmp --tmpfs /run
    # Xwayland's sockets, and moonshine's Wayland and PulseAudio sockets
    --bind /tmp/.X11-unix /tmp/.X11-unix
    --bind "$XDG_RUNTIME_DIR" "$XDG_RUNTIME_DIR"
    # /run/host/container-manager: SDL then finds pads with inotify, not udev
    --ro-bind /run/host /run/host
    --bind /home/retro /home/retro
    --bind /mnt/games /mnt/games
    --ro-bind /usr/nvidia /usr/nvidia
    --ro-bind "$etc/resolv.conf" /etc/resolv.conf
    --ro-bind "$etc/hosts" /etc/hosts
    --chdir /home/retro)
# Moonshine's steamos-session-select (steam_integration), first in PATH
[ ! -d /run/moonshine/bin ] || inner+=(--ro-bind /run/moonshine/bin /run/moonshine/bin)

# What the Steam image's ENV sets: bwrap doesn't read image config. NVIDIA's
# libraries come from nvidia-driver-vol (64- and 32-bit).
inner+=(--setenv HOME /home/retro --setenv USER retro
    --setenv LD_LIBRARY_PATH /usr/nvidia/lib:/usr/nvidia/lib32
    --setenv __EGL_VENDOR_LIBRARY_DIRS /usr/nvidia/share/glvnd/egl_vendor.d
    --setenv __EGL_EXTERNAL_PLATFORM_CONFIG_DIRS /usr/nvidia/share/egl/egl_external_platform.d
    --setenv GBM_BACKENDS_PATH /usr/nvidia/lib/gbm
    --setenv VK_DRIVER_FILES /usr/nvidia/share/vulkan/icd.d/nvidia_icd.json
    --setenv SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS 0
    --setenv SRT_URLOPEN_PREFER_STEAM 1)

# pasta as podman runs it for --network=pasta: no ports forwarded into the
# namespace, no access to the host's loopback, DNS through $dns.
net=(--config-net --quiet --dns-forward "$dns" --no-map-gw
    -t none -u none -T none -U none)

# When the stream stops, the sandbox's init sends SIGTERM to every process.
# pasta ignores it (inherited from here), so Steam keeps its network while it
# shuts down and syncs to the cloud; pasta exits with Steam, or with the
# init's SIGKILL. env gives Steam SIGTERM and SIGINT back.
trap '' TERM INT
exec pasta "${net[@]}" -- \
    env --default-signal=TERM,INT \
    bwrap "${inner[@]}" -- /usr/local/bin/steam-entrypoint "$@"
