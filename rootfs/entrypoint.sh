#!/usr/bin/env bash
# ugreen-ups-nut entrypoint
#
# Runs the full NUT chain in one container:
#   ugreen_ups_driver.py (reads /dev/hidrawN) --loopback--> dummy-ups --> upsd
#   + a coordinator upsmon (MASTER role, no-op SHUTDOWNCMD) whose only job is
#     to raise FSD when the driver reports OB LB, so SLAVE-mode clients
#     (e.g. TrueNAS) shut down.
#
# Environment:
#   UPS_NAME          NUT upsname served to clients        (default: ugreen)
#   UPSD_PORT         port upsd listens on                 (default: 3493)
#   DRIVER_PORT       internal python driver port          (default: 3494)
#   LOW_BATTERY       % at/below which OB LB is reported   (default: 30)
#   UPSMON_USER       username SLAVE clients log in as     (default: upsmon)
#   UPSMON_PASSWORD   its password (REQUIRED, no default)
#
# Test-only:
#   REPLAY_FILE       replay a capture CSV instead of real HID (virtual UPS)
#   REPLAY_ACCEL      replay speed multiplier              (default: 1)
#   TEST_SLAVE=1      run as a SLAVE-mode upsmon test client instead of the server
#   TEST_TARGET       host:port of the NUT server for TEST_SLAVE
set -u

log() { echo "[entrypoint] $*"; }

UPS_NAME="${UPS_NAME:-ugreen}"
UPSD_PORT="${UPSD_PORT:-3493}"
DRIVER_PORT="${DRIVER_PORT:-3494}"
LOW_BATTERY="${LOW_BATTERY:-30}"
UPSMON_USER="${UPSMON_USER:-upsmon}"
UPSMON_PASSWORD="${UPSMON_PASSWORD:-}"
COORD_USER="coordinator"
COORD_PASS="${COORD_PASS:-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
NUT_CONF_DIR=/etc/nut
DUMMY_UPS="$(ls /lib/nut/dummy-ups /usr/lib/nut/dummy-ups 2>/dev/null | head -1)"

# --------------------------------------------------------------- TEST_SLAVE
if [ "${TEST_SLAVE:-0}" = "1" ]; then
    cat > "$NUT_CONF_DIR/nut.conf" <<EOF
MODE=netclient
EOF
    # A stand-in for the TrueNAS side: SLAVE-mode upsmon that writes a file
    # when (and only when) it sees FSD raised by the coordinator.
    mkdir -p "$NUT_CONF_DIR" /var/run/nut
    cat > "$NUT_CONF_DIR/upsmon.conf" <<EOF
MINSUPPLIES 1
SHUTDOWNCMD "touch /work/slave-shutdown; sleep 36000"
POLLFREQ 1
POLLFREQALERT 1
HOSTSYNC 5
DEADTIME 15
RBWARNTIME 43200
NOCOMMWARNTIME 300
FINALDELAY 5
MONITOR ${UPS_NAME}@${TEST_TARGET:?TEST_TARGET required} 1 ${UPSMON_USER} ${UPSMON_PASSWORD} SLAVE
EOF
    exec /usr/sbin/upsmon -F -u root -p /run/upsmon-slave.pid
fi

[ -n "$UPSMON_PASSWORD" ] || { log "FATAL: UPSMON_PASSWORD must be set"; exit 1; }
[ -n "$DUMMY_UPS" ] || { log "FATAL: dummy-ups driver binary not found"; exit 1; }

