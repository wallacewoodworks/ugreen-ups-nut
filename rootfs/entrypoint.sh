#!/usr/bin/env bash
# ugreen-ups-nut entrypoint
#
# Runs the NUT chain in one container:
#   ugreen_ups_driver.py (reads /dev/hidrawN) --> dummy-ups repeater --> upsd
#
# There is deliberately NO upsmon in this container. NUT's upsmon executes its
# SHUTDOWNCMD at low battery in any MONITOR mode, and TrueNAS adds its own
# `AT LOWBATT * EXECUTE SHUTDOWN` upssched rule, so SLAVE clients (TrueNAS)
# act on OB/LB directly. A MASTER-role upsmon here would contribute nothing
# except a sticky-FSD latch in upsd that survives mains recovery and shuts
# down any client that connects afterwards, even on healthy mains.
#
# Environment:
#   UPS_NAME          NUT upsname served to clients        (default: ugreen)
#   UPSD_PORT         port upsd listens on                 (default: 3493)
#   DRIVER_PORT       internal python driver port          (default: 3494)
#   LOW_BATTERY       % at/below which OB LB is reported   (default: 30)
#                     Upstream caution: no capture data below 40%; behaviour
#                     of the UPS there is unverified.
#   UPSMON_USER       username SLAVE clients log in as     (default: upsmon)
#   UPSMON_PASSWORD   its password (REQUIRED, no default)
#
# Test-only:
#   REPLAY_FILE       replay capture CSV(s), comma-separated (virtual UPS;
#                     ups.model is served as SIMULATED so it cannot masquerade)
#   REPLAY_ACCEL      replay speed multiplier              (default: 1)
#   REPLAY_MAX_SECONDS cap each replay loop pass           (default: 0 = off)
#   TEST_SLAVE=1      run as a SLAVE-mode upsmon test client instead of the server
#   TEST_TARGET       host:port of the NUT server for TEST_SLAVE
set -u

log()  { echo "[entrypoint] $*"; }
fail() { log "FATAL: $*"; exit 1; }

UPS_NAME="${UPS_NAME:-ugreen}"
UPSD_PORT="${UPSD_PORT:-3493}"
DRIVER_PORT="${DRIVER_PORT:-3494}"
LOW_BATTERY="${LOW_BATTERY:-30}"
UPSMON_USER="${UPSMON_USER:-upsmon}"
UPSMON_PASSWORD="${UPSMON_PASSWORD:-}"
rm -f /tmp/ugreen-fatal   # do not inherit an earlier FATAL verdict
NUT_CONF_DIR=/etc/nut
DUMMY_UPS="$(ls /lib/nut/dummy-ups /usr/lib/nut/dummy-ups 2>/dev/null | head -1)"

