ARG FEDORA_VERSION=44
# Fedora doesn't sign its base images, so pin the index digest; bump it
# together with FEDORA_VERSION (skopeo inspect --raw docker://... | sha256sum)
ARG FEDORA_DIGEST=sha256:6f263feab9835fa01d3f8a944827da527aadbf1fee5ead10ad9b892b60d14608
ARG BASE_IMAGE=registry.fedoraproject.org/fedora-minimal:${FEDORA_VERSION}@${FEDORA_DIGEST}
# Built from the fork's `bwrap_patches` branch by default (see moonshine.just)
ARG MOONSHINE_REPO=https://github.com/skewballfox/moonshine.git
ARG MOONSHINE_REF=bwrap_patches
# Moonshine (https://github.com/hgaiser/moonshine): Moonlight server with its
# own headless compositor, Vulkan Video encoder and built-in PulseAudio server.
# UBI 10 lacks libevdev, Xwayland and every -devel package moonshine needs
# (EPEL doesn't fill them, it builds against full RHEL), so this is Fedora.

########################################################
# Stage 1: build moonshine and ferriscope's Vulkan WSI layer
FROM $BASE_IMAGE AS builder
# Build deps follow upstream CI (.github/actions/install-dependencies): since
# moonshine makes its gamepads with its own uhid code, there's no inputtino,
# libevdev or libc++ any more. aws-lc-sys builds C through cmake and bindgen
# (libclang).
RUN dnf -y install --setopt=install_weak_deps=False \
        git gcc gcc-c++ clang clang-devel cmake make rust cargo pkgconf-pkg-config \
        libdrm-devel mesa-libgbm-devel opus-devel wayland-devel libxkbcommon-devel jq \
    && dnf clean all

ARG MOONSHINE_REPO
ARG MOONSHINE_REF
# The commit MOONSHINE_REF pointed at when build-moonshine resolved it: a
# changed value reruns the clone, and the check fails if the ref moved since
ARG MOONSHINE_COMMIT
RUN test -n "$MOONSHINE_COMMIT" \
    && git clone --depth 1 --branch "$MOONSHINE_REF" "$MOONSHINE_REPO" /src \
    && test "$(git -C /src rev-parse HEAD)" = "$MOONSHINE_COMMIT"
WORKDIR /src
# The WSI layer lives in ferriscope (moonshine's compositor): install-wsi.sh
# builds it from the ferriscope revision in Cargo.lock (cargo metadata, jq)
# and installs /usr/lib/ferriscope/libferriscope_wsi.so plus its manifest
RUN cargo build --release --locked \
    && install -Dm755 target/release/moonshine /out/usr/bin/moonshine \
    && DESTDIR=/out dist/install-wsi.sh --prefix /usr

########################################################
# Stage 2: runtime
FROM $BASE_IMAGE AS runner
# Runtime deps follow the upstream rpm (nfpm.yaml) plus what fedora-minimal
# leaves out: Vulkan loader, EGL/glvnd for smithay's GLES renderer. GPU
# userspace for NVIDIA comes from nvidia-driver-vol at /usr/nvidia.
# bubblewrap: moonshine starts every app in its sandbox. For the Steam
# launcher (scripts/moonshine-launch-steam.sh): passt (pasta, Steam's network
# namespace) and bubblewrap again (Steam's image as its root). dbus-tools:
# dbus-send, for the Steam app's pre_command (scripts/moonshine-stop-idle-steam.sh).
# No systemd: the sandbox then gives apps no user manager of their own,
# which Steam doesn't need (and which would need a delegated cgroup).
RUN dnf -y install --setopt=install_weak_deps=False \
        opus libxkbcommon mesa-libgbm mesa-libEGL libglvnd-egl \
        libwayland-client libwayland-server vulkan-loader xorg-x11-server-Xwayland \
        bubblewrap passt dbus-tools shadow-utils \
    && dnf clean all \
    && useradd --uid 1000 --user-group --no-create-home --home-dir /etc/moonshine moonshine

COPY --from=builder /out/ /

# Moonshine puts its Wayland socket and PulseAudio socket here
# (moonshine-runtime.volume). Not /run/moonshine: the sandbox puts its Steam
# helpers in /run/moonshine/bin. Paired clients go in XDG_DATA_HOME/moonshine,
# next to the config and keys.
ENV XDG_RUNTIME_DIR=/run/moonshine-runtime \
    XDG_DATA_HOME=/etc/moonshine/state \
    MOONSHINE_LOG=moonshine=info

USER moonshine
EXPOSE 47984/tcp 47989/tcp 48010/tcp 47998/udp 47999/udp 48000/udp

ARG MOONSHINE_REPO
ARG MOONSHINE_COMMIT
LABEL org.opencontainers.image.source="$MOONSHINE_REPO"
LABEL org.opencontainers.image.revision="$MOONSHINE_COMMIT"
LABEL org.opencontainers.image.description="Moonshine: Moonlight streaming server with an isolated headless compositor"

ENTRYPOINT ["/usr/bin/moonshine"]
CMD ["/etc/moonshine/config.toml"]
