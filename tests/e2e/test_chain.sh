#!/usr/bin/env bash
# End-to-end test against the recorded UPS captures (no hardware needed):
#   phase 1  server serves replayed data; a SLAVE-mode upsmon client must
#            execute its own low-battery shutdown WITHOUT any FSD anywhere
#   phase 2  mains returns (low-battery capture followed by charge-complete):
#            status must come back to plain OL - nothing may latch
#   phase 3  served data is plausible and tagged SIMULATED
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

cleanup() {
    docker rm -f "$SRV" "$CLI" >/dev/null 2>&1 || true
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
pass "status went OL -> OB"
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

echo "ALL TESTS PASSED"