# ---------------------------------------------------------------- validation
[[ "$UPS_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || fail "UPS_NAME must match [A-Za-z0-9._-]+ (got: $UPS_NAME)"
[[ "$UPSD_PORT"   =~ ^[0-9]+$ ]] && (( UPSD_PORT >= 1024 && UPSD_PORT <= 65535 )) \
    || fail "UPSD_PORT must be an integer in 1024-65535 (got: $UPSD_PORT)"
[[ "$DRIVER_PORT" =~ ^[0-9]+$ ]] && (( DRIVER_PORT >= 1024 && DRIVER_PORT <= 65535 )) \
    || fail "DRIVER_PORT must be an integer in 1024-65535 (got: $DRIVER_PORT)"
[ "$UPSD_PORT" != "$DRIVER_PORT" ] || fail "UPSD_PORT and DRIVER_PORT must differ"
[[ "$LOW_BATTERY" =~ ^[0-9]+$ ]] && (( LOW_BATTERY >= 1 && LOW_BATTERY <= 99 )) \
    || fail "LOW_BATTERY must be an integer 1-99 (got: $LOW_BATTERY)"
[[ "$UPSMON_USER" =~ ^[A-Za-z0-9_.-]+$ ]] || fail "UPSMON_USER must match [A-Za-z0-9_.-]+"
[ -n "$UPSMON_PASSWORD" ] || fail "UPSMON_PASSWORD must be set"
# upsmon.conf MONITOR lines are whitespace-split and cannot be quoted; NUT
# also treats # as a comment. Reject such passwords loudly at startup rather
# than letting clients fail with ACCESS-DENIED later.
[ -n "$UPSMON_PASSWORD" ] || fail "UPSMON_PASSWORD must be set"
case "$UPSMON_PASSWORD" in
    *[[:space:]]* | *'#'* | *'"'* | *"'"* | *';'* | *'\'*)
        fail "UPSMON_PASSWORD may not contain whitespace, #, quotes, ; or backslash" ;;
    CHANGE_ME)
        fail "UPSMON_PASSWORD is still the CHANGE_ME placeholder from the sample YAML" ;;
esac

# --------------------------------------------------------------- TEST_SLAVE
if [ "${TEST_SLAVE:-0}" = "1" ]; then
    cat > "$NUT_CONF_DIR/nut.conf" <<EOF
MODE=netclient
EOF
    # A stand-in for the TrueNAS side: SLAVE-mode upsmon that writes a file
    # when (and only when) it executes its own low-battery shutdown.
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
    exec /usr/sbin/upsmon -F -u nut
fi

[ -n "$DUMMY_UPS" ] || fail "dummy-ups driver binary not found"

# --------------------------------------------------------- ensure /dev/hidrawN
# NOTE: the host /dev is NOT mounted. The driver discovers the UPS in
# /sys/class/hidraw and mknods its own node in the container's private /dev
# on every connect, so hot-plug works without exposing host /dev/shm,
# /dev/pts or any host file.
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
    local dev devedir iface
    for _attempt in 1 2 3 4 5; do
        if find_hidraw >/dev/null; then
            log "hidraw node present: $(find_hidraw)"
            return 0
        fi
        for dev in /sys/bus/usb/devices/*/idVendor; do
            [ -e "$dev" ] || continue
            grep -qi '^2b89$' "$dev" || continue
            devedir="$(dirname "$dev")"
            # Vendor alone is not enough (UGREEN makes hubs etc.): require
            # the US3000 product id before touching driver bindings.
            grep -qi '^ffff$' "$devedir/idProduct" 2>/dev/null || continue
            for iface in "$devedir"/*/; do
                [ -f "$iface/bInterfaceClass" ] || continue
                log "binding $(basename "$iface") to usbhid"
                if ! echo "$(basename "$iface")" > /sys/bus/usb/drivers/usbhid/bind 2>&1; then
                    # Usually AppArmor (docker-default denies sysfs writes)
                    # or the directory is not mounted (optional config).
                    log "WARN: usbhid bind write failed (AppArmor? add the optional /sys bind - see README)"
                fi
            done
        done
        sleep 1
    done
    # Not fatal: the driver exits when the device is absent and the
    # supervisor below restarts it until the node appears.
    log "WARN: no hidraw node for 2b89:ffff yet; driver will keep retrying"
    # If the node exists but cannot be opened, a stale device-cgroup rule is
    # the usual suspect: print the host's real hidraw major for comparison.
log "NOTE: host hidraw major is $(grep ' hidraw$' /proc/devices | awk '{print $1}'); device_cgroup_rules in the app YAML must allow it"
}
ensure_hidraw

# ---------------------------------------------------------------- render NUT
mkdir -p "$NUT_CONF_DIR" /var/run/nut

cat > "$NUT_CONF_DIR/nut.conf" <<EOF
MODE=netserver
EOF

# The python driver registers itself under the fixed name "ugreen" on the
# internal port, independent of UPS_NAME; the ups.conf section name is the
# external name clients see.
cat > "$NUT_CONF_DIR/ups.conf" <<EOF
[$UPS_NAME]
        driver = dummy-ups
        port = ugreen@localhost:$DRIVER_PORT
        desc = "UGREEN US3000 (ugreen-ups-nut)"
        # dummy-ups in net mode: relays the variables served by the python
        # driver so real NUT machinery (upsd) handles all clients.
