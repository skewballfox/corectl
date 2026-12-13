import? '../common.just'

# Moonshine + a Steam app container (configs here), run by the
# existing `wolf` service account (create it first with `just wolf setup-user`).
# The archived Wolf stack (Wolf/wolf.just, Wolf/wolf/) uses the same ports, so `start`
# stops it first.

# Moonshine source: the fork branch `bwrap_patches`, upstream (which starts
# every app in its bubblewrap sandbox, see bwrap-migration.md) plus the
# sandbox's stop timeout and hidden paths, which the config uses.
# The quadlet's Image= names moonshine_tag: change both together.
moonshine_repo := "https://github.com/skewballfox/moonshine.git"
moonshine_ref := "bwrap_patches"
moonshine_tag := "moonshine/moonshine:" + moonshine_ref
steam_tag := "moonshine/steam:latest"
xvfb_tag := "moonshine/xvfb:latest"

svc_home := "/var/home/wolf"
# Steam's home, bound into the moonshine container and Steam between streams
# (moonshine_steam_home_t, selinux/moonshine/moonshine.fc)
steam_home := "/var/lib/moonshine/steam-home"
quadlet_dir := svc_home + "/.config/containers/systemd"
ctl := auth + " systemctl --user -M wolf@"

# `ref` is resolved to its commit here (the last line is a tag's peeled
# commit), which pins the clone and makes a moved branch rebuild instead of
# reusing the cached clone layer.
# Build + sign the moonshine image (moonshine + the WSI Vulkan layer) at `ref`
build-moonshine ref=moonshine_ref repo=moonshine_repo:
    just build-and-sign "moonshine/moonshine:{{ ref }}" \
        -f moonshine.Dockerfile \
        -o "{{ container-store }}/wolf" \
        -b "MOONSHINE_REPO={{ repo }}" -b "MOONSHINE_REF={{ ref }}" \
        -b "MOONSHINE_COMMIT=$(git ls-remote "{{ repo }}" "{{ ref }}" | tail -n1 | cut -f1)"

# Takes the WSI layer from the moonshine image, so build-moonshine runs first.
# Build + sign the Steam image
build-steam ref=moonshine_ref:
    just build-and-sign "{{ steam_tag }}" \
        -f steam.Dockerfile \
        -o "{{ container-store }}/wolf" \
        -b "MOONSHINE_IMAGE=localhost/moonshine/moonshine:{{ ref }}"

# Headless X server for Steam between streams (moonshine-xvfb.container)
build-xvfb:
    just build-and-sign "{{ xvfb_tag }}" \
        -f xvfb.Dockerfile \
        -o "{{ container-store }}/wolf"

# NVIDIA driver volume image, moonshine, Steam, then Xvfb
build-containers:
    just wolf::build-nvidia-driver
    just moonshine::build-moonshine
    just moonshine::build-steam
    just moonshine::build-xvfb

# Copy the signed images into the wolf user's storage (see wolf::load-image)
load-images:
    just wolf::load-image gow/nvidia-driver:latest
    just wolf::load-image {{ moonshine_tag }}
    just wolf::load-image {{ steam_tag }}
    just wolf::load-image {{ xvfb_tag }}

# Moonshine's video/control/audio ports differ from Wolf's (47998-48000 udp)
setup-firewall:
    just create-firewall-service moonshine \
        "Moonshine game streaming server (Moonlight)" \
        -t 47984 -t 47989 -t 48010 \
        -u 47998 -u 47999 -u 48000

# Upstream's 60-moonshine.rules tags moonshine's virtual pads uaccess, which
# hands them to whoever sits at seat0; these keep them off the desktop seat.
# Matching moonshine's device names isn't enough: whoever holds /dev/uinput or
# /dev/uhid picks the name, so a compromised moonshine could type into the
# desktop session. Every uinput and uhid device goes to seat9 instead, which
# also takes other virtual devices (input remappers, Bluetooth LE HID, which
# bluez creates through uhid) off the desktop seat.
# /dev/uinput, /dev/uhid and /dev/cuse (moonshine's uinput proxy for the
# sandbox) go to wolf::input_group (wolf-input), and so do the input nodes of
# moonshine's pads (named "Moonshine <kind> controller (sandbox)"; the PS5
# driver adds "... Motion Sensors" and "... Touchpad"; a HID driver that names
# its devices itself still leaves moonshine's HID_PHYS), the devices Steam
# Input makes through the proxy (phys "moonshine/...", which libinput also
# ignores), and the pads' hidraw nodes, which Steam in the sandbox reads
# through keep-groups. The name and phys matches are enough here: a device
# that fakes them was made through uinput/uhid, i.e. by wolf. Other input
# nodes keep the default root:input, and hidraw nodes root:root, since
# wolf-input on them would let wolf read remapper output and Bluetooth LE
# keyboards. The pads' hidraw nodes also get their own SELinux type
# (SECLABEL): other hidraw nodes share usb_device_t with raw USB devices.
# run0 can't exec udevadm on secureblue (see wolf::setup-udev), so the uevents
# are replayed instead; udevd picks up the new rules on its own.
# udev rules: /dev/uinput, /dev/uhid, /dev/cuse and moonshine's pads for wolf-input, all virtual input devices on seat9
setup-udev:
    just wolf::setup-input-group
    {{ auth }} install -m 0644 udev/85-moonshine.rules /etc/udev/rules.d/85-moonshine.rules
    printf 'uinput\nuhid\ncuse\n' | {{ auth }} tee /etc/modules-load.d/moonshine.conf > /dev/null
    {{ auth }} systemctl restart systemd-modules-load.service
    echo change | {{ auth }} tee /sys/class/misc/uinput/uevent /sys/class/misc/uhid/uevent /sys/class/misc/cuse/uevent > /dev/null

