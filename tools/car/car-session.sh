#!/bin/bash
# One vehicle session, everything captured. READ-ONLY throughout.
#
#   tools/car/car-session.sh [outdir]
#
# Ignition ON, engine off. Nothing here writes to an ECU, starts a programming
# session, or applies programming voltage.
#
# SPDX-License-Identifier: GPL-3.0-or-later
set -u

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="${1:-$root/car-session-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$out"
cd "$root"

UNAME_S="$(uname -s)"

# The CDC-ACM node: /dev/cu.usbmodem* on macOS, /dev/ttyACM* on Linux.
DEV="${OPENPORT_DEV:-$(ls /dev/cu.usbmodem* /dev/ttyACM* 2>/dev/null | head -1)}"
OLD_DRIVER="${OLD_DRIVER:-}"   # reference libj2534.dylib for step 5; skipped when unset

# The examples link against the freshly built library in $root, which is not on
# either platform's default search path. macOS reads DYLD_LIBRARY_PATH and Linux
# LD_LIBRARY_PATH; setting both is harmless on either.
export DYLD_LIBRARY_PATH="$root${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
export LD_LIBRARY_PATH="$root${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

say() { printf '\n=== %s ===\n' "$1" | tee -a "$out/session.log"; }
run() { echo "\$ $*" >> "$out/session.log"; "$@" >> "$out/session.log" 2>&1; echo "  -> exit $?" >> "$out/session.log"; }

say "environment"
{ date; sw_vers 2>/dev/null || uname -sr; uname -m; echo "device: $DEV"
  git -C "$root" rev-parse --short HEAD; } | tee -a "$out/session.log"

say "0. build"
run make clean
# usbtap is a DYLD interposer built as a .dylib, so diff-tools is macOS-only.
# It feeds step 5, which is skipped here anyway unless OLD_DRIVER is set.
if [[ "$UNAME_S" == Darwin ]]; then
  run make all smoke kline diff-tools
else
  run make all smoke kline
fi

say "1. USB descriptors"
./tools/op_probe 2>&1 | tee "$out/1-descriptors.txt" | tail -20

say "2. smoke test (new driver, USB transport)"
./examples/op_smoke 2>&1 | tee "$out/2-smoke-usb.txt" | tail -20

say "3. smoke test (new driver, CDC-ACM transport)"
# The USB step above hands the interface back to the kernel on close. Linux
# re-probes cdc_acm asynchronously, and the node is briefly busy while it does,
# so opening it immediately loses a race and reports ERR_DEVICE_IN_USE. Wait
# for the port to accept an open before handing it to the serial transport.
for _ in $(seq 20); do
  [[ -e "$DEV" ]] && (exec 3<>"$DEV") 2>/dev/null && break
  sleep 0.25
done
OPENPORT_DEVICE="$DEV" ./examples/op_smoke 2>&1 \
  | tee "$out/3-smoke-serial.txt" | tail -6

say "4. protocol capture — every open question in PROTOCOL.md section 10"
python3 tools/car/car_capture.py --dev "$DEV" --out "$out/4-protocol-capture.txt" 2>&1 | tail -30

say "4b. K-line capture — four standard wake-ups, read-only requests"
python3 tools/car/car_capture.py --dev "$DEV" --kline --only q2 --no-preflight \
  --out "$out/4b-kline-capture.txt" 2>&1 | tail -30

say "5. differential vs a reference driver, on a live bus"
if [[ -n "$OLD_DRIVER" ]]; then
  make differential OLD_DRIVER="$OLD_DRIVER" DIFF_ARGS=--hardware 2>&1 | tail -40 \
    | tee "$out/5-differential.txt"
  cp -R tests/differential/out "$out/5-differential-artifacts" 2>/dev/null || true
else
  echo "skipped (set OLD_DRIVER to a reference libj2534.dylib)" | tee -a "$out/session.log"
fi

say "6. hex-level log of one full session"
OPENPORT_LOG="$out/6-wire.log" OPENPORT_LOG_HEX=1 \
  ./examples/op_smoke --tx > "$out/6-smoke-tx.txt" 2>&1
tail -5 "$out/6-smoke-tx.txt"

say "7. driver-level K-line: FAST_INIT and a read through libj2534 (VAG address, then EOBD)"
./examples/op_kline 2>&1 | tee "$out/7-kline-driver-vag.txt" | tail -12
./examples/op_kline --eobd 2>&1 | tee "$out/7-kline-driver-eobd.txt" | tail -6

say "8. analysis"
python3 tools/car/analyse_capture.py "$out/4-protocol-capture.txt" "$out/4b-kline-capture.txt" \
  2>&1 | tee "$out/8-analysis.txt" | tail -40

say "done"
tar czf "$out.tgz" -C "$(dirname "$out")" "$(basename "$out")" && echo "archive: $out.tgz"
echo "everything in: $out"
ls -la "$out"