EOF

cat > "$NUT_CONF_DIR/upsd.conf" <<EOF
LISTEN 0.0.0.0 $UPSD_PORT
MAXAGE 15
EOF

cat > "$NUT_CONF_DIR/upsd.users" <<EOF
[$UPSMON_USER]
        password = "$UPSMON_PASSWORD"
        upsmon slave
EOF

chown -R nut:nut /var/run/nut 2>/dev/null || true

# ------------------------------------------------------------------ supervise
# Restarts a child on exit, but gives up (container exits, Docker restart
# policy takes over) after repeated rapid failures.
sup() {
    local name="$1"; shift
    ( local fails=0 start now
      while :; do
          start=$(date +%s)
          "$@" || log "WARN: $name exited rc=$?"
          now=$(date +%s)
          (( now - start >= 60 )) && fails=0
          fails=$((fails + 1))
          if (( fails > 10 )); then
              log "FATAL: $name failed $fails consecutive times - exiting"
              : > /tmp/ugreen-fatal
              kill 1 2>/dev/null || kill $$
          fi
          sleep 2
      done ) &
}

DRIVER_ARGS=(--host 127.0.0.1 --port "$DRIVER_PORT" --low-battery "$LOW_BATTERY")
if [ -n "${REPLAY_FILE:-}" ]; then
    log "VIRTUAL UPS mode: replaying $REPLAY_FILE at ${REPLAY_ACCEL:-1}x (ups.model served as SIMULATED)"
    DRIVER_ARGS+=(--replay "$REPLAY_FILE" --replay-accel "${REPLAY_ACCEL:-1}")
    [ "${REPLAY_MAX_SECONDS:-0}" = "0" ] || DRIVER_ARGS+=(--replay-max-seconds "$REPLAY_MAX_SECONDS")
fi

# The trap must be cleared before kill 0 (which also signals this shell),
# or the handler recurses until the stack overflows (exit 139).
# Clear the trap before kill 0 (which also signals this shell) or the
# handler recurses. Children get at most ~2 s to die politely: upsd with
# connected clients can hang ~10 s in its exit path, so stragglers are
# SIGKILLed individually (never the group - that would kill this shell
# before it can set the exit code).
trap 'trap "" TERM INT; log "stopping"; kill 0 2>/dev/null
      for _i in 1 2 3 4; do
          sleep 0.5
          kill -0 $(jobs -p) 2>/dev/null || break
      done
      kill -9 $(jobs -p) 2>/dev/null
      [ -f /tmp/ugreen-fatal ] && exit 1 || exit 0' TERM INT

sup driver     python3 /app/ugreen_ups_driver.py "${DRIVER_ARGS[@]}"
sup upsd       /usr/sbin/upsd -F -u nut
# N1 guard: dummy-ups in repeater mode keeps serving its last values when
# the python driver goes stale (e.g. USB cable pulled), which would show
# TrueNAS a frozen OL forever. Poll the driver port directly; two stale
# polls in a row kill the relay so upsd/clients see real staleness
# (upsmon raises COMMBAD; on battery that shuts the client down).
# The python driver always exports the internal upsname "ugreen" on its
# own port; $UPS_NAME renames only the dummy-ups/upsd side. Hardcoded on
# purpose (e2e phase 5 proves relay + custom UPS_NAME together).
DRIVER_UPS="ugreen"
relay() {
    local pid bad=0
    "$DUMMY_UPS" -F -a "$UPS_NAME" & pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        sleep 5
        if upsc "$DRIVER_UPS@127.0.0.1:$DRIVER_PORT" ups.status >/dev/null 2>&1; then
            bad=0
        else
            bad=$((bad + 1))
        fi
        if (( bad >= 2 )); then
            log "WARN: driver data stale - killing relay so clients see it"
            kill "$pid" 2>/dev/null
            break
        fi
    done
    wait "$pid" 2>/dev/null
}
sup dummy-ups  relay

log "serving $UPS_NAME on 0.0.0.0:$UPSD_PORT (low battery at ${LOW_BATTERY}%)"
wait