# --------------------------------------------------------- ensure /dev/hidrawN
# The host kernel normally binds usbhid to the US3000 at enumeration, creating
# /dev/hidrawN. If the node is missing (device bound to usbfs by something, or
# replugged into a port whose module didn't autoload), bind it ourselves.
find_hidraw() {
    local u
    for u in /sys/class/hidraw/*/device/uevent; do
        [ -e "$u" ] || continue
        grep -qi 'HID_ID=0*[0-9A-F]*:0*2B89:0*FFFF' "$u" && {
            basename "$(dirname "$(dirname "$u")")"; return 0; }
    done
    return 1
}

ensure_hidraw() {
    [ -n "${REPLAY_FILE:-}" ] && return 0
    local attempt dev devedir iface
    for attempt in 1 2 3 4 5; do
        if find_hidraw >/dev/null; then
            log "hidraw node present: $(find_hidraw)"
            return 0
        fi
        for dev in /sys/bus/usb/devices/*/idVendor; do
            [ -e "$dev" ] || continue
            grep -qi '^2b89$' "$dev" || continue
            devedir="$(dirname "$dev")"
            for iface in "$devedir"/*/; do
                [ -f "$iface/bInterfaceClass" ] || continue
                log "binding $(basename "$iface") to usbhid"
                echo "$(basename "$iface")" > /sys/bus/usb/drivers/usbhid/bind 2>/dev/null || true
            done
        done
        sleep 1
    done
    # Not fatal: the driver re-detects on its own every 5 s.
    log "WARN: no hidraw node for 2b89:ffff yet; driver will keep retrying"
}
ensure_hidraw

# ---------------------------------------------------------------- render NUT
mkdir -p "$NUT_CONF_DIR" /var/run/nut

cat > "$NUT_CONF_DIR/nut.conf" <<EOF
MODE=netserver
EOF

cat > "$NUT_CONF_DIR/ups.conf" <<EOF
[$UPS_NAME]
        driver = dummy-ups
        port = $UPS_NAME@localhost:$DRIVER_PORT
        desc = "UGREEN US3000 (ugreen-ups-nut)"
        # dummy-ups in net mode: relays the variables served by the python
        # driver so real NUT machinery (upsd, upsmon) handles all clients.
EOF

cat > "$NUT_CONF_DIR/upsd.conf" <<EOF
LISTEN 0.0.0.0 $UPSD_PORT
MAXAGE 15
EOF

cat > "$NUT_CONF_DIR/upsd.users" <<EOF
[$COORD_USER]
        password = $COORD_PASS
        upsmon master

[$UPSMON_USER]
        password = $UPSMON_PASSWORD
        upsmon slave
EOF

cat > "$NUT_CONF_DIR/upsmon.conf" <<EOF
MINSUPPLIES 1
# The container has nothing to shut down. Its MASTER role exists purely to
# raise FSD (Forced Shutdown) when the UPS reports OB LB, which every SLAVE
# client reacts to. Never remove this role or SLAVE clients never act.
SHUTDOWNCMD "echo [coordinator] FSD raised - protecting clients shut themselves down ; sleep infinity"
POLLFREQ 5
POLLFREQALERT 2
HOSTSYNC 15
DEADTIME 15
RBWARNTIME 43200
NOCOMMWARNTIME 300
FINALDELAY 5
MONITOR $UPS_NAME@localhost:$UPSD_PORT 1 $COORD_USER $COORD_PASS MASTER
EOF

# ------------------------------------------------------------------ supervise
sup() {
    local name="$1"; shift
    ( while :; do
        "$@" || log "WARN: $name exited rc=$?"
        sleep 2
      done ) &
}

DRIVER_ARGS=(--host 127.0.0.1 --port "$DRIVER_PORT" --low-battery "$LOW_BATTERY")
if [ -n "${REPLAY_FILE:-}" ]; then
    log "VIRTUAL UPS mode: replaying $REPLAY_FILE at ${REPLAY_ACCEL:-1}x"
    DRIVER_ARGS+=(--replay "$REPLAY_FILE" --replay-accel "${REPLAY_ACCEL:-1}")
fi

sup driver     python3 /app/ugreen_ups_driver.py "${DRIVER_ARGS[@]}"
sup upsd       /usr/sbin/upsd -F -u root -P /run/upsd.pid
sup dummy-ups  "$DUMMY_UPS" -F -a "$UPS_NAME"   # reads /etc/nut/ups.conf (default path)
sup upsmon     /usr/sbin/upsmon -F -u root -p /run/upsmon.pid

log "serving $UPS_NAME on 0.0.0.0:$UPSD_PORT (low battery at ${LOW_BATTERY}%)"

# FSD watchdog: FSD is tied to the coordinator upsmon's session and is sticky
# for its lifetime. If mains returns before clients shut down (short outage
# while the NAS was off), clear it by restarting coordinator upsmon on OL.
fsd_seen=0
while :; do
    status="$(upsc "$UPS_NAME@localhost:$UPSD_PORT" ups.status 2>/dev/null || true)"
    if [ -n "$status" ]; then
        case "$status" in *FSD*) fsd_seen=1 ;; esac
        if [ "$fsd_seen" = 1 ] && [ "$status" != "${status#OL}" ]; then
            log "mains restored with stale FSD - resetting coordinator"
            pkill -x upsmon
            fsd_seen=0
        fi
    fi
    sleep 5
done