# selinux/moonshine: the bus proxy's domain (moonshine.te, built with
# selinux-policy-devel's Makefile; install needs its .fc for /etc/moonshine's
# label) and moonshine's container type. selinux/apps: the app container
# types. The .cil types build on container-selinux's udica templates, loaded
# in the same transaction since the types inherit from them.
# semodule (like restorecon and journalctl below) goes through auth_shell:
# plain run0 execs it straight from unconfined_t, which may not enter
# semanage_exec_t, so it fails with exit 203.
# The types grant the GPU nodes themselves, so no boolean is needed;
# container_use_xserver_devices (NVIDIA for every container_t) and
# container_use_devices (every device) are best left off.
# SELinux modules: the bus proxy's domain and the moonshine and app container types
setup-selinux:
    #!/usr/bin/env bash
    set -euxo pipefail
    build=$(mktemp -d)
    trap 'rm -rf "$build"' EXIT
    cp {{ module_directory() }}/selinux/moonshine/* {{ module_directory() }}/selinux/apps/*.cil \
        /usr/share/udica/templates/base_container.cil /usr/share/udica/templates/net_container.cil "$build/"
    make -s -C "$build" -f /usr/share/selinux/devel/Makefile moonshine.pp
    {{ auth_shell }} semodule -i "$build/moonshine.pp" "$build"/*.cil

# One disk per call, e.g. `just moonshine add-games-disk ssd /dev/sdc1`.
# Steam and moonshine bind all of /var/mnt/games, so every disk mounted there
# is a library. Needs setup-selinux first (the mount's context= type).
# Mount options follow the filesystem (btrfs, ext4, xfs) and the disk (hard
# disk, SATA SSD, NVMe); the script says why. `src`: an existing Steam
# library on the disk (the directory holding steamapps/, relative to its top
# level), used in place. Re-running is safe and applies changed options.
# The library is then added to Steam's libraryfolders.vdf (Big Picture can't
# add it): that needs Steam installed and stopped, and the script says when
# to rerun. A Steam started before the mount doesn't see the disk anyway.
# Games disk: mounted at /var/mnt/games/<name> with options for its filesystem and disk, added to Steam
add-games-disk name device src="":
    {{ auth_shell }} bash {{ module_directory() }}/scripts/games-disk.sh {{ quote(name) }} {{ quote(device) }} {{ if src == "" { "" } else { quote(src) } }}
    {{ auth_shell }} bash {{ module_directory() }}/scripts/steam-library.sh {{ quote(name) }} "{{ steam_home }}"

# Only what was just installed is chowned: a recursive chown of the home would
# flatten the subuid ownership inside the rootless image store. The bus proxy
# is root's, outside anything the service user or a container can write.
# Config and scripts are root's too: launch-steam's label is the entrypoint to
# moonshine_app, and steam-idle runs on the host, so neither the wolf user nor
# the container may change them. Moonshine (wolf, keep-id) writes its cert,
# key and paired clients in state/; keys from before they moved there are
# moved over (keeps paired clients paired).
# /etc/moonshine and Steam's home get their labels from
# selinux/moonshine/moonshine.fc (setup-selinux). The drop-in and the Steam
# home volume of the systemd-run setup are removed (migrate-steam-home moves
# the volume's data first).
# nvidia-driver-vol pins the image it was created from, so it's dropped for the
# next start to use the current driver image. Keeps the Steam home.
# Deploy the quadlets, the bus proxy, the moonshine config and the Steam scripts
install: migrate-steam-home
    {{ auth }} mkdir -p "{{ quadlet_dir }}" "{{ svc_home }}/.config/systemd/user"
    {{ auth }} cp quadlets/moonshine.container quadlets/moonshine-runtime.volume \
        quadlets/moonshine-x11.volume quadlets/moonshine-bus.volume \
        quadlets/moonshine-xvfb.container quadlets/moonshine-xvfb.volume \
        ../Wolf/nvidia-driver.volume "{{ quadlet_dir }}/"
    {{ auth }} rm -f "{{ quadlet_dir }}/moonshine-steam-home.volume"
    {{ auth }} rm -rf "{{ svc_home }}/.config/systemd/user/moonshine-session.service.d"
    {{ auth }} cp quadlets/moonshine-bus-proxy.service quadlets/moonshine-steam-idle.service \
        "{{ svc_home }}/.config/systemd/user/"
    {{ auth }} cp ../Wolf/container_conf.toml "{{ svc_home }}/{{ user_storage }}"
    {{ auth }} chown -R wolf:wolf "{{ svc_home }}/.config"
    {{ auth }} install -D -m 0755 scripts/moonshine-bus-proxy.py /usr/local/libexec/moonshine-bus-proxy
    {{ auth }} install -d -o root -g wolf -m 0750 /etc/moonshine
    {{ auth }} install -d -o wolf -g wolf -m 0750 /etc/moonshine/state
    {{ auth }} install -o root -g wolf -m 0640 config/moonshine-config.toml /etc/moonshine/config.toml
    {{ auth }} install -o root -g wolf -m 0750 scripts/moonshine-launch-steam.sh /etc/moonshine/launch-steam
    {{ auth }} install -o root -g wolf -m 0750 scripts/moonshine-steam-idle.sh /etc/moonshine/steam-idle
    {{ auth }} install -o root -g wolf -m 0750 scripts/moonshine-stop-idle-steam.sh /etc/moonshine/stop-idle-steam
    {{ auth }} find /etc/moonshine -maxdepth 1 \( -name cert.pem -o -name key.pem \) -exec mv -n -t /etc/moonshine/state {} +
    {{ auth_shell }} restorecon -RF /etc/moonshine
    {{ auth }} install -d -m 0755 /var/mnt/games
    {{ auth_shell }} restorecon -F /var/mnt/games
    {{ ctl }} daemon-reload
    -{{ ctl }} stop nvidia-driver-volume.service
    just wolf::rm-volume nvidia-driver-vol

# Run once, before install, with Steam stopped: moves Steam's home from the
# podman volume of the systemd-run setup (moonshine-steam-home-vol) to
# steam_home, where SELinux can tell moonshine's access from Steam's
# (moonshine_steam_home_t). A rename on the same filesystem, so it's quick and
# keeps ownership; then the files are relabeled and the empty volume removed.
# Creates an empty steam_home when there's no volume; does nothing once
# steam_home has content.
# Steam's home: from the old podman volume to its labeled directory
migrate-steam-home:
    #!/usr/bin/env bash
    set -euo pipefail
    vol="{{ svc_home }}/.local/share/containers/storage/volumes/moonshine-steam-home-vol/_data"
    # Steam must not run while its home moves: in a stream (moonshine), between
    # streams, or as the systemd-run setup's Steam container
    for unit in moonshine.service moonshine-steam-idle.service moonshine-session.service; do
        if {{ ctl }} is-active --quiet "$unit"; then
            echo "$unit is running: stop it first (just moonshine stop)" >&2
            exit 1
        fi
    done
    {{ auth }} install -d -o root -g root -m 0755 /var/lib/moonshine
    if {{ auth }} test -d "$vol" && ! {{ auth }} test -e "{{ steam_home }}"; then
        {{ auth }} mv -T "$vol" "{{ steam_home }}"
        # Empty again, so podman can remove the volume
        {{ auth }} install -d -o wolf -g wolf -m 0700 "$vol"
    fi
    {{ auth }} install -d -o wolf -g wolf -m 0750 "{{ steam_home }}"
    {{ auth_shell }} restorecon -RF /var/lib/moonshine
    {{ shell_as("wolf") }} "$(printf '%q ' env XDG_RUNTIME_DIR="/run/user/$(id -u wolf)" podman volume rm --force moonshine-steam-home-vol)" 2> /dev/null || true

# Build, deploy and start everything (needs the wolf account: just wolf setup-user)
setup: setup-udev setup-firewall setup-selinux build-containers install load-images start

# Start moonshine; stops the Wolf stack first, which uses the same ports
start:
    -{{ ctl }} stop wolf.service pulseaudio.service
    -{{ ctl }} reset-failed 'moonshine*.service' 'nvidia-driver-*.service'
    {{ ctl }} start moonshine.service

# A stream's Steam runs in moonshine's sandbox and stops with moonshine
# (the sandbox's stop timeout, [sandbox] stop_timeout_secs).
# Stop moonshine (and the stream's app), Steam between streams and the bus proxy
stop:
    -{{ ctl }} stop moonshine-steam-idle.service
    {{ ctl }} stop moonshine.service moonshine-bus-proxy.service

status:
    -{{ ctl }} status --no-pager moonshine.service moonshine-bus-proxy.service moonshine-steam-idle.service

# While the Steam client updates it draws nothing, so Moonlight gets no video
# and drops the stream before the update is done. This runs Steam outside a
# stream (moonshine-steam-idle.service, scripts/moonshine-steam-idle.sh): its
# own container on Xvfb's display (moonshine-xvfb.container), so after its
# update Steam logs in and works through its downloads. Follow the client
# update with `just moonshine steam-log`. Runs until `just moonshine stop` or
# a stream, whose pre_command stops it; the stream's Steam waits for it to
# exit. Doesn't need moonshine running.
# Run Steam between streams: client update, then game downloads
update-steam:
    {{ ctl }} start moonshine-steam-idle.service

# Steam writes its update progress here rather than to stdout
# Follow Steam's bootstrap (update) log
steam-log:
    {{ auth }} tail -n 20 -F "{{ steam_home }}/.local/share/Steam/logs/bootstrap_log.txt"

# Needs no root: the journal is readable unprivileged here. USER_UNIT adds the
# user manager's own lines (start, exit status, restart limit). AVC records
# carry no uid, so they're matched by the types from setup-selinux instead.
# Hostname, pids, moonshine's and podman's own timestamps and podman's image
# labels are stripped. Prints the last 100 entries and returns; other `args`
# go to journalctl instead (`logs --since -1h`, `logs -f` to follow).
# `--crash`: the last run of whichever unit failed most recently, from its
# job's "Starting" line (MESSAGE_ID 7d4958e8…) to its "Failed with result"
# (d9b373ed…, UNIT_RESULT set).
# Moonshine's (with the stream's app), the bus proxy's (refused calls), Steam between streams' logs and their AVC denials
[positional-arguments]
logs *args:
    #!/usr/bin/env bash
    set -euo pipefail
    uid=$(id -u wolf)
    units=(moonshine.service moonshine-bus-proxy.service moonshine-steam-idle.service)
    matches=()
    for unit in "${units[@]}"; do
        matches+=(_UID="$uid" _SYSTEMD_USER_UNIT="$unit" + _UID="$uid" USER_UNIT="$unit" +)
    done
    # Last entry matching the given fields among the units' manager lines, as
    # "<epoch seconds> <unit>"
    last() {
        local m=()
        for unit in "${units[@]}"; do m+=(_UID="$uid" USER_UNIT="$unit" "$@" +); done
        journalctl --no-pager -q -o json -n 1 "${m[@]:0:${#m[@]}-1}" \
            | jq -r '"\(.__REALTIME_TIMESTAMP | tonumber / 1e6 | floor) \(.USER_UNIT)"'
    }
    if [ "${1:-}" = --crash ]; then
        shift
        read -r failed_at unit < <(last MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c) \
            || { echo "no failed run of ${units[*]} in the journal" >&2; exit 0; }
        started_at=$(journalctl --no-pager -q -o json -n 1 --until "@$((failed_at + 1))" \
            _UID="$uid" USER_UNIT="$unit" MESSAGE_ID=7d4958e842da4a758f6c1cdc7b36dcc5 \
            | jq -r '.__REALTIME_TIMESTAMP | tonumber / 1e6 | floor')
        echo "$unit failed at $(date -d "@$failed_at" '+%b %d %T')" >&2
        set -- --since "@$started_at" --until "@$((failed_at + 2))" "$@"
    fi
    [ $# -gt 0 ] || set -- -n 100
    journalctl --no-pager --no-hostname -o short-precise "$@" "${matches[@]}" _AUDIT_TYPE=1400 | awk '
        /: AVC avc: +denied/ && !/(moonshine_container|moonshine_app|gow_sandbox|gpu_container)\.|moonshine_(bus|state|steam_home|app_exec|cuse_device|uinput_device|pad_device)_t/ { next }
        {
            sub(/\[[0-9]+\]: /, ": ")
            sub(/: [0-9-]+T[0-9:.]+Z +/, ": ")
            sub(/: [0-9-]+ [0-9:.]+ [+-][0-9]+ [A-Z]+ m=[+][0-9.]+ /, ": ")
            sub(/ [(]image=.*[)]$/, "")
            print
            fflush()
        }'
