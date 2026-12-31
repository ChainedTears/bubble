#!/bin/sh
# Runs a whole session: the simulated iPhone Duo against a demo Mac host.
cd "$(dirname "$0")"
ROOT="$(cd ../.. && pwd)"; LOG="$ROOT/build/demo-host.log"
(cd ../macos && swift build 2>&1 | grep -E "error:")
../macos/.build/debug/BubbleHost --demo 47611 > "$LOG" 2>&1 &
HOST=$!
trap 'kill $HOST 2>/dev/null' EXIT
for i in $(seq 40); do grep -q INVITE "$LOG" && break; sleep 0.25; done
export TEST_RUNNER_BUBBLE_INVITE="$(sed -n 's/^INVITE //p' "$LOG")"
# Uninstalling needs a running simulator. KEEP=1 keeps the last run's data, to
# test pairing again with a computer whose key has changed.
xcrun simctl bootstatus "iPhone Duo" -b >/dev/null 2>&1
[ -n "$KEEP" ] || xcrun simctl uninstall "iPhone Duo" personal.bubble.client
for p in microphone camera; do xcrun simctl privacy "iPhone Duo" grant $p personal.bubble.client; done
./ui-test.sh -only-testing:BubbleUITests/SessionUITests/${TEST:-testWholeSession} -configuration ${CONFIG:-Debug}
code=$?
grep -v INVITE "$LOG"
[ -z "$TEST" ] || exit $code
# One tap and one drag of the pointer must make exactly one click.
[ "$(grep -c 'button left true' "$LOG")" = 1 ] || { echo "FAILED: expected one click"; code=1; }
grep -q 'key e3 true' "$LOG" || { echo "FAILED: no Command key"; code=1; }
exit $code
