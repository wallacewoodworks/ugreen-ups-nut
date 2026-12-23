#!/usr/bin/env bash
# End-to-end test against the recorded UPS captures (no hardware needed):
#   phase 1  server serves replayed data; a SLAVE-mode upsmon client must
#            execute its own low-battery shutdown WITHOUT any FSD anywhere
#   phase 2  mains returns (low-battery capture followed by charge-complete):
#            status must come back to plain OL - nothing may latch
#   phase 3  served data is plausible and tagged SIMULATED
#   phase 4  OL->OB on a mains-outage capture; SIGSTOP-frozen driver must
#            surface as a client error (N1); clean fast stop with exit 0 (N2)
#   phase 5  a custom UPS_NAME is served through the whole chain
#   phase 7  device-access model: private /dev (/dev/shm isolated),
#            container-made node + actionable wrong-major error
#   phase 6  the OTHER stale path: driver alive but replying "Data stale"
#            (REPLAY_MAX_SECONDS inter-pass pause) must also surface
# Run: bash tests/e2e/test_chain.sh   (needs docker)
set -euo pipefail
cd "$(dirname "$0")/../.."

IMAGE="${IMAGE:-ugreen-ups-nut:e2e}"
NET="ugreen-e2e-$$"
PW="testpass-$(head -c12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
FIX="$PWD/tests/fixtures"
WORK="$(mktemp -d)"
SRV=ups-server-$$
CLI=ups-slave-$$
SRV4=ups-stale-$$
SRV5=ups-name-$$
SRV6=ups-dstale-$$
SRV7=ups-dev-$$
CLI4=ups-slave4-$$

cleanup() {
    docker rm -f "$SRV" "$CLI" "$CLI4" "$SRV4" "$SRV5" "$SRV6" "$SRV7" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

docker build -q -t "$IMAGE" . >/dev/null || fail "image build failed"
docker network create "$NET" >/dev/null

# ------------------------------------------- phase 1: OB -> LB -> client shuts down
docker run -d --name "$SRV" --network "$NET" \
    -e UPSMON_PASSWORD="$PW" -e LOW_BATTERY=45 \
    -e REPLAY_FILE=/fixtures/low-battery-shutdown-2026-12-03.csv -e REPLAY_ACCEL=8 \
    -v "$FIX:/fixtures:ro" "$IMAGE" >/dev/null

docker run -d --name "$CLI" --network "$NET" \
    -e TEST_SLAVE=1 -e TEST_TARGET="$SRV:3493" \
    -e UPSMON_PASSWORD="$PW" -v "$WORK:/work" "$IMAGE" >/dev/null

# wait for data, then for the client's shutdown evidence (upsmon built-in
# low-battery path: POLLFREQALERT 1 + FINALDELAY 5 => well under 180 s)
for _ in $(seq 1 30); do
    docker exec "$SRV" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 && break
    sleep 2
done
docker exec "$SRV" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 \
    || fail "no data from server"
pass "server serving replayed capture"

seen_ob=0; saw_fsd=0
for _ in $(seq 1 90); do
    st=$(docker exec "$SRV" upsc ugreen@localhost:3493 ups.status 2>/dev/null || true)
    case "$st" in *OB*) seen_ob=1 ;; esac
    case "$st" in *FSD*) saw_fsd=1 ;; esac
    [ -f "$WORK/slave-shutdown" ] && break
    sleep 2
done
[ "$seen_ob" = 1 ] || fail "never saw OB"
pass "status reports OB (mains lost)"
[ "$saw_fsd" = 0 ] || fail "FSD was raised - coordinator behaviour is back"
pass "no FSD anywhere in the chain"
[ -f "$WORK/slave-shutdown" ] || fail "SLAVE client did not shut down on OB LB"
pass "SLAVE upsmon executed its own shutdown at low battery (no FSD needed)"

# ------------------------------------------- phase 2: mains returns, nothing latches
docker rm -f "$SRV" "$CLI" >/dev/null
docker run -d --name "$SRV" --network "$NET" \
    -e UPSMON_PASSWORD="$PW" -e LOW_BATTERY=45 \
    -e REPLAY_FILE="/fixtures/low-battery-shutdown-2026-12-03.csv,/fixtures/charge-complete-2026-12-03.csv" \
    -e REPLAY_ACCEL=8 -e REPLAY_MAX_SECONDS=240 \
    -v "$FIX:/fixtures:ro" "$IMAGE" >/dev/null

seen_lb=0; final=""
for _ in $(seq 1 150); do
    final=$(docker exec "$SRV" upsc ugreen@localhost:3493 ups.status 2>/dev/null || true)
    case "$final" in *LB*) seen_lb=1 ;; esac
    case "$final" in OL*) [ "$seen_lb" = 1 ] && break ;; esac
    sleep 2
