#!/bin/sh
# Connects BubbleKit's client to `bubble-host demo` on Linux, over the real
# network. It runs in the build container and touches neither desktop nor GPU.
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
./dev.sh build --release 2>&1 | grep -E "^error|-->"
IP="${BUBBLE_HALO:-$($SSH 'ip -4 route get 1.1.1.1' | sed -n 's/.* src \([0-9.]*\).*/\1/p')}"
$SSH "podman run --rm -d -e BUBBLE_PACE=$BUBBLE_PACE --name bubble-demo --network host -v ~/bubble-build/src:/src -w /src/hosts/linux bubble-build timeout 120 stdbuf -oL target/release/bubble-host demo $IP" >/dev/null
trap '$SSH podman stop -t 1 bubble-demo >/dev/null 2>&1' EXIT
for i in 1 2 3 4 5 6 7 8; do
    LINK="$($SSH podman logs bubble-demo 2>/dev/null | sed -n 's/^INVITE //p')"
    [ -n "$LINK" ] && break; sleep 0.5
done
cd ../../BubbleKit
BUBBLE_LINUX_CODE="$($SSH podman logs bubble-demo 2>/dev/null | sed -n "s/^CODE //p")" BUBBLE_LINUX_INVITE="$LINK" swift test --filter LinuxHostTests 2>&1 | grep -E "error:|✘|LINUX|Test run with"
$SSH podman logs bubble-demo 2>&1 | grep -vE "INVITE|CODE" | cut -c1-140 | sort | uniq -c
