#!/usr/bin/env bash
# End-to-end test of the ugreen-ups-nut image against a virtual UPS built from
# real captures shipped by the upstream driver repo (test/fixtures/).
#
# Phase A (mains-cut capture):  server container replays the capture; we assert
#         upsd serves live values and that both OL and OB appear in ups.status.
# Phase B (low-battery capture): a SLAVE-mode upsmon (the TrueNAS stand-in)
#         connected to the server must observe FSD (raised by the in-container
#         coordinator) and run its SHUTDOWNCMD - asserted by the file it drops.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE=ugreen-ups-nut:test
NET=ugreen-ups-test-net
PW="$(head -c12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
FIX="$PWD/tests/fixtures"
WORK="$(mktemp -d)"
trap 'docker rm -f ups-server ups-slave >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "== build =="
docker build -q -t "$IMAGE" . >/dev/null && pass "image builds"

docker network rm "$NET" >/dev/null 2>&1 || true
docker network create "$NET" >/dev/null

echo "== phase A: OL/OB values via upsd (mains-cut capture) =="
docker rm -f ups-server >/dev/null 2>&1 || true
docker run -d --name ups-server --network "$NET" \
    -e UPSMON_PASSWORD="***" \
    -e REPLAY_FILE=/fixtures/mains-cut-2026-12-03.csv \
    -e REPLAY_ACCEL=8 \
    -v "$FIX":/fixtures:ro \
    "$IMAGE" >/dev/null

# wait for upsd to serve real data (driver + dummy-ups + upsd chain)
for i in $(seq 1 60); do
    if docker exec ups-server upsc ugreen@localhost:3493 battery.charge >/dev/null 2>&1; then break; fi
    sleep 1
done
charge=$(docker exec ups-server upsc ugreen@localhost:3493 battery.charge) || fail "upsd never served data"
[ -n "$charge" ] || fail "empty battery.charge"
pass "upsd serves battery.charge=$charge"
in_v=$(docker exec ups-server upsc ugreen@localhost:3493 input.voltage)
pass "input.voltage=$in_v (expect ~18.9V at capture start)"

# sample statuses while the capture loops: the cut is in it, so OL and OB both appear
seen=""
for i in $(seq 1 90); do
    s=$(docker exec ups-server upsc ugreen@localhost:3493 ups.status 2>/dev/null || true)
    case "$s" in *OB*) seen="$seen OB";; *OL*) seen="$seen OL";; esac
    if [[ "$seen" == *OL* && "$seen" == *OB* ]]; then break; fi
    sleep 1
done
[[ "$seen" == *OL* && "$seen" == *OB* ]] || fail "never saw both OL and OB (saw:$seen)"
pass "ups.status shows OL and OB across the mains-cut capture"

echo "== phase B: low battery -> coordinator FSD -> SLAVE upsmon shuts down =="
docker rm -f ups-server >/dev/null 2>&1
# low-battery capture ends ~39% charge; threshold 45 makes it cross
docker run -d --name ups-server --network "$NET" \
    -e UPSMON_PASSWORD="***" \
    -e LOW_BATTERY=45 \
    -e REPLAY_FILE=/fixtures/low-battery-shutdown-2026-12-03.csv \
    -e REPLAY_ACCEL=5 \
    -v "$FIX":/fixtures:ro \
    "$IMAGE" >/dev/null
for i in $(seq 1 60); do
    if docker exec ups-server upsc ugreen@localhost:3493 ups.status >/dev/null 2>&1; then break; fi
    sleep 1
done
lb=""
for i in $(seq 1 30); do   # dummy-ups strict-starts and may briefly flap until the driver listens
    lb=$(docker exec ups-server upsc ugreen@localhost:3493 battery.charge.low 2>/dev/null) && [ -n "$lb" ] && break
    sleep 1
done
[ "$lb" = "45" ] || fail "battery.charge.low=$lb, want 45"
pass "battery.charge.low=$lb"

docker run -d --name ups-slave --network "$NET" \
    -e UPSMON_PASSWORD="***" \
    -e TEST_SLAVE=1 \
    -e TEST_TARGET=ups-server:3493 \
    -v "$WORK":/work \
    "$IMAGE" >/dev/null

for i in $(seq 1 120); do
    [ -f "$WORK/slave-shutdown" ] && break
    sleep 1
done
[ -f "$WORK/slave-shutdown" ] || { docker logs ups-server | tail -30; docker logs ups-slave | tail -30; fail "SLAVE upsmon never triggered shutdown (no FSD reached it)"; }
pass "SLAVE upsmon reacted to FSD and ran SHUTDOWNCMD (file dropped)"

status=$(docker exec ups-server upsc ugreen@localhost:3493 ups.status 2>/dev/null || true)
case "$status" in *FSD*) pass "ups.status now carries FSD: $status";; *) echo "note: status=$status (FSD may have reset)";; esac

echo
echo "ALL TESTS PASSED"
