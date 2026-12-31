#!/bin/bash
# Connects while the lock screen shows, then unlocks and locks again: the client
# has to see all of it without being cut off. Throwaway session on Linux.
# With MODE=gdm it is the login screen instead, which nothing here can log in to.
# Usage: lock-test.sh [folder of the extension on that computer]
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
EXT="${1:-bubble-build/new/bubble@personal}"
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
(cd ../../apps/macos && swift build --product TryHost 2>&1 | grep "error:")
COPYFILE_DISABLE=1 tar cf - --no-xattrs isolated.sh tests | $SSH 'tar xf - -C ~/bubble-build'
COPYFILE_DISABLE=1 tar cf - --no-xattrs -C extension bubble@personal | $SSH 'mkdir -p ~/bubble-build/new && tar xf - -C ~/bubble-build/new'
$SSH "EXT=\$HOME/'$EXT'; "'rm -f ~/bubble-build/fs-done; cat > ~/bubble-build/fs-inner.sh
EXTRA="$EXT $HOME/bubble-build/tests/locks@test $HOME/bubble-build/tests/probe@test" KEEP_LOG=~/bubble-build/fs-shell.log LIMIT=60 MODE='"${MODE:-}"' ~/bubble-build/isolated.sh fs --extension bubble@personal -- bash ~/bubble-build/fs-inner.sh; grep -oE "LOCKTEST.*" ~/bubble-build/fs-shell.log; grep -E "JS ERROR|bubble@personal" ~/bubble-build/fs-shell.log | head -5' > "$OUT/log" 2>&1 <<'IN' &
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
H=$B/src/hosts/linux/target/release/bubble-host
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
[ -n "$MODE" ] || touch $HOME/lock; sleep 1.5
echo "LINK $($H app-link)"
$H > host.log 2>&1 & P=$!
for i in $(seq 150); do grep -q "showing on" host.log && break; sleep .1; done; sleep 8
[ -n "$MODE" ] || { rm $HOME/lock; sleep 8; touch $HOME/lock; sleep 8; }
kill $P; wait $P; grep -vE "SessionManager" host.log; touch $B/fs-done
IN
R=$!
for i in $(seq 100); do L="$(sed -n 's/^LINK //p' "$OUT/log")"; [ -n "$L" ] && break; sleep .25; done
sleep 1; mkdir "$OUT/pictures"
N=7; [ -n "$MODE" ] && N=2
WATCH=$N ../../apps/macos/.build/debug/TryHost "$OUT/identity" "$L" "$OUT/pictures" 1 1280x800 > "$OUT/try" 2>&1
wait $R; grep -vE "^LINK|SpiReg|Calendar" "$OUT/log"; cat "$OUT/try"
[ -n "$2" ] && cp "$OUT"/pictures/*.png "$2"
grep -q CLOSED "$OUT/try" || [ "$(grep -c "watch.*open" "$OUT/try")" != $N ] && echo "FAIL cut off" || echo "PASS stayed connected"
