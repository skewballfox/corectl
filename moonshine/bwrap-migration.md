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
plus `feat/sandbox-stop-timeout`, `feat/sandbox-hide`,
`feat/sandbox-devices-without-udev-events` and `perf/video-adaptive-only`.
The kcmp fallback that `patches` carried is upstream now.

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
| Network namespace | The whole moonshine container moves to pasta (`Network=pasta`, Moonlight's ports published), and Steam shares its namespace. Steam is off the host's network as before, and moonshine now is too. Steam can't get one of its own inside the sandbox: pasta there maps it to uid 0, which breaks the inner bwrap, and joining a namespace afterwards needs `CAP_SYS_ADMIN`, which the sandbox has dropped (tested). What Steam can reach that it couldn't before is moonshine's loopback: the control panel (no login) is turned off for that reason, and moonshine's other ports are published to the LAN anyway. Both drop `host.containers.internal` (`--map-guest-addr none`). |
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
- **Moonshine gets no udev events** in its own network namespace. The fork's
  `feat/sandbox-devices-without-udev-events` covers it: the uinput proxy
  announces Steam Input's devices, an inotify watch removes deleted nodes,
  and a node is ready once moonshine may open it (no `/run/udev` needed).
- **No mDNS:** Moonlight adds the host by address.
- **No control panel** (`[ui] enabled = false`). It could only show status:
  the config is read-only. Pairing PINs go to `/pin` on port 47989.
- **The stream goes through pasta.** Expect a few % of a core at high
  bitrates. Measure with the e2e bench before and after.

## Steps

1. **Images.**
   - `moonshine.Dockerfile`: build from `bwrap_patches`. Build deps follow
     upstream CI (no libevdev, libc++ or pulseaudio-libs-devel any more).
     Runtime adds `bubblewrap` and `dbus-tools` (dbus-send for the
     pre-command) and drops `libevdev`.
   - `steam.Dockerfile`: unchanged apart from the runtime dir and the lock.
   - Both put moonshine's runtime dir at `/run/moonshine-runtime`, not
     `/run/moonshine`: the sandbox puts its Steam helpers in
     `/run/moonshine/bin`, which would land in the shared volume.
2. **Quadlet `moonshine.container`:**
   - `Network=pasta` with Moonlight's ports published, in place of
     `Network=host`. No `/run/udev`.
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
   bwrap with `/apps/steam` as `/`, binding:
   - `/dev`, `/proc`
   - the runtime dir and `/tmp/.X11-unix`
   - `/run/host` (SDL's container check)
   - Steam's home, `/mnt/games`, `/usr/nvidia`
   - the container's `resolv.conf` and `hosts`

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
- pasta inside the sandbox fails both ways (see the network row above).
- podman accepts `pasta:--no-map-gw,--map-guest-addr,none` with published
  ports.
- Nested bwrap in a rootless keep-id container works with
  `label=type:gow_sandbox.process` and `unmask=/proc/*`, and fails without
  either.
- `-v /dev:/dev` works rootless alongside `--device`.

Not tested yet, needs the deploy on this host (`just moonshine setup`):
- the SELinux transition and the new types: expect AVCs to finish the rules
  from, as `gow_sandbox.cil` says of itself
- the device helper's `setns`, `open_tree` and `move_mount` in the container
- the clients' addresses through pasta (moonshine streams back to them), and
  the stream's cost and latency through it
- Steam Input's devices and pad removal without udev events
- the idle Steam handover
- pads hotplugging into Steam
