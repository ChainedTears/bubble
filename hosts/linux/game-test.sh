#!/bin/bash
# Game mode: the pointer is in the picture, stays on the client's display, and
# a game that locks it gets the movement as it was sent. Throwaway session on Linux.
# Usage: game-test.sh [folder of the extension on that computer]
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
EXT="${1:-bubble-build/new/bubble@personal}"
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
(cd ../../apps/macos && swift build --product TryHost 2>&1 | grep "error:")
COPYFILE_DISABLE=1 tar cf - --no-xattrs isolated.sh tests | $SSH 'tar xf - -C ~/bubble-build'
COPYFILE_DISABLE=1 tar cf - --no-xattrs -C extension bubble@personal | $SSH 'mkdir -p ~/bubble-build/new && tar xf - -C ~/bubble-build/new'
$SSH "EXT=\$HOME/'$EXT'; "'rm -f ~/bubble-build/fs-done; cat > ~/bubble-build/fs-inner.sh
EXTRA="$EXT $HOME/bubble-build/tests/probe@test" KEEP_LOG=~/bubble-build/fs-shell.log LIMIT=75 ~/bubble-build/isolated.sh fs --extension bubble@personal -- bash ~/bubble-build/fs-inner.sh; grep -oE "(PLACE|PROBE).*" ~/bubble-build/fs-shell.log; grep -E "JS ERROR|bubble@personal" ~/bubble-build/fs-shell.log | head -5' > "$OUT/log" 2>&1 <<'IN' &
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
H=$B/src/hosts/linux/target/release/bubble-host
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
export DISPLAY=$(sed -n 's/.*public X11 display \(:[0-9]*\).*/\1/p' "$BUBBLE_INNER/shell.log" | head -1) XAUTHORITY=$(ls "$XDG_RUNTIME_DIR"/.mutter-Xwaylandauth* 2>/dev/null | head -1)
echo "x11 display $DISPLAY"
echo "LINK $($H app-link)"
$H > host.log 2>&1 & P=$!
for i in $(seq 150); do grep -q "showing on" host.log && break; sleep .1; done; sleep 2
for i in $(seq 200); do grep -q "game mode on" host.log && break; sleep .1; done; sleep 5
SDL_VIDEODRIVER=wayland timeout 14 python3 $B/tests/turning.py 2>&1 | tail -3
kill $P; wait $P; grep -vE "SessionManager" host.log; touch $B/fs-done
IN
R=$!
for i in $(seq 100); do L="$(sed -n 's/^LINK //p' "$OUT/log")"; [ -n "$L" ] && break; sleep .25; done
sleep 1; mkdir "$OUT/pictures"
GAME=1 ../../apps/macos/.build/debug/TryHost "$OUT/identity" "$L" "$OUT/pictures" 1 1280x800 > "$OUT/try" 2>&1
wait $R; grep -vE "^LINK|SpiReg|Calendar|PLACE|PROBE" "$OUT/log"; grep "PROBE" "$OUT/log" | grep -oE "pointer=.*" | uniq | sed -n '1p;$p'
echo "furthest right: $(grep -oE "pointer=[0-9]+" "$OUT/log" | cut -d= -f2 | sort -n | tail -1)"
grep -q "TURNED 2100 -900" "$OUT/log" && echo "PASS turning" || echo "FAIL turning"
[ -n "$2" ] && cp "$OUT"/pictures/*.png "$2"
