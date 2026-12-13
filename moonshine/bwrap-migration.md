# Moving the moonshine stack to the bubblewrap sandbox

Moonshine since v0.18 (upstream PR #288) starts every application itself, in
a bubblewrap sandbox. The sandbox binds moonshine's own root (`--bind / /`),
so in this setup the application runs inside the moonshine container. The
systemd launch path is gone: there is no StartTransientUnit left. Everything
built on it stops working:

- `launch-steam`'s `podman run` of the Steam container
- the bus proxy's StartTransientUnit rule
- `stop-steam.conf` and `rm-stale-steam`
- `--pid=container:moonshine`

The image is built from the fork's `bwrap_patches` branch: upstream `main`
plus `feat/sandbox-stop-timeout` and `feat/sandbox-hide`. The kcmp fallback
that `patches` carried is upstream now.

## Constraint: no loss of security

Today Steam runs in a container of its own: its own SELinux type
(`gow_sandbox`), mount set and network namespace (pasta), with the same uid
as moonshine (1000, keep-id). Each of these has to survive the move.

| Separation today | How it is kept |
|---|---|
| SELinux type | When the sandbox runs `/etc/moonshine/launch-steam`, the process moves from `moonshine_container` to a new `moonshine_app` type. The file is root's, on the host, with its own label `moonshine_app_exec_t`. Rules: `nnp_transition` and `nosuid_transition`, because bwrap sets no-new-privileges and mounts `nosuid`. |
| Moonshine's key, cert and paired clients | `/etc/moonshine/state` gets its own type, `moonshine_state_t`: moonshine may write it, `moonshine_app` gets nothing. Also `[sandbox] hide` covers it inside the sandbox (fork PR), so the protection doesn't rest only on SELinux. |
| Steam's files | Steam's image is mounted read-only into the moonshine container (`Mount=type=image`) at `/apps/steam`, not merged into moonshine's image. `launch-steam` runs it as the root of a nested bwrap. |
| Steam home: moonshine read-only | The home moves from a podman volume to a host directory, `/var/lib/moonshine/steam-home`, labeled `moonshine_steam_home_t`: `moonshine_app` may write it, `moonshine_container` only read it (the scanner). This is the same pattern as `moonshine_games_t`. |
| Network namespace | `launch-steam` wraps Steam in `pasta --config-net`, so Steam gets its own network namespace as before. Moonshine stays on `Network=host`, so the video path is unchanged. pasta ignores SIGTERM, so it keeps Steam's network up while Steam shuts down (cloud sync); it exits when Steam does. |
| Devices that create devices (uinput, uhid, cuse) | Moonshine's sandbox leaves them out of the application's `/dev` (`hostdev.rs`), and `moonshine_app` gets no `uhid_device_t` or cuse rules. `/dev/uinput` in the sandbox is moonshine's CUSE proxy, labeled `moonshine_uinput_device_t` (moonshine.fc). |
| PID namespace | The sandbox's own PID namespace. Moonshine sees the app's `/proc`, as it does today through `--pid=container:moonshine`. |

What changes knowingly:

- **The moonshine container binds the host's `/dev` (`Volume=/dev:/dev`).**
  The pads' hidraw nodes and the CUSE nodes appear directly in `/dev` at
  stream time, and `AddDevice=` is fixed at container start. Rootless podman
  has no device cgroup in either case: access stays with file mode
  (moonshine runs as wolf with render and wolf-input) and SELinux (the
  container types get only the GPU, event, uhid and moonshine's own types).
  Nodes are visible that were not, but none opens that didn't open before.
- **Steam's sessions get Steam Input's virtual controllers**, through the
  CUSE proxy. The devices are tagged `phys=moonshine/...`, so the udev rules
  keep them on seat9 and off libinput.

## Steps

1. **Images.**
   - `moonshine.Dockerfile`: build from `bwrap_patches`. Build deps follow
     upstream CI (no libevdev, libc++ or pulseaudio-libs-devel any more).
     Runtime adds `bubblewrap`, `passt` and `dbus-tools` (dbus-send for the
     pre-command) and drops `libevdev`.
   - `steam.Dockerfile`: unchanged apart from the runtime dir and the lock.
   - Both put moonshine's runtime dir at `/run/moonshine-runtime`, not
     `/run/moonshine`: the sandbox puts its Steam helpers in
     `/run/moonshine/bin`, which would land in the shared volume.
2. **Quadlet `moonshine.container`:**
   - Mount the Steam image.
   - Add `Volume=/dev:/dev` (in place of the `AddDevice=` lines),
     `Unmask=/proc/*` for bwrap's `/proc`, `ShmSize=1g` (moved from Steam's
     container), and the Steam home as a host bind.
   - Remove `DBUS_SESSION_BUS_ADDRESS`. The bus proxy stays, but only the
     pre-command uses it, and the sandbox hides it.
3. **Bus proxy.** Narrowed to one call: `StopUnit` of
   `moonshine-steam-idle.service`. Moonshine no longer starts units.
4. **Steam between streams** (`update-steam`) is a user unit,
   `moonshine-steam-idle.service`, running `/etc/moonshine/steam-idle`: the
   old launcher's no-stream path, a `gow_sandbox` podman container on Xvfb.
   - Xvfb's quadlet is `PartOf=` it, so Xvfb stops with it.
   - The Steam app's `pre_command` asks the proxy to stop it.
   - `steam-entrypoint` takes an flock in Steam's home, so a session's Steam
     waits (up to 60 s) until the idle one has exited, and the two never run
     on the same home at once.
5. **`launch-steam`** (in the sandbox, as `moonshine_app`):
   `pasta --config-net` → bwrap with `/apps/steam` as `/`, binding:
   - `/dev`, `/proc`
   - the runtime dir and `/tmp/.X11-unix`
   - `/run/host` (SDL's container check)
   - Steam's home, `/mnt/games`, `/usr/nvidia`
   - generated `resolv.conf` and `hosts` files for pasta's DNS forward

   It sets the environment that the Steam image's `ENV` set: bwrap doesn't
   read image config.
6. **SELinux:**
   - `moonshine.te`: the new types and the device-node types.
   - `moonshine.fc`: their paths.
   - `bwrap.cil`: an abstract block with bwrap's mount rules, from
     `gow_sandbox`, inherited by `gow_sandbox`, `moonshine_container` and
     `moonshine_app`.
   - `moonshine_app.cil`: the new type.
   - `moonshine_container.cil`: the transition, signals and `/proc` reads of
     the app, the state, CUSE and steam-home rules.
7. **udev:** upstream's `72-moonshine-isolation` matches (name suffix
   `(sandbox)`, `HID_PHYS`/`phys moonshine/`), mapped to `wolf-input`:
   - the pads' hidraw nodes
   - the CUSE node and moonshine's proxies
   - the `cuse` module
8. **Moonshine config:**
   - Drop `steam_mode` (now `steam_integration = true` on the app) and
     `adapt_to_loss` (not in `bwrap_patches`).
   - Add `[sandbox] stop_timeout_secs = 30` (Steam with a game; was
     `stop-steam.conf`) and `hide`.
   - Add the pre-command.
9. **moonshine.just:**
   - `install` and `stop` follow the new units.
   - A one-time migration moves the Steam home volume's data to the new
     directory (a rename on the same filesystem).
   - `rm-stale-steam` and the drop-in go.
   - `logs` adds the idle unit and `moonshine_app`'s AVCs.

## Testing

Done before this branch:
- Nested bwrap in a rootless keep-id container works with
  `label=type:gow_sandbox.process` and `unmask=/proc/*`, and fails without
  either.
- `-v /dev:/dev` works rootless alongside `--device`.

Not tested yet, needs the deploy on this host (`just moonshine setup`):
- the SELinux transition and the new types: expect AVCs to finish the rules
  from, as `gow_sandbox.cil` says of itself
- the device helper's `setns`, `open_tree` and `move_mount` in the container
- pasta in the sandbox (`/dev/net/tun`, `tun_socket`)
- the idle Steam handover
- pads hotplugging into Steam
