#!/bin/bash
# Games choose a monitor by themselves, even one that Bubble covers. Stand-ins
# for them must all end up on the client's display. Throwaway session on Linux.
# Usage: fullscreen-test.sh [folder of the extension on that computer]
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
EXT="${1:-bubble-build/new/bubble@personal}"
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
(cd ../../apps/macos && swift build --product TryHost 2>&1 | grep "error:")
COPYFILE_DISABLE=1 tar cf - --no-xattrs isolated.sh tests | $SSH 'tar xf - -C ~/bubble-build'
COPYFILE_DISABLE=1 tar cf - --no-xattrs -C extension bubble@personal | $SSH 'mkdir -p ~/bubble-build/new && tar xf - -C ~/bubble-build/new'
$SSH "EXT=\$HOME/'$EXT'; "'rm -f ~/bubble-build/fs-done; cat > ~/bubble-build/fs-inner.sh
EXTRA="$EXT $HOME/bubble-build/tests/probe@test" KEEP_LOG=~/bubble-build/fs-shell.log LIMIT=75 ~/bubble-build/isolated.sh fs --extension bubble@personal -- bash ~/bubble-build/fs-inner.sh; grep -o "PLACE.*" ~/bubble-build/fs-shell.log; grep -E "JS ERROR|bubble@personal" ~/bubble-build/fs-shell.log | head -5' > "$OUT/log" 2>&1 <<'IN' &
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
H=$B/src/hosts/linux/target/release/bubble-host
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
export DISPLAY=$(sed -n 's/.*public X11 display \(:[0-9]*\).*/\1/p' "$BUBBLE_INNER/shell.log" | head -1) XAUTHORITY=$(ls "$XDG_RUNTIME_DIR"/.mutter-Xwaylandauth* 2>/dev/null | head -1)
echo "x11 display $DISPLAY"
echo "LINK $($H app-link)"
$H > host.log 2>&1 & P=$!
for i in $(seq 150); do grep -q "showing on" host.log && break; sleep .1; done; sleep 2
for kind in wayland-start wayland-later wayland-insists x11-start x11-later; do
    KIND=$kind GDK_BACKEND=${kind%-*} timeout 6 python3 $B/tests/game.py 2>&1 | grep -E "^GAME|Error"
done
kill $P; wait $P; grep -vE "SessionManager" host.log; touch $B/fs-done
IN
R=$!
for i in $(seq 100); do L="$(sed -n 's/^LINK //p' "$OUT/log")"; [ -n "$L" ] && break; sleep .25; done
sleep 1; mkdir "$OUT/pictures"
../../apps/macos/.build/debug/TryHost "$OUT/identity" "$L" "$OUT/pictures" 36 1280x800 > "$OUT/try" 2>&1
wait $R; grep -vE "^LINK|SpiReg|Calendar" "$OUT/log"
for k in wayland-start wayland-later wayland-insists x11-start x11-later; do
    grep "PLACE $k " "$OUT/log" | tail -1 | grep -q "client=true" && echo "PASS $k" || echo "FAIL $k"
done
