# ugreen-ups-nut

> [!WARNING]
> **This project was built using an LLM.** Code, configuration, and docs were
> authored by an AI coding agent (human-directed, GPL attribution below).
> Read [Limitations](#limitations-inherited-from-the-upstream-driver), and
> verify the shutdown path with a real outage test before trusting your
> hardware to it.

A Docker container that turns a **UGREEN NAS UPS US3000** into a standard
**NUT (Network UPS Tools) server**, so TrueNAS SCALE (or any NUT client) can
monitor and shut down on it — with **nothing installed on the NAS itself**.

The US3000 (USB `2b89:ffff`) only exposes real telemetry in a vendor-defined
HID report (`0x71`, once per second). Stock `usbhid-ups` sees almost nothing.
This project runs a custom driver in a container with the USB device passed
through, and serves full data (charge, runtime, cell voltages, load,
temperatures, OL/OB/LB status) over the NUT protocol on port 3493.

```
US3000 ─USB─ /dev/hidrawN ─► ugreen_ups_driver.py :3494 ─► dummy-ups ─► upsd :3493
                     (unprivileged, hidraw-only)                            ▲
                                                            TrueNAS NUT SLAVE ┘
                                                            (upsmon → LOWBATT shutdown)
```

## Requirements

- TrueNAS SCALE 24.10+ with Docker Apps (built and validated against 25.04 Fangtooth)
- The US3000 plugged into a USB port of the NAS and **not** claimed by the
  TrueNAS UPS service (leave System → Services → UPS stopped/disabled until the
  app is running, then configure it as below)
- Kernel binds `usbhid` to the device (default on TrueNAS — check
  `ls /dev/hidraw*`; the entrypoint also tries to bind it itself if missing)

## Image

A public image is published by the release workflow to
`ghcr.io/wallacewoodworks/ugreen-ups-nut` (tags `latest` and `vX.Y.Z`; the
custom-app YAML pins one). No registry credentials are needed to pull it.
To build your own instead:

```bash
docker build -t ugreen-ups-nut:local .
# then either push to your registry, or:
docker save ugreen-ups-nut:local | ssh truenas docker load
```

and point `image:` in `truenas/custom-app.yaml` at it.

## Deploy on TrueNAS

1. **Apps → Discover Apps → Install Custom App**, name it `ugreen-ups-nut`,
   switch to **YAML mode**, paste [`truenas/custom-app.yaml`](truenas/custom-app.yaml),
   set a real `UPSMON_PASSWORD`. Deploy.
2. **Check the container logs first** (Apps → `ugreen-ups-nut` → Logs, or
   `docker logs ugreen-ups-nut`). If the hidraw major differs from the
   sample YAML's `239` you will see a line like:
   ```
   ERROR Access to /dev/hidraw0 is denied by the device cgroup.
   Set device_cgroup_rules to "c 244:* rw" in the app YAML.
   ```
   If it appears, copy that rule into `device_cgroup_rules` (Edit the app's
   YAML, redeploy), then continue. The sample ships `239` because that is
   the common value; the DXP2800 on TrueNAS 25.04 was verified to use
   `244`. When the major matches, the log instead shows
   `Opened /dev/hidrawN` and the service connects.
3. Check it is serving (TrueNAS shell):
   ```bash
   docker exec ugreen-ups-nut upsc ugreen@localhost:3493
   ```
4. **System → Services → UPS**, set and enable:

   | Field | Value |
   |---|---|
   | Mode | `SLAVE` |
   | Identifier | `ugreen` |
   | Remote Host | `127.0.0.1` |
   | Remote Port | `3493` |
   | Mon User | `upsmon` |
   | Mon Password | the same `UPSMON_PASSWORD` as in the YAML |
   | Shutdown Type | **UPS reaches low battery** (`LOWBATT`) |
   | Power Down UPS | **off** |

5. Verify from the TrueNAS shell:
   ```bash
   upsc ugreen@127.0.0.1:3493            # direct NUT query
   midclt call service.query '[]' | grep -A3 '"ups"'   # service RUNNING
   ```
6. Real test: unplug the UPS for 30 s. `ups.status` must flip to `OB` and
   back; TrueNAS logs an "On battery" alert.

### How shutdown protection works

The container runs three processes: the Python driver → `dummy-ups` relay →
`upsd`. There is deliberately **no `upsmon` in the container**. TrueNAS's own
upsmon executes its shutdown at low battery whatever its MONITOR mode, and
TrueNAS additionally installs an `AT LOWBATT → SHUTDOWN` upssched rule when
you pick that shutdown type; both react to the `OB LB` status the container
serves at `LOW_BATTERY` %. `upsd.users` authorises the TrueNAS user as
`upsmon slave`.

(Earlier designs added a MASTER-role upsmon here to raise FSD. That was
unnecessary and actively harmful: FSD latches in `upsd` past mains recovery,
and any client connecting afterwards shuts down on healthy mains. Do not
re-add it.)

`Power Down UPS` must stay off: the driver deliberately issues **no device
commands** — it only reads HID reports (it opens the hidraw node `O_RDWR`
following upstream's field-tested choice; it never sends SET_REPORTs and
`GET_FEATURE` is used only under `--capture`, so `O_RDONLY` would probably
work but is unverified on hardware), so it cannot power-cycle the outlet.

### What the container may touch

No privileged mode, and **the host `/dev` is not mounted at all**. The
driver finds the UPS by reading `/sys/class/hidraw` (read-only, visible to
every container), creates its *own* `/dev/hidrawN` node from the sysfs
`major:minor` (`CAP_MKNOD`, part of Docker's default capability set), and
opens it — which only works if the app YAML's device-cgroup rule allows
that device class. Nothing else is reachable: no host disks, no
`/dev/mem`, no host terminals, and not even host `/dev/shm` files, because
the container never sees the host `/dev` directory. Hot-plug works because
the node is re-created at every connect.

The hidraw major number is assigned dynamically by the kernel and is **not
guaranteed across hosts, OS updates or reboots** (the DXP2800 on TrueNAS
25.04 uses `244`; many hosts use `239`). If the UPS never appears, the
container log prints the exact rule to set, e.g.
`device_cgroup_rules to "c 244:* rw"` — see deploy step 2 above. You can
also read the value directly on the TrueNAS console with
`grep hidraw /proc/devices`. The rule admits the whole hidraw
class (any keyboard etc. on that class could be read); pinning a single
minor is impractical because reconnection renumbers it.

### Kernel driver repair (optional)

If a replugged UPS never reappears (the kernel normally re-attaches
`usbhid` by itself), the container can re-bind the driver when
`/sys/bus/usb/drivers/usbhid` is bind-mounted in the app YAML. This is
deliberately **not** the default: the mount gives `bind`/`unbind` control
over every USB input device on the host, and Docker's default AppArmor
profile denies the sysfs write anyway on many hosts (the container logs a
warning when that happens; the mount also breaks container startup if the
host lacks the directory).

### If the UPS stops reporting

`dummy-ups` repeaters keep serving their last values, so a pulled USB cable
could otherwise freeze the status at `OL` forever. The container therefore
polls the driver port directly; when its data goes stale the relay is killed
within ~10 s of staleness being detected, `upsd` marks the UPS stale, and
clients get `Communications with UPS ... lost` (`COMMBAD`; which on battery
makes upsmon shut down). End to end, a disconnected USB cable surfaces as a
client-visible error in roughly 20-25 s (the driver declares staleness ~10 s
after the last report).
If the driver stays dead the container exits after repeated failures and the
restart policy retries — expect a ~25 s restart cycle while no UPS is
attached, and a replugged UPS to come back without manual action.

> **From v1.0.0 or v1.0.1:** upgrade. v1.0.0 has the sticky-FSD latch (a
> client connecting after a latch shuts down **on healthy mains**); v1.0.0
> and v1.0.1 both have the frozen-status defect above.

## Environment variables

| Var | Default | Meaning |
|---|---|---|
| `UPSMON_PASSWORD` | — (required) | Password SLAVE clients authenticate with. No whitespace, `#`, quotes or `;` (NUT config limits) |
| `UPSMON_USER` | `upsmon` | Username SLAVE clients authenticate as |
| `UPS_NAME` | `ugreen` | NUT upsname — must equal the TrueNAS *Identifier* |
| `LOW_BATTERY` | `30` | % charge at/below which `OB LB` is reported |
| `UPSD_PORT` | `3493` | Port `upsd` listens on (inside the container) |

## Testing without hardware

`tests/e2e/test_chain.sh` builds the image and runs it against **real UPS
captures** recorded by the upstream author (power cut + low-battery rundown),
served through the driver's `--replay` virtual-UPS mode. It asserts the full
chain: values over `upsd`, the `OL→OB→LB` transition, a SLAVE-mode upsmon
(the TrueNAS stand-in) running its shutdown at low battery **with no FSD
anywhere in the chain**, return to plain `OL` after mains recovery with
nothing latched, a frozen-driver injection proving staleness reaches
clients instead of masquerading as live data, a clean-fast shutdown with
exit code 0, and a custom `UPS_NAME` served end to end.

```bash
bash tests/e2e/test_chain.sh   # needs docker; ~5 minutes
```

## Low-battery threshold caution

Upstream has **no capture data below 40% charge** — the UPS's behaviour
further down (reporting accuracy, own cutoff) is unverified. The default
`LOW_BATTERY=30` trades that unknown for more outage runtime. If you want
only behaviourally-verified territory, set `LOW_BATTERY=40` or above.

## Limitations (inherited from the upstream driver)

- Runtime estimate calibrated on one unit, not checked below 40 % charge.
- After a battery-rundown shutdown the US3000 keeps its output off/dead —
  the NAS will not boot itself when mains returns; set the BIOS
  "AC power recovery" behaviour to your liking.
- The container exposes no NUT commands; it cannot turn the UPS off.

## Attribution & license

`ugreen_ups_driver.py`, `tests/fixtures/*.csv`, and the Python unit tests
and helpers under `tests/` come from
[meestaben/ugreen-ups-driver](https://github.com/meestaben/ugreen-ups-driver)
(GPL-3.0), with thanks also to GohToh and sslees there. This repo adds:
the `--replay` virtual-UPS options (dated change notice in the source
header, per GPL-3.0 §5(a)), the container runtime
(`rootfs/entrypoint.sh`, `Dockerfile`), the TrueNAS custom-app YAML, the
end-to-end replay test (`tests/e2e/`), and CI. The whole repo stays GPL-3.0.