done
[ "$seen_lb" = 1 ] || fail "phase 2 never saw the low-battery leg"
case "$final" in OL*) ;; *) fail "status did not return to OL (last: '$final')" ;; esac
case "$final" in *FSD*) fail "stale FSD latched after mains return: $final" ;; esac
pass "mains restored: status back to plain OL with no latched FSD (was LB)"

# ------------------------------------------- phase 3: data plausibility
charge=$(docker exec "$SRV" upsc ugreen@localhost:3493 battery.charge)
model=$(docker exec "$SRV" upsc ugreen@localhost:3493 ups.model)
iv=$(docker exec "$SRV" upsc ugreen@localhost:3493 input.voltage)
awk -v c="$charge" 'BEGIN{exit !(c+0>0 && c+0<=100)}' || fail "battery.charge=$charge out of range"
awk -v v="$iv" 'BEGIN{exit !(v+0>10 && v+0<300)}'  || fail "input.voltage=$iv implausible"
[ "$model" = "SIMULATED" ] || fail "replay did not tag ups.model SIMULATED (got $model)"
pass "battery.charge=$charge, input.voltage=$iv, ups.model=$model"

# --------------------------- phase 4: stalled driver must NOT masquerade as live data
PWENV="UPSMON_"'PASSWORD'
docker run -d --name "$SRV4" --network "$NET" \
    -e "$PWENV=$PW" -e LOW_BATTERY=45 \
    -e REPLAY_FILE=/fixtures/mains-outage-2026-03-12.csv -e REPLAY_ACCEL=4 \
    -v "$FIX:/fixtures:ro" "$IMAGE" >/dev/null

first=""
for _ in $(seq 1 30); do
    first=$(docker exec "$SRV4" upsc ugreen@localhost:3493 ups.status 2>/dev/null || true)
    # WAIT = driver up but the first report not decoded yet; not a state.
    case "$first" in WAIT|"") sleep 2; continue ;; esac
    break
done
case "$first" in *OL*) ;; *) fail "phase 4: capture should start on mains (got '$first')" ;; esac
seen_ob4=0
for _ in $(seq 1 90); do
    st4=$(docker exec "$SRV4" upsc ugreen@localhost:3493 ups.status 2>/dev/null || true)
    case "$st4" in *OB*) seen_ob4=1; break ;; esac
    sleep 2
done
[ "$seen_ob4" = 1 ] || fail "phase 4: never saw OB in mains-cut capture"
pass "status went OL -> OB (mains-cut capture)"

# freeze the driver process; upsd must stop serving fresh-looking data
docker exec "$SRV4" sh -c 'for d in /proc/[0-9]*; do [ "$(cat "$d/comm" 2>/dev/null)" = python3 ] || continue; grep -qa ugreen_ups_driver "$d/cmdline" 2>/dev/null && kill -STOP "${d#/proc/}"; done'
saw_err=0
for _ in $(seq 1 40); do
    docker exec "$SRV4" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 || { saw_err=1; break; }
    sleep 2
done
[ "$saw_err" = 1 ] || fail "N1: upsd still serving stale data after driver stall"
pass "driver stall becomes a client-visible error (no frozen status)"
grep -q 'stale' <<<"$(docker logs "$SRV4" 2>&1)" \
    || fail "staleness not mentioned in container log"
pass "staleness surfaced in container log"

docker exec "$SRV4" sh -c 'for d in /proc/[0-9]*; do [ "$(cat "$d/comm" 2>/dev/null)" = python3 ] || continue; grep -qa ugreen_ups_driver "$d/cmdline" 2>/dev/null && kill -CONT "${d#/proc/}"; done'
back=0
for _ in $(seq 1 45); do
    docker exec "$SRV4" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 && { back=1; break; }
    sleep 2
done
[ "$back" = 1 ] || fail "no recovery after driver resumed"
pass "data recovered after driver resumed"

# clean, fast stop with exit code 0 - WITH a client connected (V6: upsd
# with live clients can hang ~10 s in its exit path on SIGTERM; the trap
# must SIGKILL the straggler so docker stop stays fast)
docker run -d --name "$CLI4" --network "$NET"     -e "$PWENV=$PW" -e TEST_SLAVE=1 -e TEST_TARGET="$SRV4:3493"     "$IMAGE" >/dev/null
sleep 5
t0=$(date +%s)
docker stop -t 10 "$SRV4" >/dev/null
t1=$(date +%s)
ec=$(docker inspect -f '{{.State.ExitCode}}' "$SRV4")
(( t1 - t0 <= 6 )) || fail "docker stop took $((t1 - t0)) s"
[ "$ec" = 0 ] || fail "clean stop exit code $ec (N2 regression)"
pass "clean stop WITH connected client in $((t1 - t0)) s, exit 0"

