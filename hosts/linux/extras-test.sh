#!/bin/bash
# Microphone, camera, sound, gamepad, clipboard and files, between BubbleKit's
# client on this Mac and the real host in a throwaway session on Linux.
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
(cd ../../BubbleKit && swift build --build-tests 2>&1 | grep "error:") & ./dev.sh build --release 2>&1 | grep -E "^error|^warning|-->"; wait
OUT="$(mktemp)"; trap 'rm -f "$OUT"' EXIT
$SSH 'cat > ~/bubble-build/extras-inner.sh; cp ~/bubble-build/src/hosts/linux/{isolated.sh,extras-check.py} ~/bubble-build/; LIMIT=100 KEEP_LOG=~/bubble-build/extras-shell.log ~/bubble-build/isolated.sh extras -- bash ~/bubble-build/extras-inner.sh' > "$OUT" 2>&1 <<'IN' &
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
H=$B/src/hosts/linux/target/release/bubble-host
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
pw-cli -m create-node adapter '{factory.name=support.null-audio-sink node.name=out media.class=Audio/Sink audio.position=[FL FR] priority.session=1000}' >/dev/null 2>&1 & S=$!
mkdir -p ~/Downloads
echo "LINK $($H app-link)"
$H > host.log 2>&1 & P=$!
for i in $(seq 200); do grep -q " connected" host.log && break; sleep .1; done; sleep 4
python3 $B/extras-check.py $H 2>&1 | grep -v Warning
for i in $(seq 200); do grep -q " left" host.log && break; sleep .1; done; sleep 1
echo "streams left behind: $(pw-cli ls Node | grep -oE '"(bubble-|Bubble )[^"]*"' | sort | uniq -c | xargs)"; echo "threads: $(ls /proc/$P/task | wc -l)"
kill $P $S; wait $P; echo "host log:"; cat host.log
IN
R=$!
for i in $(seq 240); do L="$(sed -n 's/^LINK //p' "$OUT")"; [ -n "$L" ] && break; kill -0 $R 2>/dev/null || break; sleep .25; done
sleep 1
(cd ../../BubbleKit && BUBBLE_EXTRAS_LINK="$L" swift test --skip-build --filter LinuxExtrasTests 2>&1 | grep -E "error:|✘|EXTRAS|Test run with")
wait $R; grep -v "^LINK" "$OUT"
