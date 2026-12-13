#!/bin/bash
# Moonshine app launcher for Steam, installed as /etc/moonshine/launch-steam.
#
# Moonshine starts it in its bubblewrap sandbox, inside the moonshine
# container. Running this file moves the process from moonshine_container to
# moonshine_app (selinux/moonshine/moonshine.te: the file's own type is the
# entrypoint), which may not read moonshine's state or create devices.
# Arguments go to Steam.
#
# From here, Steam runs from its own image (the moonshine container mounts it
# read-only at /apps/steam, moonshine.container) as the root of another
# bwrap, with only what a stream needs bound in from the sandbox. It shares
# the container's network namespace, which is pasta's, not the host's.
set -euo pipefail

steam_root=/apps/steam
[ -d "$steam_root/usr" ] || { echo "Steam's image isn't mounted at $steam_root" >&2; exit 1; }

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
    # podman's, for pasta's DNS forward
    --ro-bind /etc/resolv.conf /etc/resolv.conf
    --ro-bind /etc/hosts /etc/hosts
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

exec bwrap "${inner[@]}" -- /usr/local/bin/steam-entrypoint "$@"
