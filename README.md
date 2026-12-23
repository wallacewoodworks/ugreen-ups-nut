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
                     (privileged container)                                ▲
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

## Building the image

There is no official hosted image; build it yourself and publish it wherever
your NAS can pull it:

```bash
docker build -t ugreen-ups-nut:v1.0.0 .
# then either push to your registry and `docker pull` on the NAS, or:
docker save ugreen-ups-nut:v1.0.0 | ssh truenas docker load
```

If you build your own, either load it under that name or update the
`image:` field in `truenas/custom-app.yaml`.

## Deploy on TrueNAS

1. **Apps → Discover Apps → Install Custom App**, name it `ugreen-ups-nut`,
   switch to **YAML mode**, paste [`truenas/custom-app.yaml`](truenas/custom-app.yaml),
   set a real `UPSMON_PASSWORD`. Deploy.
2. Check it is serving (TrueNAS shell):
   ```bash
   docker exec ugreen-ups-nut upsc ugreen@localhost:3493
   ```
3. **System → Services → UPS**, set and enable:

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

4. Verify from the TrueNAS shell:
   ```bash
   upsc ugreen@127.0.0.1:3493            # direct NUT query
   midclt call service.query '[]' | grep -A3 '"ups"'   # service RUNNING
   ```
5. Real test: unplug the UPS for 30 s. `ups.status` must flip to `OB` and
   back; TrueNAS logs an "On battery" alert.

### How shutdown protection works

The container runs three NUT processes: the Python driver → `dummy-ups`
relay → `upsd`, plus a **coordinator `upsmon` in MASTER role** whose
`SHUTDOWNCMD` is a no-op. Its sole purpose is to raise **FSD** (Forced
Shutdown) when the driver reports `OB LB` (on battery at or below
`LOW_BATTERY` %, default 30). TrueNAS's own upsmon, in SLAVE mode, shuts the
NAS down both via the FSD flag and via its own `AT LOWBATT → SHUTDOWN`
upssched rule — two independent paths to the same outcome. `upsd.users`
authorises the TrueNAS user as `upsmon slave`.

`Power Down UPS` must stay off: the driver is deliberately **read-only** —
it never writes to the UPS, so it cannot power-cycle the outlet.

## Environment variables

| Var | Default | Meaning |
|---|---|---|
| `UPSMON_PASSWORD` | — (required) | Password SLAVE clients authenticate with |
| `UPSMON_USER` | `upsmon` | Username SLAVE clients authenticate as |
| `UPS_NAME` | `ugreen` | NUT upsname — must equal the TrueNAS *Identifier* |
| `LOW_BATTERY` | `30` | % charge at/below which `OB LB` is reported |
| `UPSD_PORT` | `3493` | Port `upsd` listens on (inside the container) |

## Testing without hardware

`test/test_chain.sh` builds the image and runs it against **real UPS
captures** recorded by the upstream author (power cut + low-battery rundown),
served through the driver's `--replay` virtual-UPS mode. It asserts the full
chain: values over `upsd`, `OL→OB` transition, and that a SLAVE-mode upsmon
(the TrueNAS stand-in) reacts to the coordinator's FSD by running its
shutdown command.

```bash
test/test_chain.sh        # needs docker; ~2 minutes
```

## Limitations (inherited from the upstream driver)

- Runtime estimate calibrated on one unit, not checked below 40 % charge.
- After a battery-rundown shutdown the US3000 keeps its output off/dead —
  the NAS will not boot itself when mains returns; set the BIOS
  "AC power recovery" behaviour to your liking.
- TrueNAS UPS *graphs* need a local `upsd` (MASTER mode) and stay empty in
  SLAVE mode. Alerts/shutdown work fully.
- The container exposes no NUT commands; it cannot turn the UPS off.

## Attribution & license

`ugreen_ups_driver.py` and `tests/fixtures/*.csv` come from
[meestaben/ugreen-ups-driver](https://github.com/meestaben/ugreen-ups-driver)
(GPL-3.0), with thanks also to GohToh and sslees there. This repo adds:
a `--replay` virtual-UPS option (clearly marked in the source), the container
runtime (`rootfs/entrypoint.sh`, `Dockerfile`), the TrueNAS custom-app YAML,
and the end-to-end test. The whole repo stays GPL-3.0.