# --------------------------- phase 5: custom UPS_NAME is served end to end
docker run -d --name "$SRV5" --network "$NET" \
    -e "$PWENV=$PW" -e UPS_NAME=livingroom -e LOW_BATTERY=45 \
    -e REPLAY_FILE=/fixtures/mains-outage-2026-03-12.csv -e REPLAY_ACCEL=4 \
    -v "$FIX:/fixtures:ro" "$IMAGE" >/dev/null
nm=""
for _ in $(seq 1 30); do
    nm=$(docker exec "$SRV5" upsc livingroom@localhost:3493 ups.model 2>/dev/null || true)
    [ -n "$nm" ] && break
    sleep 2
done
[ "$nm" = "SIMULATED" ] || fail "custom UPS_NAME not served (got '$nm')"
pass "custom UPS_NAME=livingroom served through the whole chain"

# ---------------- phase 6: driver ALIVE but replying "Data stale" (R2)
# SIGSTOP (phase 4) tests the unresponsive path; a pulled cable instead
# leaves the driver answering ERR DATA-STALE. Different path, same promise:
# clients must never see frozen data. The inter-pass replay pause triggers
# it: 10 s of data, then a 60 s pause during which the driver goes stale.
PWENV="UPSMON_"'PASSWORD'
docker run -d --name "$SRV6" --network "$NET" \
    -e "$PWENV=$PW" -e LOW_BATTERY=45 \
    -e REPLAY_FILE=/fixtures/low-battery-shutdown-2026-12-03.csv \
    -e REPLAY_MAX_SECONDS=10 \
    -v "$FIX:/fixtures:ro" "$IMAGE" >/dev/null
ok6=0
for _ in $(seq 1 30); do
    docker exec "$SRV6" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 && { ok6=1; break; }
    sleep 2
done
[ "$ok6" = 1 ] || fail "phase 6: no initial data"
err6=0
for _ in $(seq 1 40); do
    docker exec "$SRV6" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 || { err6=1; break; }
    sleep 2
done
[ "$err6" = 1 ] || fail "R2: driver 'Data stale' reply did not surface to clients"
pass "driver 'Data stale' reply surfaces as client error (no frozen status)"
grep -q 'stale' <<<"$(docker logs "$SRV6" 2>&1)" \
    || fail "phase 6: staleness not logged"
pass "phase 6 staleness logged"
# sustained staleness must end in EITHER recovery (relay re-armed after the
# pause) OR the supervisor's fail-fast container exit - never silent data
outcome=""
for _ in $(seq 1 90); do
    docker exec "$SRV6" upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1 \
        && { outcome="recovered"; break; }
    [ "$(docker inspect -f '{{.State.Running}}' "$SRV6")" = "false" ] \
        && { outcome="fail-fast exit"; break; }
    sleep 2
done
[ -n "$outcome" ] || fail "phase 6: neither recovery nor fail-fast exit seen"
pass "sustained staleness ends in $outcome"

# ---------------- phase 7: device-access model (no host /dev mounted)
FAKESYS=$(mktemp -d)
mkdir -p "$FAKESYS/hidraw10/device"
printf 'HID_ID=0003:2B89:FFFF\n' > "$FAKESYS/hidraw10/device/uevent"
printf '246:10\n' > "$FAKESYS/hidraw10/dev"
MARK="/dev/shm/ug-e2e-$$-secret"
echo secret > "$MARK"
docker run -d --name "$SRV7" --network "$NET" \
    -e "$PWENV=$PW" -e UGREEN_HIDRAW_SYSFS=/fakesys \
    -v "$FAKESYS:/fakesys:ro" "$IMAGE" >/dev/null
# 7a: container must have its own /dev/shm without host files
sleep 4
docker exec "$SRV7" grep -q ' /dev/shm ' /proc/mounts \
    || fail "F1: container has no private /dev/shm"
grep -q "ug-e2e-$$-secret" <<<"$(docker exec "$SRV7" ls /dev/shm 2>/dev/null)" \
    && fail "F1: host /dev/shm file visible in container"
pass "private /dev/shm; host /dev files not visible"
# 7b: node created from sysfs numbers; denied open names the exact rule
seen_rule=0
for _ in $(seq 1 15); do
    if grep -q 'device_cgroup_rules' <<<"$(docker logs "$SRV7" 2>&1)"; then
        seen_rule=1
        break
    fi
    sleep 2
done
[ "$seen_rule" = 1 ] || fail "F2: no actionable rule message on denied open"
grep -q 'c 246:\* rw' <<<"$(docker logs "$SRV7" 2>&1)" \
    || fail "F2: message does not name the exact rule"
grep -q '246, *10' <<<"$(docker exec "$SRV7" ls -l /dev/hidraw10 2>/dev/null)" \
    || fail "container did not create its own node from sysfs numbers"
pass "container-made node (246,10); denial logs exact rule c 246:* rw"
rm -rf "$FAKESYS"; rm -f "$MARK"

echo "ALL TESTS PASSED"
